#!/usr/bin/env bash
# Cross-compile relocatable Git with HTTPS support from upstream/git against
# zlib, OpenSSL, and curl built by scripts/build_tls_deps.sh.
#
# Runtime relocation env vars required on Android (documented in README.md):
#   GIT_EXEC_PATH=<prefix>/libexec/git-core
#   GIT_TEMPLATE_DIR=<prefix>/share/git-core/templates
#   GIT_SSL_CAINFO=<prefix>/etc/tls/cert.pem
#
# Usage:
#   ./scripts/build_git.sh [--target TRIPLE] [--api-level N] [--work-dir DIR] [--output-dir DIR]

set -euo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh
source "${SCRIPT_DIR}/common.sh"

usage() {
    cat <<'EOF'
Usage: build_git.sh [--target TRIPLE] [--api-level N] [--work-dir DIR] [--output-dir DIR] [--formats LIST] [--no-strip] [--jobs N]
EOF
}

sanitize_cross_env
parse_common_args "$@"
setup_ndk

"${SCRIPT_DIR}/build_tls_deps.sh" \
    --target "${TARGET}" --api-level "${API_LEVEL}" \
    --work-dir "${WORK_DIR}" --output-dir "${OUTPUT_DIR}" --jobs "${JOBS}"

DEPS_PREFIX="${WORK_DIR}/deps/prefix"
GIT_SRC="$(require_submodule git)"
GIT_BUILD="${WORK_DIR}/git/src"
STAGE="${WORK_DIR}/stage/git_aarch64"

# Build inside a copy of upstream/git so the submodule working tree stays clean.
rm -rf "${GIT_BUILD}" "${STAGE}"
mkdir -p "${GIT_BUILD}" "${STAGE}"
cp -a "${GIT_SRC}/." "${GIT_BUILD}/"

# Android-specific patches live in patches/git/ and are applied to the build
# copy, so the pinned submodule working tree stays clean.
for p in "${REPO_ROOT}"/patches/git/*.patch; do
    [ -e "${p}" ] || continue
    log_info "Applying $(basename "${p}") ..."
    patch -p1 -d "${GIT_BUILD}" -i "${p}" || die "Failed to apply $(basename "${p}")"
done

(
    cd "${GIT_BUILD}"
    export CC="${NDK_CC}"
    export AR="${NDK_AR}"
    export RANLIB="${NDK_RANLIB}"
    export STRIP="${NDK_STRIP}"
    export CFLAGS="-O2 -fPIE -I${DEPS_PREFIX}/include"
    export LDFLAGS="-pie -L${DEPS_PREFIX}/lib -Wl,-rpath,\$ORIGIN/../lib"
    export ac_cv_fread_reads_directories=yes
    export ac_cv_snprintf_returns_bogus=no
    export ac_cv_iconv_omits_bom=no
    export CONFIG_SHELL="$(command -v bash)"

    # git's Makefile derives -lcurl from curl-config (searched in PATH only,
    # where the staged Android curl is not). Pass the target curl explicitly
    # so host curl-config can never leak in.
    CURL_CONFIG="${DEPS_PREFIX}/bin/curl-config"
    CURL_LDFLAGS="$("${CURL_CONFIG}" --libs)"

    make configure
    ./configure \
        --host="${TARGET}" \
        --prefix="/usr" \
        --with-openssl="${DEPS_PREFIX}" \
        --with-curl="${DEPS_PREFIX}" \
        --with-zlib="${DEPS_PREFIX}" \
        --without-tcltk \
        --without-python \
        --without-iconv \
        --with-gitconfig="etc/gitconfig" \
        --with-gitattributes="etc/gitattributes"

    make -j "${JOBS}" \
        NO_GETTEXT=YesPlease \
        NO_PERL=YesPlease \
        NO_PYTHON=YesPlease \
        NO_TCLTK=YesPlease \
        NO_EXPAT=YesPlease \
        NO_ICONV=YesPlease \
        NO_REGEX=NeedsStartEnd \
        NO_SYS_POLL_H=YesPlease \
        RUNTIME_PREFIX=YesPlease \
        HAVE_DEV_TTY=YesPlease \
        NO_RUST=YesPlease \
        SHELL_PATH="/system/bin/sh" \
        SHELL="${CONFIG_SHELL}" \
        CSPRNG_METHOD=urandom \
        CURL_CONFIG="${CURL_CONFIG}" \
        CURL_LDFLAGS="${CURL_LDFLAGS}" \
        CURLDIR="${DEPS_PREFIX}" \
        OPENSSLDIR="${DEPS_PREFIX}" \
        ZLIB_PATH="${DEPS_PREFIX}" \
        install DESTDIR="${WORK_DIR}/git/destdir"
)

# Re-root from destdir/usr into staging prefix
DEST="${WORK_DIR}/git/destdir"
mkdir -p "${STAGE}/bin" "${STAGE}/lib" "${STAGE}/libexec" "${STAGE}/share"
cp -a "${DEST}/usr/bin/." "${STAGE}/bin/"
cp -a "${DEST}/usr/libexec/git-core" "${STAGE}/libexec/"
cp -a "${DEST}/usr/share/git-core" "${STAGE}/share/"

# Bundle runtime shared libraries required by git & git-remote-https
for libpat in "libz.so*" "libssl.so*" "libcrypto.so*" "libcurl.so*"; do
    cp -a "${DEPS_PREFIX}/lib/"${libpat} "${STAGE}/lib/" 2>/dev/null || true
done

install_cacert "${STAGE}"
run_normalize_elf "${STAGE}"
package_stage "${STAGE}" "git_aarch64"
