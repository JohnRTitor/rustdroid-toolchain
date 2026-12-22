#!/usr/bin/env bash
# Cross-compile minimal GPLv2 BusyBox from upstream/busybox for
# aarch64-linux-android (API 24+) using configs/busybox-android-aarch64.config.
#
# Produces shell_utils_aarch64.tar.xz containing:
#   - bin/busybox                 (multi-call binary, PIE, Bionic-linked)
#   - bin/<applet> -> busybox     (relative symlinks for every enabled applet)
#   - share/shell_utils/applets.txt  (symlink manifest)
#   - bin/rustdroid-sh-env        (wrapper exporting PATH + optional aliases)
#
# Usage:
#   ./scripts/build_shell_utils.sh [--target TRIPLE] [--api-level N] [--work-dir DIR] [--output-dir DIR]

set -euo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh
source "${SCRIPT_DIR}/common.sh"

usage() {
    cat <<'EOF'
Usage: build_shell_utils.sh [--target TRIPLE] [--api-level N] [--work-dir DIR] [--output-dir DIR] [--formats LIST] [--no-strip] [--jobs N]
EOF
}

sanitize_cross_env
parse_common_args "$@"
setup_ndk

BUSYBOX_SRC="$(require_submodule busybox)"
CONFIG_FRAGMENT="${REPO_ROOT}/configs/busybox-android-aarch64.config"
BB_BUILD="${WORK_DIR}/busybox/build"
STAGE="${WORK_DIR}/stage/shell_utils"

rm -rf "${BB_BUILD}" "${STAGE}"
mkdir -p "${BB_BUILD}" "${STAGE}/bin" "${STAGE}/share/shell_utils"

# Apply minimal config fragment on top of allnoconfig (strict allowlist!)
log_info "Configuring minimal BusyBox from ${CONFIG_FRAGMENT} ..."
make -C "${BUSYBOX_SRC}" O="${BB_BUILD}" allnoconfig \
    KCONFIG_ALLCONFIG="${CONFIG_FRAGMENT}"

# Ensure every explicit setting in fragment is applied verbatim and resolve deps
python3 - "${CONFIG_FRAGMENT}" "${BB_BUILD}/.config" <<'PY'
import re, sys

frag_path, cfg_path = sys.argv[1], sys.argv[2]
overrides = {}
with open(frag_path, "r", encoding="utf-8") as f:
    for raw in f:
        line = raw.strip()
        if not line:
            continue
        m = re.fullmatch(r"(CONFIG_[A-Za-z0-9_]+)=(.*)", line)
        if m:
            overrides[m.group(1)] = f"{m.group(1)}={m.group(2)}"
            continue
        m = re.fullmatch(r"# (CONFIG_[A-Za-z0-9_]+) is not set", line)
        if m:
            overrides[m.group(1)] = f"# {m.group(1)} is not set"

lines = []
seen = set()
with open(cfg_path, "r", encoding="utf-8") as f:
    for raw in f:
        line = raw.rstrip("\n")
        key = None
        m = re.match(r"^(CONFIG_[A-Za-z0-9_]+)=", line)
        if m:
            key = m.group(1)
        else:
            m = re.match(r"^# (CONFIG_[A-Za-z0-9_]+) is not set$", line)
            if m:
                key = m.group(1)
        if key and key in overrides:
            lines.append(overrides[key])
            seen.add(key)
        else:
            lines.append(line)

for key, val in overrides.items():
    if key not in seen:
        lines.append(val)

with open(cfg_path, "w", encoding="utf-8") as f:
    f.write("\n".join(lines) + "\n")
PY

# Feed EOF (< /dev/null) instead of `yes ""` so kconfig uses defaults without
# triggering SIGPIPE (exit 141) under `set -o pipefail`.
make -C "${BUSYBOX_SRC}" O="${BB_BUILD}" oldconfig </dev/null >/dev/null

