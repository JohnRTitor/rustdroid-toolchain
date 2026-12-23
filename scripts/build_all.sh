#!/usr/bin/env bash
# Orchestrator & dedicated local build script for rustdroid-toolchain.
#
# All components are built 100% from pinned git submodules under upstream/
# (plus the SHA-256-verified Mozilla CA bundle in versions.toml).
#
# Host dependencies:
#   bash, coreutils, findutils, sed, grep, awk, tar, gzip, xz, bzip2,
#   patch, diffutils, which, file, binutils, patchelf, make,
#   cmake, ninja (host build tool only), pkg-config, autoconf, automake,
#   libtool, gettext, perl, python3 (>=3.11), curl, git, host gcc/clang,
#   and Android NDK (r27+; set ANDROID_NDK_ROOT). Optional: sccache.
#
# NixOS users:
#   Run inside `devenv shell` (devenv.nix uses stdenvNoCC + hardeningDisable and
#   provides `rustdroid-xpy-fhs` so upstream/rust's x.py stage0 runs cleanly).
#   Ensure TMPDIR points to a disk-backed directory (default: ./build/tmp).
#
# Usage:
#   ./scripts/build_all.sh [COMMAND] [OPTIONS]
#
# Commands:
#   fetch      Init/sync shallow submodules and fetch+verify Mozilla CA bundle
#   build      Build and package selected components
#   package    Alias for build (stages and packages archives)
#   manifest   Generate toolchain-release.json and SHA256SUMS
#   verify     Run scripts/verify_toolchain.py on the output directory
#   all        fetch + build + manifest + verify (default)

set -euo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh
source "${SCRIPT_DIR}/common.sh"

DEFAULT_COMPONENTS="clang_toolchain,linker_tools,rustc,rust_std,cargo,rust_analyzer,clippy_fmt,rust_src,git_aarch64,shell_utils,curl_aarch64"
COMPONENTS="${COMPONENTS:-${DEFAULT_COMPONENTS}}"
VERSION="${VERSION:-$(read_version_toml toolchain.version)}"
TAG="${TAG:-$(read_version_toml toolchain.tag_prefix)${VERSION}}"
COMMAND="all"

usage() {
    cat <<EOF
Usage: $0 [COMMAND] [OPTIONS]

Commands:
  fetch                  Verify/fetch shallow submodules and pinned cacert.pem
  build                  Build and package selected components
  package                Alias for build
  manifest               Generate toolchain-release.json and SHA256SUMS
  verify                 Verify archives, ELFs, RUNPATH, manifest, and checksums
  all                    Run fetch + build + manifest + verify (default)

Options:
  --components LIST      Comma-separated component IDs (default: all 8)
                         Valid: ${DEFAULT_COMPONENTS}
  --version VER          Release version (default from versions.toml: ${VERSION})
  --tag TAG              Release tag (default: ${TAG})
  --target TRIPLE        Target triple (default: ${TARGET})
  --api-level N          Android API level (default: ${API_LEVEL})
  --work-dir DIR         Work/staging directory (default: ${WORK_DIR})
  --output-dir DIR       Output release directory (default: ${OUTPUT_DIR})
  --formats LIST         Archive formats (default: ${FORMATS})
  --jobs N               Parallel build jobs (default: ${JOBS})
  --no-strip             Do not strip debug symbols
  --check-deps           Print host dependency status and exit
  -h, --help             Show this help message
EOF
}

check_deps() {
    local required=(
        bash git curl python3 make cmake ninja patchelf readelf
        tar xz bzip2 perl autoconf automake pkg-config
    )
    local missing=0
    for tool in "${required[@]}"; do
        if command -v "${tool}" >/dev/null 2>&1; then
            printf "  [ok]      %-14s %s\n" "${tool}" "$(command -v "${tool}")"
        else
            printf "  [MISSING] %-14s\n" "${tool}"
            missing=1
        fi
    done
    local pyver
    pyver="$(python3 -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")' 2>/dev/null || echo "0.0")"
    echo "  [info]    python3 version: ${pyver} (3.11+ required for tomllib)"
    if [ -n "${ANDROID_NDK_ROOT:-${ANDROID_NDK_HOME:-}}" ]; then
        echo "  [ok]      ANDROID_NDK_ROOT=${ANDROID_NDK_ROOT:-${ANDROID_NDK_HOME}}"
    else
        echo "  [MISSING] ANDROID_NDK_ROOT (set to Android NDK r27+)"
        missing=1
    fi
    return "${missing}"
}

