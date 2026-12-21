#!/usr/bin/env python3
"""Check latest stable release tags for upstream/ submodules and cacert.pem.

Used by .github/workflows/update-submodules.yml (and safe to run locally with
--dry-run). Always resolves annotated tags to their peeled commit SHA (`^{}`).
"""

from __future__ import annotations

import argparse
import hashlib
import json
import pathlib
import re
import subprocess
import sys
import tomllib
import urllib.request
from typing import Any


def resolve_latest_tag(url: str, tag_regex: str) -> tuple[str, str, str] | None:
    """Return (version, tag, commit_sha) for the highest matching stable tag."""
    out = subprocess.check_output(
        ["git", "ls-remote", "--tags", url],
        text=True,
        timeout=60,
    )
    pattern = re.compile(tag_regex)
    refs: dict[str, str] = {}
    peeled: dict[str, str] = {}
    for line in out.splitlines():
        parts = line.split("\t")
        if len(parts) != 2 or not parts[1].startswith("refs/tags/"):
            continue
        sha, ref = parts[0], parts[1][len("refs/tags/") :]
        if ref.endswith("^{}"):
            peeled[ref[:-3]] = sha
        else:
            refs[ref] = sha

    candidates: list[tuple[tuple[int, ...], str, str, str]] = []
    for tag, raw_sha in refs.items():
        m = pattern.fullmatch(tag)
        if not m:
            continue
        nums = tuple(int(g) for g in m.groups())
        version = ".".join(str(n) for n in nums)
        commit_sha = peeled.get(tag, raw_sha)
        candidates.append((nums, version, tag, commit_sha))

    if not candidates:
        return None
    candidates.sort(key=lambda item: item[0])
    _, version, tag, commit_sha = candidates[-1]
    return version, tag, commit_sha


def fetch_cacert_sha256(url: str) -> str:
    data = urllib.request.urlopen(url, timeout=60).read()
    return hashlib.sha256(data).hexdigest()


def update_toml_text(
    text: str,
    submodule_updates: dict[str, tuple[str, str, str]],
    cacert_sha256: str | None,
) -> str:
    """Update version/tag/commit lines in versions.toml while preserving comments."""
    lines = text.splitlines(keepends=True)
    section = ""
    out: list[str] = []
    for line in lines:
        m_sec = re.match(r"^\s*\[([^\]]+)\]\s*$", line)
        if m_sec:
            section = m_sec.group(1).strip()
            out.append(line)
            continue

        if section == "cacert" and cacert_sha256 and line.lstrip().startswith("sha256"):
            out.append(f'sha256 = "{cacert_sha256}"\n')
            continue

        if section.startswith("submodules."):
            name = section[len("submodules.") :]
            if name in submodule_updates:
                new_ver, new_tag, new_sha = submodule_updates[name]
                if re.match(r'^tag\s*=', line):
                    out.append(f'tag = "{new_tag}"\n')
                    continue
                if re.match(r'^version\s*=', line):
                    out.append(f'version = "{new_ver}"\n')
                    continue
                if re.match(r'^commit\s*=', line):
                    out.append(f'commit = "{new_sha}"\n')
                    continue
        out.append(line)
    return "".join(out)


def release_link(url: str, tag: str) -> str:
    clean = url.removesuffix(".git")
    if "github.com/" in clean:
        return f"{clean}/releases/tag/{tag}"
    if "busybox.net" in clean:
        return f"https://git.busybox.net/busybox/tag/?h={tag}"
    return clean


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Check/update upstream submodule pins")
    parser.add_argument("--versions", type=pathlib.Path, default=pathlib.Path("versions.toml"))
    parser.add_argument("--apply", action="store_true", help="Write updates to versions.toml and git index")
    parser.add_argument("--summary-out", type=pathlib.Path, default=None, help="Write markdown summary")
    args = parser.parse_args(argv)

    raw_text = args.versions.read_text(encoding="utf-8")
    data: dict[str, Any] = tomllib.loads(raw_text)

    updates: dict[str, tuple[str, str, str]] = {}
    diff_rows: list[str] = []

    for name, meta in data.get("submodules", {}).items():
        cur_tag = meta["tag"]
        cur_sha = meta["commit"]
        latest = resolve_latest_tag(meta["url"], meta["tag_regex"])
        if latest is None:
            print(f"[WARN] No matching tag found for {name}", file=sys.stderr)
            continue
        new_ver, new_tag, new_sha = latest
        if new_tag != cur_tag or new_sha != cur_sha:
            updates[name] = (new_ver, new_tag, new_sha)
            link = release_link(meta["url"], new_tag)
            diff_rows.append(
                f"| `{name}` | `{cur_tag}` → `{new_tag}` | `{cur_sha[:10]}` → `{new_sha[:10]}` | [release]({link}) |"
            )
            print(f"[UPDATE] {name}: {cur_tag} -> {new_tag} ({new_sha})")
        else:
            print(f"[OK]     {name}: up to date at {cur_tag}")

    ca_meta = data.get("cacert", {})
    ca_new_sha: str | None = None
    if ca_meta.get("url"):
        fetched_sha = fetch_cacert_sha256(ca_meta["url"])
        if fetched_sha != ca_meta.get("sha256"):
            ca_new_sha = fetched_sha
            diff_rows.append(
                f"| `cacert.pem` | SHA-256 updated | `{ca_meta.get('sha256', '')[:10]}` → `{fetched_sha[:10]}` | [curl.se]({ca_meta['url']}) |"
            )
            print(f"[UPDATE] cacert.pem: {ca_meta.get('sha256')} -> {fetched_sha}")
        else:
            print("[OK]     cacert.pem: up to date")

    has_updates = bool(updates or ca_new_sha)

    if args.apply and has_updates:
        updated_text = update_toml_text(raw_text, updates, ca_new_sha)
        args.versions.write_text(updated_text, encoding="utf-8")
        for name, (_, _, new_sha) in updates.items():
            sub_path = data["submodules"][name]["path"]
            subprocess.check_call(
                ["git", "update-index", "--cacheinfo", "160000", new_sha, sub_path]
            )

    if args.summary_out:
        if has_updates:
            md = [
                "### Upstream Toolchain Updates",
                "",
                "| Upstream | Version / Tag | Commit | Link |",
                "| --- | --- | --- | --- |",
                *diff_rows,
                "",
                "> PR CI validates the toolchain scripts and verification suite before merge.",
            ]
            args.summary_out.write_text("\n".join(md) + "\n", encoding="utf-8")
        else:
            args.summary_out.write_text("", encoding="utf-8")

    # Also emit machine-readable line for GitHub Actions
    print(json.dumps({"has_updates": has_updates, "count": len(diff_rows)}))
    return 0


if __name__ == "__main__":
    sys.exit(main())
