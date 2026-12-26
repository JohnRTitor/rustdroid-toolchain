#!/usr/bin/env bash
# Cross-compile Rust (rustc, rustdoc, rust-std, cargo, clippy, rustfmt, in-tree
# rust-analyzer, and rust-analyzer-proc-macro-srv) from upstream/rust using
# x.py and Android NDK.
#
# On NixOS: x.py downloads prebuilt stage0 binaries linked against
# /lib64/ld-linux-x86-64.so.2. If `rustdroid-xpy-fhs` (from devenv.nix) is on
# PATH and we are not already inside it, this script re-execs itself inside
# `rustdroid-xpy-fhs` automatically.
#
# Usage:
#   ./scripts/build_rust_toolchain.sh [--target TRIPLE] [--api-level N] [--work-dir DIR] [--output-dir DIR] [--only rustc|rust_std|cargo|clippy_fmt|rust_analyzer|rust_src|all]

set -euo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh
source "${SCRIPT_DIR}/common.sh"

ONLY="all"

usage() {
    cat <<'EOF'
Usage: build_rust_toolchain.sh [OPTIONS]

Options:
  --target TRIPLE        Target triple (default: aarch64-linux-android)
  --api-level N          Android API level (default: 24)
  --work-dir DIR         Working/staging directory
  --output-dir DIR       Output directory for packaged archives
  --formats LIST         Comma-separated formats (default: tar.xz)
  --only WHAT            rustc, rust_std, cargo, clippy_fmt, rust_analyzer, rust_src, or all (default: all)
  --no-strip             Skip llvm-strip during ELF normalization
  --jobs N               Parallel build jobs
EOF
}

sanitize_cross_env
parse_common_args "$@"
for ((i=0; i<${#EXTRA_ARGS[@]}; i++)); do
    case "${EXTRA_ARGS[$i]}" in
        --only) i=$((i+1)); ONLY="${EXTRA_ARGS[$i]:-all}" ;;
        *) die "Unknown argument: ${EXTRA_ARGS[$i]}" ;;
    esac
done

# Auto-enter FHS wrapper on NixOS when stage0 dynamic loader is unavailable.
if [ ! -e /lib64/ld-linux-x86-64.so.2 ] && [ "${IN_RUSTDROID_FHS:-0}" != "1" ]; then
    if command -v rustdroid-xpy-fhs >/dev/null 2>&1; then
        log_info "NixOS detected without /lib64 loader; re-entering rustdroid-xpy-fhs for x.py stage0 ..."
        exec env IN_RUSTDROID_FHS=1 rustdroid-xpy-fhs -c "$(printf '%q ' "$0" "$@")"
    else
        log_warn "No /lib64/ld-linux-x86-64.so.2 found and rustdroid-xpy-fhs not on PATH."
        log_warn "Enable nix-ld or run inside: devenv shell (see devenv.nix / README.md)."
    fi
fi

setup_ndk

# cargo's target dependencies (curl-sys, git2, libgit2-sys) probe pkg-config
# during cross builds; without this they silently link host x86_64
# OpenSSL/curl into Android binaries. Build the Android TLS deps once and
# point openssl-sys at them statically; hide host .pc files so curl/libgit2
# use their bundled sources instead of host libraries.
"${SCRIPT_DIR}/build_tls_deps.sh" \
    --target "${TARGET}" --api-level "${API_LEVEL}" \
    --work-dir "${WORK_DIR}" --output-dir "${OUTPUT_DIR}" --jobs "${JOBS}"
export PKG_CONFIG_LIBDIR=/nonexistent
export PKG_CONFIG_PATH=""
export OPENSSL_DIR="${WORK_DIR}/deps/prefix"
export OPENSSL_STATIC=1

RUST_SRC="$(require_submodule rust)"
RUST_BUILD_DIR="${WORK_DIR}/rust/build"
RUST_PREFIX="${WORK_DIR}/rust/prefix"
BOOTSTRAP_TOML="${WORK_DIR}/rust/bootstrap.toml"

mkdir -p "${RUST_BUILD_DIR}" "${RUST_PREFIX}" "$(dirname "${BOOTSTRAP_TOML}")"

HOST_TRIPLE="$(rustc -vV 2>/dev/null | sed -n 's/^host: //p' || echo "x86_64-unknown-linux-gnu")"
case "${TARGET}" in
    aarch64-linux-android) ENV_TARGET="AARCH64_LINUX_ANDROID" ;;
    armv7a-linux-androideabi) ENV_TARGET="ARMV7A_LINUX_ANDROIDEABI" ;;
    x86_64-linux-android) ENV_TARGET="X86_64_LINUX_ANDROID" ;;
    *) die "Unsupported Rust target: ${TARGET}" ;;