if [ "$#" -gt 0 ] && [[ "$1" != -* ]]; then
    COMMAND="$1"
    shift
fi

sanitize_cross_env
CHECK_DEPS_ONLY=0
while [ "$#" -gt 0 ]; do
    case "$1" in
        --components) COMPONENTS="$2"; shift 2 ;;
        --version)    VERSION="$2"; TAG="$(read_version_toml toolchain.tag_prefix)${VERSION}"; shift 2 ;;
        --tag)        TAG="$2"; shift 2 ;;
        --target)     TARGET="$2"; shift 2 ;;
        --api-level)  API_LEVEL="$2"; shift 2 ;;
        --work-dir)   WORK_DIR="$2"; shift 2 ;;
        --output-dir) OUTPUT_DIR="$2"; shift 2 ;;
        --formats)    FORMATS="$2"; shift 2 ;;
        --jobs|-j)    JOBS="$2"; shift 2 ;;
        --no-strip)   STRIP_BINARIES=0; shift ;;
        --check-deps) CHECK_DEPS_ONLY=1; shift ;;
        -h|--help)    usage; exit 0 ;;
        *)            die "Unknown argument: $1" ;;
    esac
done

if [ "${CHECK_DEPS_ONLY}" = "1" ]; then
    check_deps
    exit $?
fi

mkdir -p "${WORK_DIR}" "${OUTPUT_DIR}"
# Canonicalize so relative --work-dir/--output-dir values are safe for
# component scripts and TMPDIR (they all expect absolute paths).
WORK_DIR="$(cd "${WORK_DIR}" && pwd)"
OUTPUT_DIR="$(cd "${OUTPUT_DIR}" && pwd)"
if [ -z "${TMPDIR:-}" ]; then
    export TMPDIR="${WORK_DIR}/tmp"
    mkdir -p "${TMPDIR}"
fi

COMMON_FLAGS=(
    --target "${TARGET}"
    --api-level "${API_LEVEL}"
    --work-dir "${WORK_DIR}"
    --output-dir "${OUTPUT_DIR}"
    --formats "${FORMATS}"
    --jobs "${JOBS}"
)
[ "${STRIP_BINARIES}" = "0" ] && COMMON_FLAGS+=(--no-strip)

do_fetch() {
    log_info "Checking git submodules under upstream/ ..."
    if [ -d "${REPO_ROOT}/.git" ]; then
        git -C "${REPO_ROOT}" submodule update --init --depth 1 || {
            log_warn "git submodule update failed; continuing with already-populated directories."
        }
    fi
    local ca
    ca="$(fetch_cacert)"
    log_ok "Verified Mozilla CA bundle at ${ca}"
}

