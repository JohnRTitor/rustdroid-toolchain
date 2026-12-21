# rustdroid-toolchain

Standalone repository that builds and publishes a **100% source-built**, relocatable, Bionic-linked `aarch64-linux-android` (API 24+) IDE toolchain as GitHub Releases (`.tar.xz`), consumable directly by **RustDroid** via:

```sh
flutter build apk --dart-define=RUSTDROID_TOOLCHAIN_REPO=<owner>/rustdroid-toolchain
```

---

## Architecture

Every archive is rooted at the toolchain prefix (`bin/`, `lib/`, `share/`, `libexec/`, `etc/tls/cert.pem`) with relative `RUNPATH` (`$ORIGIN/../lib` for binaries, `$ORIGIN` for `lib/*.so`, `$ORIGIN/../../lib` for `libexec/*/*`) and `PT_INTERP` verified as `/system/bin/linker64`. No hardcoded `/data/data/com.termux/...` or `/nix/store/...` paths are allowed.

### Modular Components

| Component ID | Archive stem | Contents | Requires | Upstream source |
| --- | --- | --- | --- | --- |
| `clang_toolchain` | `clang_toolchain_aarch64` | `clang`, `clang++`, `cc`, `c++`, `llvm-*`, `libLLVM.so`, `libc++_shared.so`, resource headers, `etc/tls/cert.pem` | — | `upstream/llvm-project` |
| `linker_tools` | `linker_tools` | `lld`, `ld.lld`, `llvm-ar`, `llvm-objcopy`, `llvm-strip`, `llvm-ranlib`, etc. | `clang_toolchain` | `upstream/llvm-project` |
| `rust_aarch64` | `rust_aarch64` | `rustc`, `cargo`, `rust-std-aarch64-linux-android`, `librustc_driver-*.so`, target dylibs | — | `upstream/rust` |
| `rust_analyzer` | `rust_analyzer` | `rust-analyzer` LSP (built in-tree via `x.py`) | — | `upstream/rust` |
| `clippy_fmt` | `clippy_fmt` | `clippy-driver`, `cargo-clippy`, `rustfmt`, `cargo-fmt` | `rust_aarch64` | `upstream/rust` |
| `git_aarch64` | `git_aarch64` | `git`, `libexec/git-core/`, `share/git-core/templates/`, TLS libs, `etc/tls/cert.pem` | — | `upstream/git` + `zlib`/`openssl`/`curl` |
| `shell_utils` | `shell_utils_aarch64` | Minimal GPLv2 BusyBox multi-call binary + symlink manifest + `bin/rustdroid-sh-env` | — | `upstream/busybox` |
| `curl_aarch64` | `curl_aarch64` | `curl` CLI + `libcurl.so`/`libssl.so`/`libcrypto.so`/`libz.so` + `etc/tls/cert.pem` | — | `upstream/curl` + `zlib`/`openssl` |

All archives are published in **`.tar.xz`** format only (`xz -9e -T0 --memlimit-compress=75%`) for maximum compression ratio.

### Git Submodules & Licensing

All tool sources live as shallow git submodules under `upstream/`, pinned in both `.gitmodules` and [`versions.toml`](versions.toml):

- `upstream/llvm-project` (`Apache-2.0 WITH LLVM-exception`)
- `upstream/rust` (`MIT OR Apache-2.0`) — also builds in-tree `rust-analyzer` for guaranteed `rustc`/sysroot ABI match
- `upstream/git` (`GPL-2.0-only`)
- `upstream/busybox` (`GPL-2.0-only`) — pinned at the exact built commit for GPLv2 source availability; license text ships in `share/shell_utils/LICENSE-BusyBox-GPLv2`
- `upstream/zlib` (`Zlib`)
- `upstream/openssl` (`Apache-2.0`)
- `upstream/curl` (`curl`)
- Mozilla CA bundle (`https://curl.se/ca/cacert.pem`) pinned by SHA-256 in `versions.toml`

### BusyBox Minimal Applet Profile