esac

# Render bootstrap.toml from template (never write into upstream/rust or NDK)
sed \
    -e "s|@TARGET@|${TARGET}|g" \
    -e "s|@HOST@|${HOST_TRIPLE}|g" \
    -e "s|@API_LEVEL@|${API_LEVEL}|g" \
    -e "s|@NDK_CLANG@|${NDK_CC}|g" \
    -e "s|@NDK_CLANGXX@|${NDK_CXX}|g" \
    -e "s|@NDK_AR@|${NDK_AR}|g" \
    -e "s|@NDK_RANLIB@|${NDK_RANLIB}|g" \
    -e "s|@NDK_SYSROOT@|${NDK_SYSROOT}|g" \
    -e "s|@PREFIX@|${RUST_PREFIX}|g" \
    -e "s|@CHANNEL@|stable|g" \
    "${REPO_ROOT}/configs/rust-bootstrap.toml.template" > "${BOOTSTRAP_TOML}"

# Export Android cross-compiler env vars for Cargo / cc-rs crates
export "CC_${TARGET//-/_}=${NDK_CC}"
export "CXX_${TARGET//-/_}=${NDK_CXX}"
export "AR_${TARGET//-/_}=${NDK_AR}"
export "RANLIB_${TARGET//-/_}=${NDK_RANLIB}"
export "CARGO_TARGET_${ENV_TARGET}_LINKER=${NDK_CC}"
export "CARGO_TARGET_${ENV_TARGET}_AR=${NDK_AR}"
export BOOTSTRAP_CONFIG="${BOOTSTRAP_TOML}"
export CARGO_HOME="${WORK_DIR}/rust/cargo-home"
mkdir -p "${CARGO_HOME}"

if [ ! -x "${RUST_PREFIX}/bin/rustc" ] \
    || [ ! -x "${RUST_PREFIX}/bin/cargo" ] \
    || [ ! -x "${RUST_PREFIX}/bin/rustdoc" ] \
    || [ ! -x "${RUST_PREFIX}/bin/rust-analyzer" ] \
    || [ ! -x "${RUST_PREFIX}/libexec/rust-analyzer-proc-macro-srv" ]; then
    log_info "Running x.py install (rustc, rustdoc, cargo, rust-std, clippy, rustfmt, rust-analyzer, rust-analyzer-proc-macro-srv) ..."
    (
        cd "${RUST_BUILD_DIR}"
        python3 "${RUST_SRC}/x.py" install \
            --config "${BOOTSTRAP_TOML}" \
            --host "${TARGET}" \
            --target "${TARGET}" \
            -j "${JOBS}" \
            compiler/rustc \
            library/std \
            cargo \
            clippy \
            rustfmt \
            rust-analyzer
    )
    cp -f "${NDK_SYSROOT}/usr/lib/${TARGET}/libc++_shared.so" "${RUST_PREFIX}/lib/libc++_shared.so"
    log_ok "Rust toolchain installed into ${RUST_PREFIX}"
fi