# Stage NDK cross-compiler wrapper symlinks inside WORK_DIR (never inside NDK)
CROSS_WRAP="${WORK_DIR}/busybox/cross-bin"
rm -rf "${CROSS_WRAP}" && mkdir -p "${CROSS_WRAP}"
ln -sf "${NDK_CC}" "${CROSS_WRAP}/android-gcc"
ln -sf "${NDK_AR}" "${CROSS_WRAP}/android-ar"
ln -sf "${NDK_RANLIB}" "${CROSS_WRAP}/android-ranlib"
ln -sf "${NDK_STRIP}" "${CROSS_WRAP}/android-strip"
ln -sf "${NDK_OBJCOPY}" "${CROSS_WRAP}/android-objcopy"
ln -sf "${NDK_NM}" "${CROSS_WRAP}/android-nm"

log_info "Cross-compiling BusyBox for ${TARGET} (API ${API_LEVEL}) ..."
make -C "${BUSYBOX_SRC}" O="${BB_BUILD}" -j "${JOBS}" \
    CONFIG_SHELL="$(command -v bash)" \
    CROSS_COMPILE="${CROSS_WRAP}/android-" \
    CC="${NDK_CC}" \
    LD="${NDK_CC}" \
    AR="${NDK_AR}" \
    STRIP="${NDK_STRIP}" \
    EXTRA_CFLAGS="-O2 -fPIE -D__ANDROID_API__=${API_LEVEL}" \
    EXTRA_LDFLAGS="-pie" \
    busybox

cp -f "${BB_BUILD}/busybox" "${STAGE}/bin/busybox"
chmod 0755 "${STAGE}/bin/busybox"

# Generate symlink manifest from busybox.links (created during build)
LINKS_FILE="${BB_BUILD}/busybox.links"
if [ ! -f "${LINKS_FILE}" ]; then
    make -C "${BUSYBOX_SRC}" O="${BB_BUILD}" busybox.links
fi

MANIFEST="${STAGE}/share/shell_utils/applets.txt"
: > "${MANIFEST}"
while IFS= read -r entry; do
    [ -n "${entry}" ] || continue
    applet="$(basename "${entry}")"
    [ "${applet}" = "busybox" ] && continue
    echo "${applet}" >> "${MANIFEST}"
    ln -sf "busybox" "${STAGE}/bin/${applet}"
done < "${LINKS_FILE}"
sort -u -o "${MANIFEST}" "${MANIFEST}"

# Also ensure `sh` symlink exists (ash)
if ! [ -e "${STAGE}/bin/sh" ]; then
    ln -sf "busybox" "${STAGE}/bin/sh"
    echo "sh" >> "${MANIFEST}"
    sort -u -o "${MANIFEST}" "${MANIFEST}"
fi

# Wrapper script to materialize or verify symlinks and expose PATH
cat > "${STAGE}/bin/rustdroid-sh-env" <<'EOF'
#!/system/bin/sh
# Relocatable environment helper for RustDroid BusyBox shell utilities.
# Source or exec with a command: rustdroid-sh-env <cmd> [args...]
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
TOOLCHAIN_ROOT="$(CDPATH= cd -- "${SCRIPT_DIR}/.." && pwd)"
export PATH="${TOOLCHAIN_ROOT}/bin:${PATH}"
export GIT_EXEC_PATH="${GIT_EXEC_PATH:-${TOOLCHAIN_ROOT}/libexec/git-core}"
export GIT_TEMPLATE_DIR="${GIT_TEMPLATE_DIR:-${TOOLCHAIN_ROOT}/share/git-core/templates}"
export GIT_SSL_CAINFO="${GIT_SSL_CAINFO:-${TOOLCHAIN_ROOT}/etc/tls/cert.pem}"
export SSL_CERT_FILE="${SSL_CERT_FILE:-${TOOLCHAIN_ROOT}/etc/tls/cert.pem}"
if [ "$#" -gt 0 ]; then
    exec "$@"
fi
exec "${SCRIPT_DIR}/sh"
EOF
chmod 0755 "${STAGE}/bin/rustdroid-sh-env"

# Ship GPLv2 license notice alongside BusyBox binary
cp -f "${BUSYBOX_SRC}/LICENSE" "${STAGE}/share/shell_utils/LICENSE-BusyBox-GPLv2" 2>/dev/null || true

run_normalize_elf "${STAGE}"
package_stage "${STAGE}" "shell_utils_aarch64"
