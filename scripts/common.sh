#!/usr/bin/env bash
# Shared helpers for rustdroid-toolchain source build scripts.
# Sourced by scripts/build_*.sh; safe on Linux and NixOS.

set -euo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
VERSIONS_FILE="${REPO_ROOT}/versions.toml"

# Default CLI values
TARGET="${TARGET:-aarch64-linux-android}"
API_LEVEL="${API_LEVEL:-24}"
WORK_DIR="${WORK_DIR:-${REPO_ROOT}/build/work}"
OUTPUT_DIR="${OUTPUT_DIR:-${REPO_ROOT}/build/release}"
FORMATS="${FORMATS:-zip,tar.zst}"
STRIP_BINARIES="${STRIP_BINARIES:-1}"
JOBS="${JOBS:-$(command -v nproc >/dev/null 2>&1 && nproc || echo 4)}"
HOST_OS="$(uname -s | tr '[:upper:]' '[:lower:]')"
HOST_ARCH="$(uname -m)"

# Colors (disabled when non-TTY)
if [ -t 1 ]; then
    C_BLUE='\033[0;34m'
    C_GREEN='\033[0;32m'
    C_YELLOW='\033[1;33m'
    C_RED='\033[0;31m'
    C_BOLD='\033[1m'
    C_NC='\033[0m'
else
    C_BLUE=''; C_GREEN=''; C_YELLOW=''; C_RED=''; C_BOLD=''; C_NC=''
fi

log_info()    { echo -e "${C_BLUE}${C_BOLD}[INFO]${C_NC} $*"; }
log_ok()      { echo -e "${C_GREEN}${C_BOLD}[OK]${C_NC} $*"; }
log_warn()    { echo -e "${C_YELLOW}${C_BOLD}[WARN]${C_NC} $*" >&2; }
log_error()   { echo -e "${C_RED}${C_BOLD}[ERROR]${C_NC} $*" >&2; }
die()         { log_error "$*"; exit 1; }

# Scrub Nix wrapper / hardening env vars so host flags never leak into Bionic
# cross-compiles (important when invoked from nix develop / devenv).
sanitize_cross_env() {
    unset NIX_CFLAGS_COMPILE NIX_CFLAGS_LINK NIX_LDFLAGS \
          NIX_LDFLAGS_FOR_TARGET NIX_ENFORCE_NO_NATIVE \
          NIX_HARDENING_ENABLE || true
    export CONFIG_SHELL="$(command -v bash)"
}

# Parse common CLI options accepted by every build_<component>.sh script.
parse_common_args() {
    EXTRA_ARGS=()
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --target)      [ "$#" -ge 2 ] || die "--target requires a value"; TARGET="$2"; shift 2 ;;
            --api-level)   [ "$#" -ge 2 ] || die "--api-level requires a value"; API_LEVEL="$2"; shift 2 ;;
            --work-dir)    [ "$#" -ge 2 ] || die "--work-dir requires a value"; WORK_DIR="$2"; shift 2 ;;
            --output-dir)  [ "$#" -ge 2 ] || die "--output-dir requires a value"; OUTPUT_DIR="$2"; shift 2 ;;
            --formats)     [ "$#" -ge 2 ] || die "--formats requires a value"; FORMATS="$2"; shift 2 ;;
            --jobs|-j)     [ "$#" -ge 2 ] || die "--jobs requires a value"; JOBS="$2"; shift 2 ;;
            --no-strip)    STRIP_BINARIES=0; shift ;;
            --help|-h)     if declare -F usage >/dev/null; then usage; exit 0; fi; exit 0 ;;
            *)             EXTRA_ARGS+=("$1"); shift ;;
        esac
    done
    mkdir -p "${WORK_DIR}" "${OUTPUT_DIR}"
}

# Read a value from versions.toml using Python 3 stdlib tomllib (3.11+).
read_version_toml() {
    local dotted_key="$1"
    python3 - "$VERSIONS_FILE" "$dotted_key" <<'PY'
import sys, tomllib
with open(sys.argv[1], "rb") as f:
    cur = tomllib.load(f)
for part in sys.argv[2].split("."):
    cur = cur[part]
if isinstance(cur, (list, tuple)):
    print(",".join(str(x) for x in cur))
else:
    print(cur)
PY
}

