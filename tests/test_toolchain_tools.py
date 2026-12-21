"""Unit tests for generate_manifest.py and verify_toolchain.py (.tar.xz)."""

from __future__ import annotations

import io
import pathlib
import struct
import sys
import tarfile
import tempfile
import unittest

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO_ROOT / "scripts"))

import generate_manifest as gm  # noqa: E402
import verify_toolchain as vt  # noqa: E402

SAMPLE_VERSIONS = """\
[toolchain]
name = "RustDroid Test Toolchain"
version = "1.2.3"
tag_prefix = "toolchain-v"
target = "aarch64-linux-android"
api_level = 24
schema_version = 1
build_mode = "source"

[submodules.llvm-project]
version = "23.1.8"

[components.clang_toolchain]
archive_stem = "clang_toolchain_aarch64"
name = "Clang"
version_source = "llvm-project"
install_path = ""
requires = []
description = "Clang compiler"
essential_bins = ["bin/clang"]

[components.linker_tools]
archive_stem = "linker_tools"
name = "Linker"
version_source = "llvm-project"
install_path = ""
requires = ["clang_toolchain"]
description = "LLD linker"
essential_bins = ["bin/lld"]
"""


def make_tar_xz(path: pathlib.Path, entries: list[tuple[str, bytes, bool]]) -> None:
    """Create a .tar.xz archive. Tuple is (name, data, is_symlink)."""
    with tarfile.open(path, mode="w:xz") as tf:
        for name, data, is_sym in entries:
            info = tarfile.TarInfo(name=name)
            if is_sym:
                info.type = tarfile.SYMTYPE
                info.linkname = data.decode("utf-8")
                info.mode = 0o777
                tf.addfile(info)
            else:
                info.type = tarfile.REGTYPE
                info.size = len(data)
                info.mode = 0o755
                tf.addfile(info, io.BytesIO(data))


def fake_elf_header(e_machine: int) -> bytes:
    """Build a minimal 64-byte ELF64 little-endian header for header parsing tests."""
    ident = b"\x7fELF\x02\x01\x01" + b"\x00" * 9
    rest = struct.pack("<HHI", 2, e_machine, 1) + b"\x00" * 40
    return ident + rest


class ManifestAndVerifyTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.root = pathlib.Path(self.tmp.name)
        self.versions_path = self.root / "versions.toml"
        self.versions_path.write_text(SAMPLE_VERSIONS, encoding="utf-8")
        self.out_dir = self.root / "release"
        self.out_dir.mkdir()

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def test_generate_and_verify_roundtrip(self) -> None:
        make_tar_xz(
            self.out_dir / "clang_toolchain_aarch64.tar.xz",
            [("bin/clang", b"#!/system/bin/sh\necho hi\n", False), ("bin/cc", b"clang", True)],
        )
        make_tar_xz(
            self.out_dir / "linker_tools.tar.xz",
            [("bin/lld", b"#!/system/bin/sh\necho lld\n", False)],
        )

        versions = gm.load_versions(self.versions_path)
        manifest, csums = gm.build_manifest(
            versions,
            self.out_dir,
            version="1.2.3",
            tag="toolchain-v1.2.3",
            target="aarch64-linux-android",
            api_level=24,
            formats=["tar.xz"],
            published_at="2026-12-22T00:00:00Z",
            require_all=True,
        )
        gm.write_outputs(self.out_dir, manifest, csums)

        self.assertEqual(manifest["schema_version"], 1)
        self.assertEqual(manifest["api_level"], 24)
        self.assertEqual(manifest["published_at"], "2026-12-22T00:00:00Z")
        clang_entry = manifest["assets"][0]
        self.assertEqual(clang_entry["filename"], "clang_toolchain_aarch64.tar.xz")
        self.assertEqual(clang_entry["install_path"], "")
        self.assertEqual(clang_entry["version"], "23.1.8")
        self.assertIn("size", clang_entry)
        self.assertNotIn("alternate_formats", clang_entry)

        errors = vt.verify_release_dir(self.out_dir, self.versions_path, check_elfs=True)
        self.assertEqual(errors, [])

    def test_rejects_tar_path_traversal(self) -> None:
        tpath = self.out_dir / "evil.tar.xz"
        make_tar_xz(tpath, [("../escape.sh", b"bad", False), ("bin/clang", b"ok", False)])
        errors = vt.validate_tar_xz_archive(tpath, ["bin/clang"])
        self.assertTrue(any("unsafe tar entry" in e for e in errors))

    def test_rejects_absolute_symlink(self) -> None:
        tpath = self.out_dir / "abslink.tar.xz"
        make_tar_xz(
            tpath,
            [("bin/clang", b"/data/data/com.termux/files/usr/bin/clang", True)],
        )
        errors = vt.validate_tar_xz_archive(tpath, ["bin/clang"])
        self.assertTrue(any("absolute link" in e for e in errors))

    def test_rejects_missing_essential_binary(self) -> None:
        tpath = self.out_dir / "incomplete.tar.xz"
        make_tar_xz(tpath, [("lib/libLLVM.so", b"data", False)])
        errors = vt.validate_tar_xz_archive(tpath, ["bin/clang"])
        self.assertTrue(any("missing essential binary" in e for e in errors))

    def test_rejects_checksum_mismatch(self) -> None:
        make_tar_xz(
            self.out_dir / "clang_toolchain_aarch64.tar.xz",
            [("bin/clang", b"hello", False)],
        )
        versions = gm.load_versions(self.versions_path)
        manifest, csums = gm.build_manifest(
            versions,
            self.out_dir,
            version="1.2.3",
            tag="toolchain-v1.2.3",
            target="aarch64-linux-android",
            api_level=24,
            formats=["tar.xz"],
            published_at="2026-12-22T00:00:00Z",
        )
        manifest["assets"][0]["sha256"] = "0" * 64
        gm.write_outputs(self.out_dir, manifest, csums)
        errors = vt.verify_release_dir(self.out_dir, self.versions_path, check_elfs=False)
        self.assertTrue(any("sha256 mismatch" in e for e in errors))

    def test_rejects_unknown_dependency_in_manifest(self) -> None:
        bad = {
            "schema_version": 1,
            "name": "x",
            "version": "1.0.0",
            "tag": "toolchain-v1.0.0",
            "target": "aarch64-linux-android",
            "api_level": 24,
            "published_at": "2026-12-22T00:00:00Z",
            "assets": [
                {
                    "id": "linker_tools",
                    "filename": "linker_tools.tar.xz",
                    "size": 10,
                    "sha256": "a" * 64,
                    "install_path": "",
                    "requires": ["does_not_exist"],
                    "version": "23.1.8",
                }
            ],
        }
        errors = vt.validate_manifest_schema(bad)
        self.assertTrue(any("unknown asset" in e for e in errors))

    def test_rejects_non_aarch64_elf_and_forbidden_shebang(self) -> None:
        stage = self.root / "stage"
        (stage / "bin").mkdir(parents=True)
        (stage / "bin" / "wrong-arch").write_bytes(fake_elf_header(62))
        (stage / "bin" / "bad-shebang").write_text(
            "#!/data/data/com.termux/files/usr/bin/sh\necho nope\n",
            encoding="utf-8",
        )
        errors = vt.audit_extracted_elfs(stage, "test.tar.xz")
        self.assertTrue(any("non-AArch64 ELF" in e for e in errors))
        self.assertTrue(any("forbidden shebang" in e for e in errors))

    def test_rejects_non_tar_xz_asset(self) -> None:
        fake_zip = self.out_dir / "clang_toolchain_aarch64.zip"
        fake_zip.write_bytes(b"PK\x03\x04fake")
        versions = gm.load_versions(self.versions_path)
        manifest, csums = gm.build_manifest(
            versions,
            self.out_dir,
            version="1.2.3",
            tag="toolchain-v1.2.3",
            target="aarch64-linux-android",
            api_level=24,
            formats=["zip"],
            published_at="2026-12-22T00:00:00Z",
        )
        gm.write_outputs(self.out_dir, manifest, csums)
        errors = vt.verify_release_dir(self.out_dir, self.versions_path, check_elfs=False)
        self.assertTrue(any("unsupported archive format" in e for e in errors))


if __name__ == "__main__":
    unittest.main()