Configured via [`configs/busybox-android-aarch64.config`](configs/busybox-android-aarch64.config):

- **Kept:** core shell (`sh`/`ash`), exec (`env`, `which`, `xargs`, `timeout`, ...), file ops (`ls`, `cat`, `cp`, `mv`, `rm`, `find`, `sha256sum`, ...), text/build tools (`grep`, `sed`, `awk`, `diff`, `patch`, ...), archives (`tar`, `gzip`/`gunzip`/`zcat`, `xz`/`unxz`, `bzip2`/`bunzip2`), plus **`less`** and **`watch`**.
- **Stripped:** root/init/mount/system tools, network daemons & raw-socket tools (incl. `wget`), editors/extra pagers (`vi`, `ed`, `more`, `man`, `stty`), extra archive formats (`ar`, `cpio`, `rpm`, `dpkg`, `lzop`, `lz4`), device/console/misc bloat (incl. `xxd`, `hexdump`), and glibc-only features (`UTMP`, `WTMP`, `PAM`, `SELINUX`, `shadow`, `RPC`, `crypt()`).

---

## Git Runtime Relocation

Because Android sandboxes do not share a fixed `/usr` prefix, configure these environment variables when executing `git`:

```sh
export GIT_EXEC_PATH="<toolchain-prefix>/libexec/git-core"
export GIT_TEMPLATE_DIR="<toolchain-prefix>/share/git-core/templates"
export GIT_SSL_CAINFO="<toolchain-prefix>/etc/tls/cert.pem"
```

The `bin/rustdroid-sh-env` wrapper in `shell_utils_aarch64` sets these automatically relative to its own directory.

---

## Local Builds

### Linux (Standard)

```sh
# 1. Inspect host dependencies and ANDROID_NDK_ROOT
./scripts/build_all.sh --check-deps

# 2. Fetch submodules and verify Mozilla CA bundle
./scripts/build_all.sh fetch

# 3. Build everything (or pass --components git_aarch64,shell_utils,curl_aarch64)
./scripts/build_all.sh all --version 0.1.0 --jobs "$(nproc)"
```

Every component script (`scripts/build_<component>.sh`) accepts `--target`, `--api-level`, `--work-dir`, `--output-dir`, `--formats`, and `--jobs`.

### NixOS / `devenv`

`devenv.nix` (paired with `devenv.yaml`) handles five NixOS-specific cross-compilation gotchas automatically and provides helper scripts (`check-deps`, `test-tools`, `verify`, `build-all`, `build-git`, `build-shell-utils`, `build-curl`):

1. **`rust-lang/rust` stage0 loader:** `x.py` downloads prebuilt stage0 binaries linked against `/lib64/ld-linux-x86-64.so.2`. Enter the shell with `devenv shell` (or `direnv allow`), and `scripts/build_rust_toolchain.sh` automatically re-execs inside the provided `rustdroid-xpy-fhs` (`pkgs.buildFHSEnv`) wrapper (or enable `nix-ld`).
2. **Clean cross-compile environment:** Uses `stdenv = pkgs.stdenvNoCC` with `hardeningDisable = [ "all" ]` and scrubs `NIX_CFLAGS_COMPILE`/`NIX_LDFLAGS` so host flags never leak into Bionic builds.
3. **Read-only `/nix/store` NDK:** Build scripts never modify `$ANDROID_NDK_ROOT`; compiler wrappers and staging files live strictly under `$WORK_DIR`.
4. **Shebangs:** All scripts use `#!/usr/bin/env bash` and export `CONFIG_SHELL="$(command -v bash)"`.
5. **Host build tools & `TMPDIR`:** `cmake` and `ninja` are provided purely as host build dependencies (Ninja is *not* packaged for Android). `TMPDIR` defaults to `$PWD/build/tmp` so large LLVM/Rust builds stay off small RAM-backed `tmpfs` mounts.

Run `devenv test` to execute `bash -n`, Python syntax checks, and the unit test suite.

---

## Release Contract & RustDroid Integration

