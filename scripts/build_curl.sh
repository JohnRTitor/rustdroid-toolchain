#!/usr/bin/env bash
# Package standalone curl_aarch64.{zip,tar.zst} built from upstream/curl,
# upstream/openssl, and upstream/zlib by scripts/build_tls_deps.sh.
#
# Usage:
#   ./scripts/build_curl.sh [--target TRIPLE] [--api-level N] [--work-dir DIR] [--output-dir DIR]

set -euo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh
source "${SCRIPT_DIR}/common.sh"

usage() {
    cat <<'EOF'
Usage: build_curl.sh [--target TRIPLE] [--api-level N] [--work-dir DIR] [--output-dir DIR] [--formats LIST] [--no-strip] [--jobs N]
EOF
}

sanitize_cross_env
parse_common_args "$@"
setup_ndk

"${SCRIPT_DIR}/build_tls_deps.sh" \
    --target "${TARGET}" --api-level "${API_LEVEL}" \
    --work-dir "${WORK_DIR}" --output-dir "${OUTPUT_DIR}" --jobs "${JOBS}"

DEPS_PREFIX="${WORK_DIR}/deps/prefix"
STAGE="${WORK_DIR}/stage/curl_aarch64"

rm -rf "${STAGE}"
mkdir -p "${STAGE}/bin" "${STAGE}/lib"

cp -a "${DEPS_PREFIX}/bin/curl" "${STAGE}/bin/curl"
for libpat in "libcurl.so*" "libssl.so*" "libcrypto.so*" "libz.so*"; do
    cp -a "${DEPS_PREFIX}/lib/"${libpat} "${STAGE}/lib/" 2>/dev/null || true
done

install_cacert "${STAGE}"
run_normalize_elf "${STAGE}"
package_stage "${STAGE}" "curl_aarch64"