do_build() {
    IFS=',' read -r -a comp_list <<< "${COMPONENTS}"
    local want_clang=0 want_linker=0 want_rustc=0 want_std=0 want_cargo=0 want_ra=0 want_clippy=0 want_rust_src=0 want_git=0 want_shell=0 want_curl=0
    for c in "${comp_list[@]}"; do
        case "${c// /}" in
            clang_toolchain) want_clang=1 ;;
            linker_tools)    want_linker=1 ;;
            rustc)           want_rustc=1 ;;
            rust_std)        want_std=1 ;;
            cargo)           want_cargo=1 ;;
            rust_analyzer)   want_ra=1 ;;
            clippy_fmt)      want_clippy=1 ;;
            rust_src)        want_rust_src=1 ;;
            git_aarch64)     want_git=1 ;;
            shell_utils)     want_shell=1 ;;
            curl_aarch64)    want_curl=1 ;;
            all)             want_clang=1; want_linker=1; want_rustc=1; want_std=1; want_cargo=1; want_ra=1; want_clippy=1; want_rust_src=1; want_git=1; want_shell=1; want_curl=1 ;;
            "") ;;
            *) die "Unknown component id: ${c}" ;;
        esac
    done

    # Group LLVM & Rust builds so each huge compiler compiles only once.
    if [ "${want_clang}" = "1" ] && [ "${want_linker}" = "1" ]; then
        "${SCRIPT_DIR}/build_clang_toolchain.sh" "${COMMON_FLAGS[@]}" --only both
    elif [ "${want_clang}" = "1" ]; then
        "${SCRIPT_DIR}/build_clang_toolchain.sh" "${COMMON_FLAGS[@]}" --only clang_toolchain
    elif [ "${want_linker}" = "1" ]; then
        "${SCRIPT_DIR}/build_linker_tools.sh" "${COMMON_FLAGS[@]}"
    fi

    if [ "${want_rustc}" = "1" ] || [ "${want_std}" = "1" ] || [ "${want_cargo}" = "1" ] || [ "${want_ra}" = "1" ] || [ "${want_clippy}" = "1" ] || [ "${want_rust_src}" = "1" ]; then
        if [ "${want_rustc}" = "1" ] && [ "${want_std}" = "1" ] && [ "${want_cargo}" = "1" ] && [ "${want_ra}" = "1" ] && [ "${want_clippy}" = "1" ] && [ "${want_rust_src}" = "1" ]; then
            "${SCRIPT_DIR}/build_rust_toolchain.sh" "${COMMON_FLAGS[@]}" --only all
        else
            [ "${want_rustc}" = "1" ]   && "${SCRIPT_DIR}/build_rust.sh" "${COMMON_FLAGS[@]}"
            [ "${want_std}" = "1" ]     && "${SCRIPT_DIR}/build_rust_std.sh" "${COMMON_FLAGS[@]}"
            [ "${want_cargo}" = "1" ]   && "${SCRIPT_DIR}/build_cargo.sh" "${COMMON_FLAGS[@]}"
            [ "${want_ra}" = "1" ]      && "${SCRIPT_DIR}/build_rust_analyzer.sh" "${COMMON_FLAGS[@]}"
            [ "${want_clippy}" = "1" ]  && "${SCRIPT_DIR}/build_clippy_fmt.sh" "${COMMON_FLAGS[@]}"
            [ "${want_rust_src}" = "1" ] && "${SCRIPT_DIR}/build_rust_toolchain.sh" "${COMMON_FLAGS[@]}" --only rust_src
        fi
    fi

    [ "${want_git}" = "1" ]   && "${SCRIPT_DIR}/build_git.sh" "${COMMON_FLAGS[@]}"
    [ "${want_shell}" = "1" ] && "${SCRIPT_DIR}/build_shell_utils.sh" "${COMMON_FLAGS[@]}"
    [ "${want_curl}" = "1" ]  && "${SCRIPT_DIR}/build_curl.sh" "${COMMON_FLAGS[@]}"
    # A component that wasn't selected leaves the last `[ ... ] && ...` list
    # with status 1; don't report the whole build as failed for that.
    return 0
}

do_manifest() {
    python3 "${SCRIPT_DIR}/generate_manifest.py" \
        --versions "${VERSIONS_FILE}" \
        --output-dir "${OUTPUT_DIR}" \
        --version "${VERSION}" \
        --tag "${TAG}" \
        --target "${TARGET}" \
        --api-level "${API_LEVEL}" \
        --formats "${FORMATS}"
}

do_verify() {
    python3 "${SCRIPT_DIR}/verify_toolchain.py" \
        --versions "${VERSIONS_FILE}" \
        --release-dir "${OUTPUT_DIR}"
}

case "${COMMAND}" in
    fetch)          do_fetch ;;
    build|package)  do_build ;;
    manifest)       do_manifest ;;
    verify)         do_verify ;;
    all)            do_fetch; do_build; do_manifest; do_verify ;;
    *)              die "Unknown command: ${COMMAND} (expected fetch, build, package, manifest, verify, all)" ;;
esac