# Locate and validate Android NDK without ever writing into it (read-only safe
# for /nix/store/.../ndk-bundle).
setup_ndk() {
    local ndk="${ANDROID_NDK_ROOT:-${ANDROID_NDK_HOME:-${ANDROID_NDK:-}}}"
    if [ -z "${ndk}" ]; then
        for candidate in \
            "${ANDROID_HOME:-}/ndk/"* \
            "${ANDROID_SDK_ROOT:-}/ndk/"* \
            "/usr/local/lib/android/sdk/ndk/"*; do
            if [ -d "${candidate}/toolchains/llvm/prebuilt" ]; then
                ndk="${candidate}"
            fi
        done
    fi
    [ -n "${ndk}" ] && [ -d "${ndk}" ] || die "Android NDK not found. Set ANDROID_NDK_ROOT."

    local host_tag="linux-x86_64"
    case "${HOST_OS}-${HOST_ARCH}" in
        linux-x86_64)  host_tag="linux-x86_64" ;;
        darwin-arm64)  host_tag="darwin-arm64" ;;
        darwin-x86_64) host_tag="darwin-x86_64" ;;
        *)             die "Unsupported NDK host platform: ${HOST_OS}-${HOST_ARCH}" ;;
    esac

    export ANDROID_NDK_ROOT="${ndk}"
    export ANDROID_NDK_HOME="${ndk}"
    export NDK_PREBUILT="${ndk}/toolchains/llvm/prebuilt/${host_tag}"
    export NDK_BIN="${NDK_PREBUILT}/bin"
    export NDK_SYSROOT="${NDK_PREBUILT}/sysroot"
    export NDK_CMAKE_TOOLCHAIN="${ndk}/build/cmake/android.toolchain.cmake"

    # API-specific Clang wrapper (e.g. aarch64-linux-android24-clang)
    local triple="${TARGET}"
    export NDK_CC="${NDK_BIN}/${triple}${API_LEVEL}-clang"
    export NDK_CXX="${NDK_BIN}/${triple}${API_LEVEL}-clang++"
    export NDK_AR="${NDK_BIN}/llvm-ar"
    export NDK_RANLIB="${NDK_BIN}/llvm-ranlib"
    export NDK_STRIP="${NDK_BIN}/llvm-strip"
    export NDK_OBJCOPY="${NDK_BIN}/llvm-objcopy"
    export NDK_READELF="${NDK_BIN}/llvm-readelf"
    export NDK_NM="${NDK_BIN}/llvm-nm"
    export NDK_LD="${NDK_BIN}/ld.lld"

    [ -x "${NDK_CC}" ] || die "NDK compiler not found: ${NDK_CC}"
    [ -d "${NDK_SYSROOT}" ] || die "NDK sysroot not found: ${NDK_SYSROOT}"

    case "${TARGET}" in
        aarch64-linux-android) export ANDROID_ABI="arm64-v8a"; export OPENSSL_TARGET="android-arm64" ;;
        armv7a-linux-androideabi|arm-linux-androideabi) export ANDROID_ABI="armeabi-v7a"; export OPENSSL_TARGET="android-arm" ;;
        x86_64-linux-android) export ANDROID_ABI="x86_64"; export OPENSSL_TARGET="android-x86_64" ;;
        *) die "Unsupported target triple: ${TARGET}" ;;
    esac

    # Optional sccache acceleration
    if command -v sccache >/dev/null 2>&1 && [ "${DISABLE_SCCACHE:-0}" != "1" ]; then
        export RUSTC_WRAPPER="sccache"
        export CMAKE_C_COMPILER_LAUNCHER="sccache"
        export CMAKE_CXX_COMPILER_LAUNCHER="sccache"
    fi

    log_info "Using NDK: ${ANDROID_NDK_ROOT} (read-only safe)"
    log_info "Target: ${TARGET} (ABI=${ANDROID_ABI}, API=${API_LEVEL})"
}

