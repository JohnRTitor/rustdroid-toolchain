#!/usr/bin/env bash
# Cross-compile zlib, OpenSSL, and curl from upstream/ submodules for
# aarch64-linux-android (API 24+), installing shared libraries and headers into
# ${WORK_DIR}/deps/prefix so git and curl_aarch64 can link against them.
#
# Usage:
#   ./scripts/build_tls_deps.sh [--target TRIPLE] [--api-level N] [--work-dir DIR] [--output-dir DIR]

set -euo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh
source "${SCRIPT_DIR}/common.sh"

usage() {
    cat <<'EOF'
Usage: build_tls_deps.sh [--target TRIPLE] [--api-level N] [--work-dir DIR] [--output-dir DIR] [--jobs N]

Cross-compiles upstream/zlib, upstream/openssl, and upstream/curl into
<work-dir>/deps/prefix for Android Bionic.
EOF
}

sanitize_cross_env
parse_common_args "$@"
setup_ndk

DEPS_PREFIX="${WORK_DIR}/deps/prefix"
mkdir -p "${DEPS_PREFIX}" "${WORK_DIR}/deps"

ZLIB_SRC="$(require_submodule zlib)"
OPENSSL_SRC="$(require_submodule openssl)"
CURL_SRC="$(require_submodule curl)"

# ------------------------------------------------------------------------------
# 1. zlib
# ------------------------------------------------------------------------------
ZLIB_BUILD="${WORK_DIR}/deps/zlib-build"
if [ ! -f "${DEPS_PREFIX}/lib/libz.so" ]; then
    log_info "Building zlib for ${TARGET} (API ${API_LEVEL})..."
    rm -rf "${ZLIB_BUILD}" && mkdir -p "${ZLIB_BUILD}"
    cmake -S "${ZLIB_SRC}" -B "${ZLIB_BUILD}" -G Ninja \
        -DCMAKE_TOOLCHAIN_FILE="${NDK_CMAKE_TOOLCHAIN}" \
        -DANDROID_ABI="${ANDROID_ABI}" \
        -DANDROID_PLATFORM="android-${API_LEVEL}" \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_INSTALL_PREFIX="${DEPS_PREFIX}" \
        -DZLIB_BUILD_EXAMPLES=OFF
    cmake --build "${ZLIB_BUILD}" -j "${JOBS}"
    cmake --install "${ZLIB_BUILD}"
    log_ok "zlib installed into ${DEPS_PREFIX}"
else
    log_info "zlib already built in ${DEPS_PREFIX}"
fi

# ------------------------------------------------------------------------------
# 2. OpenSSL
# ------------------------------------------------------------------------------
OPENSSL_BUILD="${WORK_DIR}/deps/openssl-build"
if [ ! -f "${DEPS_PREFIX}/lib/libssl.so" ]; then
    log_info "Building OpenSSL (${OPENSSL_TARGET}) for ${TARGET} (API ${API_LEVEL})..."
    rm -rf "${OPENSSL_BUILD}" && mkdir -p "${OPENSSL_BUILD}"
    (
        cd "${OPENSSL_BUILD}"
        export ANDROID_NDK_ROOT="${ANDROID_NDK_ROOT}"
        export PATH="${NDK_BIN}:${PATH}"
        perl "${OPENSSL_SRC}/Configure" "${OPENSSL_TARGET}" \
            "-D__ANDROID_API__=${API_LEVEL}" \
            --prefix="${DEPS_PREFIX}" \
            --openssldir="${DEPS_PREFIX}/etc/tls" \
            --libdir=lib \
            shared no-tests no-docs no-ui-console zlib \
            --with-zlib-include="${DEPS_PREFIX}/include" \
            --with-zlib-lib="${DEPS_PREFIX}/lib"
        make -j "${JOBS}"
        make install_sw
    )
    log_ok "OpenSSL installed into ${DEPS_PREFIX}"
else
    log_info "OpenSSL already built in ${DEPS_PREFIX}"
fi

# ------------------------------------------------------------------------------
# 3. curl
# ------------------------------------------------------------------------------
CURL_BUILD="${WORK_DIR}/deps/curl-build"
if [ ! -x "${DEPS_PREFIX}/bin/curl" ]; then
    log_info "Building curl for ${TARGET} (API ${API_LEVEL})..."
    rm -rf "${CURL_BUILD}" && mkdir -p "${CURL_BUILD}"
    cmake -S "${CURL_SRC}" -B "${CURL_BUILD}" -G Ninja \
        -DCMAKE_TOOLCHAIN_FILE="${NDK_CMAKE_TOOLCHAIN}" \
        -DANDROID_ABI="${ANDROID_ABI}" \
        -DANDROID_PLATFORM="android-${API_LEVEL}" \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_INSTALL_PREFIX="${DEPS_PREFIX}" \
        -DCMAKE_PREFIX_PATH="${DEPS_PREFIX}" \
        -DBUILD_SHARED_LIBS=ON \
        -DBUILD_CURL_EXE=ON \
        -DBUILD_TESTING=OFF \
        -DCURL_USE_OPENSSL=ON \
        -DCURL_ZLIB=ON \
        -DCURL_USE_LIBPSL=OFF \
        -DCURL_CA_BUNDLE="/system/etc/security/cacerts" \
        -DCURL_CA_PATH="/etc/tls/cert.pem" \
        -DZLIB_INCLUDE_DIR="${DEPS_PREFIX}/include" \
        -DZLIB_LIBRARY="${DEPS_PREFIX}/lib/libz.so" \
        -DOPENSSL_INCLUDE_DIR="${DEPS_PREFIX}/include" \
        -DOPENSSL_SSL_LIBRARY="${DEPS_PREFIX}/lib/libssl.so" \
        -DOPENSSL_CRYPTO_LIBRARY="${DEPS_PREFIX}/lib/libcrypto.so" \
        -DCMAKE_INSTALL_RPATH='$ORIGIN/../lib' \
        -DCMAKE_BUILD_WITH_INSTALL_RPATH=ON
    cmake --build "${CURL_BUILD}" -j "${JOBS}"
    cmake --install "${CURL_BUILD}"
    log_ok "curl installed into ${DEPS_PREFIX}"
else
    log_info "curl already built in ${DEPS_PREFIX}"
fi

install_cacert "${DEPS_PREFIX}"
log_ok "TLS dependencies ready in ${DEPS_PREFIX}"
