#!/usr/bin/env python3
"""Generate toolchain-release.json and SHA256SUMS from packaged archives.

Uses snake_case schema fields matching the repository release contract:
  - Top level: schema_version, name, version, tag, target, api_level,
    published_at, assets[]
  - Per asset: id, name, filename, size, sha256, install_path, requires,
    version, description, and optional alternate_formats (for .tar.zst).

Every published .zip and .tar.zst file present in --output-dir is recorded in
SHA256SUMS in standard `sha256sum` format (`<digest>  <filename>`).
"""

from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import json
import pathlib
import sys
import tomllib
from typing import Any


def sha256_file(path: pathlib.Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def load_versions(path: pathlib.Path) -> dict[str, Any]:
    with path.open("rb") as f:
        return tomllib.load(f)


def resolve_component_version(versions: dict[str, Any], comp: dict[str, Any]) -> str:
    source = comp.get("version_source")
    if source and source in versions.get("submodules", {}):
        return str(versions["submodules"][source]["version"])
    return str(versions.get("toolchain", {}).get("version", "0.0.0-dev"))


def build_manifest(
    versions: dict[str, Any],
    output_dir: pathlib.Path,
    *,
    version: str,
    tag: str,
    target: str,
    api_level: int,
    formats: list[str],
    published_at: str | None = None,
    require_all: bool = False,
) -> tuple[dict[str, Any], list[tuple[str, str]]]:
    tc = versions["toolchain"]
    components = versions["components"]

    if published_at is None:
        published_at = dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

    primary_fmt = "zip" if "zip" in formats else formats[0]
    alt_fmts = [fmt for fmt in formats if fmt != primary_fmt]

    assets: list[dict[str, Any]] = []
    checksum_lines: list[tuple[str, str]] = []

    for comp_id, comp in components.items():
        stem = comp["archive_stem"]
        primary_name = f"{stem}.{primary_fmt}"
        primary_path = output_dir / primary_name

        if not primary_path.is_file():
            if require_all:
                raise FileNotFoundError(f"Missing expected archive: {primary_path}")
            continue

        digest = sha256_file(primary_path)
        size = primary_path.stat().st_size
        checksum_lines.append((digest, primary_name))

        entry: dict[str, Any] = {
            "id": comp_id,
            "name": comp["name"],
            "filename": primary_name,
            "size": size,
            "sha256": digest,
            "install_path": comp.get("install_path", ""),
            "requires": list(comp.get("requires", [])),
            "version": resolve_component_version(versions, comp),
            "description": comp.get("description", ""),
        }

        alt_map: dict[str, dict[str, Any]] = {}
        for fmt in alt_fmts:
            alt_name = f"{stem}.{fmt}"
            alt_path = output_dir / alt_name
            if not alt_path.is_file():
                if require_all:
                    raise FileNotFoundError(f"Missing expected archive: {alt_path}")
                continue
            alt_digest = sha256_file(alt_path)
            alt_size = alt_path.stat().st_size
            checksum_lines.append((alt_digest, alt_name))
            alt_map[fmt] = {
                "filename": alt_name,
                "size": alt_size,
                "sha256": alt_digest,
            }

        if alt_map:
            entry["alternate_formats"] = alt_map

        assets.append(entry)

    if not assets:
        raise RuntimeError(f"No packaged archives found in {output_dir}")

    # Stable deterministic order in SHA256SUMS
    checksum_lines.sort(key=lambda pair: pair[1])

    manifest: dict[str, Any] = {
        "schema_version": int(tc.get("schema_version", 1)),
        "name": tc["name"],
        "version": version,
        "tag": tag,
        "target": target,
        "api_level": int(api_level),
        "published_at": published_at,
        "build_mode": tc.get("build_mode", "source"),
        "assets": assets,
    }
    return manifest, checksum_lines


def write_outputs(
    output_dir: pathlib.Path,
    manifest: dict[str, Any],
    checksum_lines: list[tuple[str, str]],
) -> tuple[pathlib.Path, pathlib.Path]:
    manifest_path = output_dir / "toolchain-release.json"
    checksums_path = output_dir / "SHA256SUMS"

    manifest_path.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
    checksums_text = "".join(f"{digest}  {name}\n" for digest, name in checksum_lines)
    checksums_path.write_text(checksums_text, encoding="utf-8")
    return manifest_path, checksums_path


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Emit toolchain-release.json and SHA256SUMS")
    parser.add_argument("--versions", type=pathlib.Path, default=pathlib.Path("versions.toml"))
    parser.add_argument("--output-dir", type=pathlib.Path, required=True)
    parser.add_argument("--version", default=None)
    parser.add_argument("--tag", default=None)
    parser.add_argument("--target", default=None)
    parser.add_argument("--api-level", type=int, default=None)
    parser.add_argument("--formats", default="zip,tar.zst")
    parser.add_argument("--published-at", default=None)
    parser.add_argument("--require-all", action="store_true")
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    versions = load_versions(args.versions)
    tc = versions["toolchain"]

    version = args.version or tc["version"]
    tag = args.tag or f"{tc.get('tag_prefix', 'toolchain-v')}{version}"
    target = args.target or tc["target"]
    api_level = args.api_level if args.api_level is not None else int(tc["api_level"])
    formats = [f.strip() for f in args.formats.split(",") if f.strip()]

    manifest, checksums = build_manifest(
        versions,
        args.output_dir,
        version=version,
        tag=tag,
        target=target,
        api_level=api_level,
        formats=formats,
        published_at=args.published_at,
        require_all=args.require_all,
    )
    manifest_path, checksums_path = write_outputs(args.output_dir, manifest, checksums)
    print(f"[OK] Wrote {manifest_path} ({len(manifest['assets'])} components)")
    print(f"[OK] Wrote {checksums_path} ({len(checksums)} checksums)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