# rustc_llvm links "-lstdc++" for Android, but Bionic only ships libc++ (the
# NDK's libstdc++.so is a stub whose SONAME gets recorded as NEEDED and cannot
# be resolved on-device). Retarget it to the libc++_shared.so we ship.
for elf in \
    "${RUST_PREFIX}"/lib/librustc_driver-*.so \
    "${RUST_PREFIX}"/libexec/rust-analyzer-proc-macro-srv \
    "${RUST_PREFIX}"/bin/rustdoc; do
    [ -e "${elf}" ] || continue
    if "${NDK_READELF}" -d "${elf}" | grep -q 'NEEDED.*libstdc++\.so'; then
        patchelf --replace-needed libstdc++.so libc++_shared.so "${elf}"
        log_info "Retargeted libstdc++.so -> libc++_shared.so in $(basename "${elf}")"
    fi
done

# 1. Stage rustc (compiler binary, rustdoc, driver, C++ runtime, debugger scripts)
if [ "${ONLY}" = "all" ] || [ "${ONLY}" = "rustc" ]; then
    STAGE="${WORK_DIR}/stage/rustc"
    rm -rf "${STAGE}"
    mkdir -p "${STAGE}/bin" "${STAGE}/lib"

    [ -e "${RUST_PREFIX}/bin/rustc" ] || die "Missing built binary: ${RUST_PREFIX}/bin/rustc"
    [ -e "${RUST_PREFIX}/bin/rustdoc" ] || die "Missing built binary: ${RUST_PREFIX}/bin/rustdoc"
    cp -a "${RUST_PREFIX}/bin/rustc" "${STAGE}/bin/"
    cp -a "${RUST_PREFIX}/bin/rustdoc" "${STAGE}/bin/"
    cp -a "${RUST_PREFIX}/lib/librustc_driver"*.so* "${STAGE}/lib/" 2>/dev/null || true
    cp -a "${RUST_PREFIX}/lib/libc++_shared.so" "${STAGE}/lib/" 2>/dev/null || true
    if [ -d "${RUST_PREFIX}/lib/rustlib/etc" ]; then
        mkdir -p "${STAGE}/lib/rustlib"
        cp -a "${RUST_PREFIX}/lib/rustlib/etc" "${STAGE}/lib/rustlib/"
    fi
    if [ -f "${RUST_PREFIX}/etc/target-spec-json-schema.json" ]; then
        mkdir -p "${STAGE}/etc"
        cp -a "${RUST_PREFIX}/etc/target-spec-json-schema.json" "${STAGE}/etc/"
    fi
    if [ -d "${RUST_PREFIX}/share" ]; then
        cp -a "${RUST_PREFIX}/share" "${STAGE}/"
    fi

    run_normalize_elf "${STAGE}"
    package_stage "${STAGE}" "rustc"
fi

# 2. Stage rust_std (target standard library and runtimes)
if [ "${ONLY}" = "all" ] || [ "${ONLY}" = "rust_std" ]; then
    STAGE="${WORK_DIR}/stage/rust_std"
    rm -rf "${STAGE}"
    mkdir -p "${STAGE}/lib/rustlib"

    [ -d "${RUST_PREFIX}/lib/rustlib/${TARGET}" ] || die "Missing rustlib for ${TARGET} in ${RUST_PREFIX}"
    cp -a "${RUST_PREFIX}/lib/rustlib/${TARGET}" "${STAGE}/lib/rustlib/"
    # rust-objcopy (rustlib/<target>/bin) has RUNPATH $ORIGIN and needs the
    # C++ runtime next to it.
    if [ -d "${STAGE}/lib/rustlib/${TARGET}/bin" ]; then
        cp -a "${RUST_PREFIX}/lib/libc++_shared.so" "${STAGE}/lib/rustlib/${TARGET}/bin/" 2>/dev/null || true
    fi

    run_normalize_elf "${STAGE}"
    package_stage "${STAGE}" "rust_std"
fi