Each GitHub Release is tagged at `${GITHUB_SHA}` and uploads:

- All component `.tar.xz` archives
- `toolchain-release.json` (`schema_version: 1`, `name`, `version`, `tag`, `target`, `api_level`, `published_at`, `build_mode`, `assets[]` with `id`, `filename`, `size`, `sha256`, `install_path`, `requires`, `version`, `description`)
- `SHA256SUMS` (standard `sha256sum` format covering every `.tar.xz`)

Only clean `MAJOR.MINOR.PATCH` tags (`toolchain-v1.2.3`) publish as latest; dev/RC/nightly versions publish with `--prerelease`.

> **RustDroid note:** RustDroid's manifest parser reads `filename` / `size` / `install_path` (in addition to camelCase aliases) and currently knows essential IDs `clang_toolchain`, `rust_aarch64`, `rust_analyzer`, `clippy_fmt`, and `linker_tools`. `git_aarch64`, `shell_utils`, and `curl_aarch64` are published cleanly alongside them in the manifest and `SHA256SUMS`. Ensure RustDroid's installer handles `.tar.xz` extraction (not just `.zip`).

---

## CI/CD Workflows & Branch Protection

1. **[`.github/workflows/build-release.yml`](.github/workflows/build-release.yml)**
   - Runs unit tests & `bash -n` checks, then builds component groups in parallel matrix jobs with aggressive runner disk cleanup before `llvm-project` and `rust`, Android NDK caching, and `sccache`.
   - Verifies `.tar.xz` path-traversal/symlink safety, AArch64 ELF headers, `/system/bin/linker64`, `RUNPATH`, manifest schema, and `SHA256SUMS`.
   - Publishes via `gh release create` using `GITHUB_TOKEN` (never on `pull_request`).
2. **[`.github/workflows/update-submodules.yml`](.github/workflows/update-submodules.yml)**
   - Runs weekly (Mondays 04:23 UTC) and on `workflow_dispatch`.
   - Resolves the latest **stable** tag (peeled commit SHA `^{}`) for each submodule + Mozilla `cacert.pem` SHA-256.
   - Opens/updates a single deduplicated PR (`chore/bump-upstream`) and validates via `workflow_call` (commits pushed with `GITHUB_TOKEN` don't trigger follow-up workflows on their own).
   - **Tagging remains manual** after merging the validated PR:
     ```sh
     git tag -a toolchain-v0.2.0 -m "Release 0.2.0"
     git push origin toolchain-v0.2.0
     ```

**Recommended GitHub settings:**
- Enable branch protection on `main` requiring the `Test manifest & verifier tools` and `Manifest, checksum & ELF verification` checks before merge.
- Under *Settings → Actions → General → Workflow permissions*, allow GitHub Actions to create and approve pull requests (required for `update-submodules.yml`).

All third-party GitHub Actions are pinned to full commit SHAs with least-privilege `permissions:`.

---

## Verifying Archives Manually

```sh
# 1. Verify SHA-256 digests
(cd build/release && sha256sum -c SHA256SUMS)

# 2. Run full automated verifier
python3 scripts/verify_toolchain.py --versions versions.toml --release-dir build/release

# 3. Run unit tests
python3 -m unittest discover -s tests -v

# 4. Inspect an extracted binary
readelf -h -l -d bin/clang | grep -E 'Machine|interpreter|RUNPATH|NEEDED'
```

## Adding a New Tool / Submodule

1. Add the submodule under `upstream/<name>` and record its release tag, regex, peeled commit SHA, and license in `versions.toml`.
2. Add a `[components.<id>]` entry in `versions.toml` with `archive_stem`, `install_path`, `requires`, and `essential_bins`.
3. Add `scripts/build_<name>.sh` sourcing `scripts/common.sh` (calling `sanitize_cross_env`, `parse_common_args`, `setup_ndk`, `run_normalize_elf`, `package_stage`).
4. Wire the component into `scripts/build_all.sh` and the matrix in `.github/workflows/build-release.yml`.
