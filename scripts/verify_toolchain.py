#!/usr/bin/env python3
"""Validate a rustdroid-toolchain release directory before publishing.

Checks:
  1. toolchain-release.json schema (required snake_case keys, types, deps).
  2. SHA256SUMS matches every listed archive AND every manifest digest/size.
  3. Archive safety:
     - valid .tar.xz (no '..' traversal, no leading '/', no escaping absolute symlinks/hardlinks)
  4. Essential binaries declared in versions.toml exist in each archive.
  5. ELF verification (when extracted):
     - AArch64 architecture (e_machine == 183)
     - PT_INTERP == /system/bin/linker64 (for dynamically linked executables)
     - RUNPATH matches $ORIGIN/../lib (or $ORIGIN for lib/*, $ORIGIN/../../lib for libexec/*/*)
     - zero hardcoded /data/data/com.termux or /nix/store/ paths in RUNPATH/NEEDED/shebangs.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import pathlib
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import tomllib
from typing import Any

HEX64_RE = re.compile(r"^[0-9a-f]{64}$")
FORBIDDEN_PATH_RE = re.compile(r"/data/data/com\.termux|/nix/store/")
REQUIRED_TOP_KEYS = (
    "schema_version",
    "name",
    "version",
    "tag",
    "target",
    "api_level",
    "published_at",
    "assets",
)
REQUIRED_ASSET_KEYS = (
    "id",
    "filename",
    "size",
    "sha256",
    "install_path",
    "requires",
    "version",
)
ELF_MAGIC = b"\x7fELF"
EM_AARCH64 = 183


def sha256_file(path: pathlib.Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def is_safe_archive_path(name: str) -> bool:
    if not name or name.startswith("/") or "\x00" in name:
        return False
    # Normalize leading ./ used by tar
    cleaned = name[2:] if name.startswith("./") else name
    if not cleaned:
        return True
    parts = pathlib.PurePosixPath(cleaned).parts
    return ".." not in parts


def normalize_entry_name(name: str) -> str:
    while name.startswith("./"):
        name = name[2:]
    return name.rstrip("/")


def validate_tar_xz_archive(
    archive_path: pathlib.Path,
    essential_bins: list[str],
) -> list[str]:
    errors: list[str] = []
    present: set[str] = set()
    try:
        with tarfile.open(archive_path, mode="r:xz") as tf:
            for member in tf:
                if not is_safe_archive_path(member.name):
                    errors.append(f"{archive_path.name}: unsafe tar entry path {member.name!r}")
                    continue
                if member.issym() or member.islnk():
                    if member.linkname.startswith("/"):
                        errors.append(
                            f"{archive_path.name}: absolute link {member.name!r} -> {member.linkname!r}"
                        )
                norm = normalize_entry_name(member.name)
                if norm:
                    present.add(norm)
    except (tarfile.TarError, OSError, EOFError) as exc:
        return [f"{archive_path.name}: invalid tar.xz archive ({exc})"]

    for req in essential_bins:
        if req not in present:
            errors.append(f"{archive_path.name}: missing essential binary {req!r}")
    return errors


def extract_tar_xz_safely(archive_path: pathlib.Path, dest: pathlib.Path) -> None:
    with tarfile.open(archive_path, mode="r:xz") as tf:
        for member in tf:
            if not is_safe_archive_path(member.name):
                continue
            if not (member.isreg() or member.isdir()):
                continue
            rel = normalize_entry_name(member.name)
            if not rel:
                continue
            target = dest / rel
            if member.isdir():
                target.mkdir(parents=True, exist_ok=True)
            else:
                target.parent.mkdir(parents=True, exist_ok=True)
                src = tf.extractfile(member)
                if src is not None:
                    with src, target.open("wb") as out:
                        shutil.copyfileobj(src, out)
                    target.chmod(member.mode & 0o777)


def validate_manifest_schema(manifest: dict[str, Any]) -> list[str]:
    errors: list[str] = []
    for key in REQUIRED_TOP_KEYS:
        if key not in manifest:
            errors.append(f"Manifest missing top-level key: {key}")

    if not isinstance(manifest.get("schema_version"), int):
        errors.append("Manifest 'schema_version' must be an integer")
    if not isinstance(manifest.get("api_level"), int):
        errors.append("Manifest 'api_level' must be an integer")
    if manifest.get("target") != "aarch64-linux-android":
        errors.append(f"Unexpected target in manifest: {manifest.get('target')!r}")

    assets = manifest.get("assets")
    if not isinstance(assets, list) or not assets:
        errors.append("Manifest 'assets' must be a non-empty list")
        return errors

    seen_ids: set[str] = set()
    for idx, asset in enumerate(assets):
        if not isinstance(asset, dict):
            errors.append(f"assets[{idx}] is not an object")
            continue
        for key in REQUIRED_ASSET_KEYS:
            if key not in asset:
                errors.append(f"assets[{idx}] missing key: {key}")
        aid = asset.get("id")
        if isinstance(aid, str):
            if aid in seen_ids:
                errors.append(f"Duplicate asset id: {aid}")
            seen_ids.add(aid)
        else:
            errors.append(f"assets[{idx}].id must be a string")
        if not isinstance(asset.get("size"), int) or asset["size"] < 0:
            errors.append(f"assets[{aid}].size must be a non-negative integer")
        sha = asset.get("sha256", "")
        if not isinstance(sha, str) or not HEX64_RE.fullmatch(sha):
            errors.append(f"assets[{aid}].sha256 must be 64 lowercase hex characters")
        if not isinstance(asset.get("requires"), list) or not all(
            isinstance(r, str) for r in asset["requires"]
        ):
            errors.append(f"assets[{aid}].requires must be a list of strings")
        alt_formats = asset.get("alternate_formats", {})
        if alt_formats is not None and not isinstance(alt_formats, dict):
            errors.append(f"assets[{aid}].alternate_formats must be an object")
        elif isinstance(alt_formats, dict):
            for fmt, meta in alt_formats.items():
                if not isinstance(meta, dict):
                    errors.append(f"assets[{aid}].alternate_formats.{fmt} must be an object")
                    continue
                if not HEX64_RE.fullmatch(str(meta.get("sha256", ""))):
                    errors.append(f"assets[{aid}].alternate_formats.{fmt}.sha256 invalid")

    # Verify dependency references resolve within the release manifest
    for asset in assets:
        if not isinstance(asset, dict):
            continue
        for dep in asset.get("requires", []):
            if dep not in seen_ids:
                errors.append(f"Asset '{asset.get('id')}' requires unknown asset '{dep}'")
    return errors


def parse_checksums(path: pathlib.Path) -> tuple[dict[str, str], list[str]]:
    digests: dict[str, str] = {}
    errors: list[str] = []
    for lineno, raw in enumerate(path.read_text(encoding="utf-8").splitlines(), start=1):
        line = raw.strip()
        if not line:
            continue
        parts = line.split("  ", 1)
        if len(parts) != 2 or not HEX64_RE.fullmatch(parts[0]):
            errors.append(f"SHA256SUMS line {lineno} malformed: {raw!r}")
            continue
        digests[parts[1]] = parts[0]
    return digests, errors


def expected_rpath_for(rel_path: str) -> str:
    if rel_path.startswith("lib/"):
        return "$ORIGIN"
    parts = pathlib.PurePosixPath(rel_path).parts
    if len(parts) >= 3 and parts[0] == "libexec":
        return "$ORIGIN/../../lib"
    return "$ORIGIN/../lib"


def parse_elf_machine(path: pathlib.Path) -> int | None:
    with path.open("rb") as f:
        header = f.read(20)
    if len(header) < 20 or header[:4] != ELF_MAGIC:
        return None
    ei_data = header[5]
    byteorder = "little" if ei_data == 1 else "big"
    return int.from_bytes(header[18:20], byteorder)


def audit_extracted_elfs(root: pathlib.Path, archive_label: str) -> list[str]:
    errors: list[str] = []
    readelf = shutil.which("llvm-readelf") or shutil.which("readelf")

    for path in sorted(root.rglob("*")):
        if path.is_symlink() or not path.is_file():
            continue
        rel = path.relative_to(root).as_posix()
        # NDK-provided platform sysroot (headers, crt objects, stub libs) is
        # vendored as-is and is not normalized by this repository.
        if rel.startswith("sysroot/"):
            continue
        machine = parse_elf_machine(path)
        if machine is None:
            # Check shebangs on small non-ELF files
            if path.stat().st_size < 2 * 1024 * 1024:
                with path.open("rb") as f:
                    first_line = f.readline(256)
                if first_line.startswith(b"#!"):
                    decoded = first_line.decode("utf-8", errors="replace")
                    if FORBIDDEN_PATH_RE.search(decoded):
                        errors.append(f"{archive_label}: forbidden shebang in {rel}: {decoded.strip()!r}")
            continue

        if machine != EM_AARCH64:
            errors.append(f"{archive_label}: non-AArch64 ELF {rel} (e_machine={machine})")
            continue

        if not readelf:
            continue

        # Check PT_INTERP
        ph = subprocess.run([readelf, "-l", str(path)], capture_output=True, text=True, check=False)
        interp_m = re.search(r"\[Requesting program interpreter:\s*([^\]]+)\]", ph.stdout)
        if interp_m:
            interp = interp_m.group(1).strip()
            if interp != "/system/bin/linker64":
                errors.append(
                    f"{archive_label}: bad dynamic loader on {rel}: {interp!r} (expected /system/bin/linker64)"
                )

        # Check RUNPATH / RPATH / NEEDED
        dyn = subprocess.run([readelf, "-d", str(path)], capture_output=True, text=True, check=False)
        if FORBIDDEN_PATH_RE.search(dyn.stdout):
            errors.append(f"{archive_label}: forbidden path in dynamic section of {rel}")

        runpath_m = re.search(r"\((?:RUNPATH|RPATH)\)\s+Library (?:runpath|rpath):\s*\[([^\]]*)\]", dyn.stdout)
        if "(NEEDED)" in dyn.stdout:
            expected = expected_rpath_for(rel)
            actual = runpath_m.group(1) if runpath_m else ""
            if actual != expected:
                errors.append(
                    f"{archive_label}: RUNPATH mismatch on {rel}: got {actual!r}, expected {expected!r}"
                )
    return errors


def verify_release_dir(
    release_dir: pathlib.Path,
    versions_path: pathlib.Path | None = None,
    *,
    check_elfs: bool = True,
) -> list[str]:
    errors: list[str] = []
    manifest_path = release_dir / "toolchain-release.json"
    checksums_path = release_dir / "SHA256SUMS"

    if not manifest_path.is_file():
        return [f"Missing manifest: {manifest_path}"]
    if not checksums_path.is_file():
        return [f"Missing checksum file: {checksums_path}"]

    try:
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    except json.JSONDecodeError as exc:
        return [f"Malformed JSON in {manifest_path}: {exc}"]

    errors.extend(validate_manifest_schema(manifest))

    checksum_map, csum_errs = parse_checksums(checksums_path)
    errors.extend(csum_errs)

    essential_by_id: dict[str, list[str]] = {}
    if versions_path and versions_path.is_file():
        with versions_path.open("rb") as f:
            vdata = tomllib.load(f)
        for cid, cmeta in vdata.get("components", {}).items():
            essential_by_id[cid] = list(cmeta.get("essential_bins", []))

    for asset in manifest.get("assets", []):
        if not isinstance(asset, dict):
            continue
        aid = asset.get("id", "<unknown>")
        fname = asset.get("filename", "")
        fpath = release_dir / fname
        if not fpath.is_file():
            errors.append(f"Asset file missing on disk: {fname}")
            continue

        actual_size = fpath.stat().st_size
        actual_sha = sha256_file(fpath)
        if actual_size != asset.get("size"):
            errors.append(f"{fname}: size mismatch (manifest={asset.get('size')}, actual={actual_size})")
        if actual_sha != asset.get("sha256"):
            errors.append(f"{fname}: sha256 mismatch (manifest={asset.get('sha256')}, actual={actual_sha})")
        if checksum_map.get(fname) != actual_sha:
            errors.append(f"{fname}: SHA256SUMS mismatch (listed={checksum_map.get(fname)!r}, actual={actual_sha})")

        essentials = essential_by_id.get(aid, [])
        if fname.endswith(".tar.xz"):
            errors.extend(validate_tar_xz_archive(fpath, essentials))
        else:
            errors.append(f"{fname}: unsupported archive format (expected .tar.xz)")

        if check_elfs and fname.endswith(".tar.xz"):
            try:
                with tempfile.TemporaryDirectory(prefix="rd-verify-") as tmpdir:
                    tmp_path = pathlib.Path(tmpdir)
                    extract_tar_xz_safely(fpath, tmp_path)
                    errors.extend(audit_extracted_elfs(tmp_path, fname))
            except (tarfile.TarError, OSError, EOFError) as exc:
                errors.append(f"{fname}: failed to extract for ELF audit ({exc})")

        for fmt, meta in (asset.get("alternate_formats") or {}).items():
            afname = meta.get("filename", "")
            afpath = release_dir / afname
            if not afpath.is_file():
                errors.append(f"Alternate format archive missing: {afname}")
                continue
            asize = afpath.stat().st_size
            asha = sha256_file(afpath)
            if asize != meta.get("size"):
                errors.append(f"{afname}: size mismatch (manifest={meta.get('size')}, actual={asize})")
            if asha != meta.get("sha256"):
                errors.append(f"{afname}: sha256 mismatch")
            if checksum_map.get(afname) != asha:
                errors.append(f"{afname}: SHA256SUMS mismatch")
            if fmt == "tar.xz":
                errors.extend(validate_tar_xz_archive(afpath, essentials))

    return errors


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Verify rustdroid-toolchain release artifacts")
    parser.add_argument("--release-dir", type=pathlib.Path, required=True)
    parser.add_argument("--versions", type=pathlib.Path, default=pathlib.Path("versions.toml"))
    parser.add_argument("--skip-elf", action="store_true", help="Skip ELF header/RUNPATH audit")
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    errors = verify_release_dir(
        args.release_dir,
        args.versions,
        check_elfs=not args.skip_elf,
    )
    if errors:
        for err in errors:
            print(f"[FAIL] {err}", file=sys.stderr)
        print(f"[ERROR] Verification failed with {len(errors)} error(s).", file=sys.stderr)
        return 1
    print(f"[OK] Release directory verified cleanly: {args.release_dir}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