# 3. Stage cargo (package manager; CA bundle for crates.io)
if [ "${ONLY}" = "all" ] || [ "${ONLY}" = "cargo" ]; then
    STAGE="${WORK_DIR}/stage/cargo"
    rm -rf "${STAGE}"
    mkdir -p "${STAGE}/bin" "${STAGE}/lib"

    [ -e "${RUST_PREFIX}/bin/cargo" ] || die "Missing built binary: ${RUST_PREFIX}/bin/cargo"
    cp -a "${RUST_PREFIX}/bin/cargo" "${STAGE}/bin/"
    cp -a "${RUST_PREFIX}/lib/libc++_shared.so" "${STAGE}/lib/" 2>/dev/null || true
    if [ -f "${RUST_PREFIX}/etc/bash_completion.d/cargo" ]; then
        mkdir -p "${STAGE}/etc/bash_completion.d"
        cp -a "${RUST_PREFIX}/etc/bash_completion.d/cargo" "${STAGE}/etc/bash_completion.d/"
    fi

    install_cacert "${STAGE}"
    run_normalize_elf "${STAGE}"
    package_stage "${STAGE}" "cargo"
fi

# 4. Stage clippy_fmt (requires rustc's librustc_driver-*.so)
if [ "${ONLY}" = "all" ] || [ "${ONLY}" = "clippy_fmt" ]; then
    STAGE="${WORK_DIR}/stage/clippy_fmt"
    rm -rf "${STAGE}"
    mkdir -p "${STAGE}/bin"

    for bin in clippy-driver cargo-clippy rustfmt cargo-fmt; do
        [ -e "${RUST_PREFIX}/bin/${bin}" ] || die "Missing built binary: ${RUST_PREFIX}/bin/${bin}"
        cp -a "${RUST_PREFIX}/bin/${bin}" "${STAGE}/bin/"
    done

    run_normalize_elf "${STAGE}"
    package_stage "${STAGE}" "clippy_fmt"
fi

# 5. Stage rust_analyzer (built in-tree from upstream/rust, incl. proc-macro server)
if [ "${ONLY}" = "all" ] || [ "${ONLY}" = "rust_analyzer" ]; then
    STAGE="${WORK_DIR}/stage/rust_analyzer"
    rm -rf "${STAGE}"
    mkdir -p "${STAGE}/bin" "${STAGE}/lib" "${STAGE}/libexec"

    [ -e "${RUST_PREFIX}/bin/rust-analyzer" ] || die "Missing built binary: ${RUST_PREFIX}/bin/rust-analyzer"
    [ -e "${RUST_PREFIX}/libexec/rust-analyzer-proc-macro-srv" ] || die "Missing built binary: ${RUST_PREFIX}/libexec/rust-analyzer-proc-macro-srv"
    cp -a "${RUST_PREFIX}/bin/rust-analyzer" "${STAGE}/bin/"
    cp -a "${RUST_PREFIX}/libexec/rust-analyzer-proc-macro-srv" "${STAGE}/libexec/"
    cp -a "${RUST_PREFIX}/lib/libc++_shared.so" "${STAGE}/lib/" 2>/dev/null || true

    run_normalize_elf "${STAGE}"
    package_stage "${STAGE}" "rust_analyzer"
fi

# 6. Stage rust_src (standard library sources for rust-analyzer)
if [ "${ONLY}" = "all" ] || [ "${ONLY}" = "rust_src" ]; then
    STAGE="${WORK_DIR}/stage/rust_src"
    rm -rf "${STAGE}"
    mkdir -p "${STAGE}/lib/rustlib/src/rust"

    cp -a "${RUST_SRC}/library" "${STAGE}/lib/rustlib/src/rust/"
    for license in LICENSE-MIT LICENSE-APACHE COPYRIGHT; do
        if [ -f "${RUST_SRC}/${license}" ]; then
            cp -a "${RUST_SRC}/${license}" "${STAGE}/lib/rustlib/src/rust/"
        fi
    done

    package_stage "${STAGE}" "rust_src"
fi