# Fetch and verify the pinned Mozilla CA bundle into ${WORK_DIR}/ca/cert.pem.
fetch_cacert() {
    local url sha256 dest
    url="$(read_version_toml cacert.url)"
    sha256="$(read_version_toml cacert.sha256)"
    dest="${WORK_DIR}/ca/cert.pem"
    mkdir -p "$(dirname "${dest}")"

    if [ -f "${dest}" ]; then
        if echo "${sha256}  ${dest}" | sha256sum -c --status 2>/dev/null; then
            echo "${dest}"
            return 0
        fi
        log_warn "Cached CA bundle digest mismatch; re-downloading."
    fi

    curl -fsSL --retry 3 "${url}" -o "${dest}.part"
    echo "${sha256}  ${dest}.part" | sha256sum -c - >/dev/null \
        || die "CA bundle SHA-256 verification failed for ${url}"
    mv "${dest}.part" "${dest}"
    echo "${dest}"
}

# Copy the verified CA bundle into <stage_dir>/etc/tls/cert.pem.
install_cacert() {
    local stage_dir="$1"
    local ca_file
    ca_file="$(fetch_cacert)"
    mkdir -p "${stage_dir}/etc/tls"
    cp -f "${ca_file}" "${stage_dir}/etc/tls/cert.pem"
    chmod 0644 "${stage_dir}/etc/tls/cert.pem"
}

# Normalize ELFs in a staging directory (rpath, strip, audit).
run_normalize_elf() {
    local stage_dir="$1"
    local extra=()
    [ "${STRIP_BINARIES}" = "1" ] && extra+=("--strip")
    "${SCRIPT_DIR}/normalize_elf.sh" "${extra[@]}" "${stage_dir}"
}

# Require a submodule directory to be populated.
require_submodule() {
    local name="$1"
    local dir="${REPO_ROOT}/upstream/${name}"
    if [ ! -e "${dir}/.git" ] && [ -z "$(ls -A "${dir}" 2>/dev/null || true)" ]; then
        die "Submodule upstream/${name} is empty. Run: git submodule update --init --depth 1 upstream/${name}"
    fi
    echo "${dir}"
}

# Package a staging directory into requested archive format(s): zip and/or tar.zst.
# Archives are strictly rooted at the staging dir (bin/, lib/, share/, etc/).
package_stage() {
    local stage_dir="$1"
    local stem="$2"
    local abs_out
    abs_out="$(cd "${OUTPUT_DIR}" && pwd)"

    [ -d "${stage_dir}" ] || die "Staging directory does not exist: ${stage_dir}"

    IFS=',' read -r -a fmt_list <<< "${FORMATS}"
    for fmt in "${fmt_list[@]}"; do
        fmt="${fmt// /}"
        case "${fmt}" in
            zip)
                local archive="${abs_out}/${stem}.zip"
                rm -f "${archive}"
                log_info "Packaging ${stem}.zip ..."
                (
                    cd "${stage_dir}"
                    # Preserve symlinks (-y) and emit deterministic timestamps/paths.
                    zip -r -9 -y -q "${archive}" . -x '*.part'
                )
                log_ok "Wrote ${archive} ($(du -h "${archive}" | awk '{print $1}'))"
                ;;
            tar.zst)
                command -v zstd >/dev/null 2>&1 || die "zstd is required to build .tar.zst archives"
                local archive="${abs_out}/${stem}.tar.zst"
                rm -f "${archive}"
                log_info "Packaging ${stem}.tar.zst ..."
                (
                    cd "${stage_dir}"
                    tar --sort=name --mtime='UTC 1970-01-01' --owner=0 --group=0 --numeric-owner \
                        -cf - . | zstd -19 -T0 -q -o "${archive}"
                )
                log_ok "Wrote ${archive} ($(du -h "${archive}" | awk '{print $1}'))"
                ;;
            "") ;;
            *) die "Unknown archive format '${fmt}' (expected zip or tar.zst)" ;;
        esac
    done
}
