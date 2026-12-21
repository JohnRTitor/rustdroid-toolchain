#!/usr/bin/env bash
# Normalize and audit ELF binaries/libraries in a staging toolchain prefix.
#
# Performs:
#   1. ELF detection (magic bytes + aarch64 check)
#   2. patchelf --set-rpath '$ORIGIN/../lib' (or '$ORIGIN' for lib/*.so)
#   3. Optional stripping via llvm-strip / strip
#   4. Dynamic loader check (PT_INTERP must be /system/bin/linker64)
#   5. Absolute symlink & hardcoded prefix audit (forbids Termux & /nix/store)
#
# Usage:
#   ./scripts/normalize_elf.sh [--strip] [--rpath VALUE] [--allow-missing-interp] <stage_dir>

set -euo pipefail
IFS=$'\n\t'

DO_STRIP=0
CUSTOM_RPATH=""
ALLOW_MISSING_INTERP=0
STAGE_DIR=""

usage() {
    cat <<'EOF'
Usage: normalize_elf.sh [OPTIONS] <stage_dir>

Options:
  --strip                  Strip debug symbols from ELF binaries and shared objects
  --rpath VALUE            Override RUNPATH (default: '$ORIGIN/../lib' for bin/libexec, '$ORIGIN' for lib)
  --allow-missing-interp   Skip PT_INTERP check for static/shared-only trees
  -h, --help               Show this help text
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --strip) DO_STRIP=1; shift ;;
        --rpath) CUSTOM_RPATH="$2"; shift 2 ;;
        --allow-missing-interp) ALLOW_MISSING_INTERP=1; shift ;;
        -h|--help) usage; exit 0 ;;
        -*) echo "[ERROR] Unknown option: $1" >&2; usage; exit 1 ;;
        *) STAGE_DIR="$1"; shift ;;
    esac
done

[ -n "${STAGE_DIR}" ] && [ -d "${STAGE_DIR}" ] || { echo "[ERROR] Valid <stage_dir> required" >&2; exit 1; }

command -v patchelf >/dev/null 2>&1 || { echo "[ERROR] patchelf not found" >&2; exit 1; }
READELF="${NDK_READELF:-$(command -v llvm-readelf || command -v readelf || true)}"
STRIP_TOOL="${NDK_STRIP:-$(command -v llvm-strip || command -v strip || true)}"
[ -n "${READELF}" ] || { echo "[ERROR] readelf/llvm-readelf not found" >&2; exit 1; }

is_elf() {
    local f="$1"
    local magic
    magic="$(od -An -tx1 -N4 "${f}" 2>/dev/null | tr -d ' \n' || true)"
    [ "${magic}" = "7f454c46" ]
}

expected_rpath_for() {
    local rel="$1"
    if [ -n "${CUSTOM_RPATH}" ]; then
        echo "${CUSTOM_RPATH}"
        return
    fi
    case "${rel}" in
        lib/*)              echo '$ORIGIN' ;;
        libexec/*/*)        echo '$ORIGIN/../../lib' ;;
        libexec/*)          echo '$ORIGIN/../lib' ;;
        *)                  echo '$ORIGIN/../lib' ;;
    esac
}

elf_count=0
errors=0
FORBIDDEN_REGEX='/data/data/com\.termux|/nix/store/'

# 1. Symlink audit (no absolute symlinks escaping the prefix)
while IFS= read -r -d '' link; do
    target="$(readlink "${link}")"
    rel="${link#${STAGE_DIR}/}"
    if [[ "${target}" = /* ]]; then
        echo "[ERROR] Absolute symlink found: ${rel} -> ${target}" >&2
        errors=$((errors + 1))
    fi
done < <(find "${STAGE_DIR}" -type l -print0)

# 2. ELF processing & audit
while IFS= read -r -d '' file; do
    is_elf "${file}" || continue
    rel="${file#${STAGE_DIR}/}"
    elf_count=$((elf_count + 1))

    # Ensure writable during patching
    orig_mode="$(stat -c '%a' "${file}")"
    chmod u+w "${file}"

    # Verify architecture is AArch64
    header="$("${READELF}" -h "${file}" 2>/dev/null || true)"
    if ! echo "${header}" | grep -q "AArch64"; then
        echo "[ERROR] Non-AArch64 ELF: ${rel}" >&2
        errors=$((errors + 1))
        chmod "${orig_mode}" "${file}" || true
        continue
    fi

    # Set RUNPATH (skip if binary is static without PT_DYNAMIC)
    if "${READELF}" -d "${file}" >/dev/null 2>&1; then
        if "${READELF}" -d "${file}" | grep -q "(NEEDED)\|(RUNPATH)\|(RPATH)\|DYNAMIC"; then
            rpath="$(expected_rpath_for "${rel}")"
            patchelf --set-rpath "${rpath}" "${file}" 2>/dev/null || {
                echo "[WARN] patchelf could not set RUNPATH on ${rel}" >&2
            }
        fi
    fi

    # Optional strip
    if [ "${DO_STRIP}" = "1" ] && [ -n "${STRIP_TOOL}" ]; then
        case "${rel}" in
            *.a|*.o|lib/rustlib/*/lib/*.rlib) ;;
            *) "${STRIP_TOOL}" --strip-unneeded "${file}" 2>/dev/null || true ;;
        esac
    fi

    # Verify dynamic loader for ET_EXEC / PIE executables (PT_INTERP)
    interp="$("${READELF}" -l "${file}" 2>/dev/null | sed -n 's/.*\[Requesting program interpreter: \(.*\)\]/\1/p' | head -n1 || true)"
    if [ -n "${interp}" ]; then
        if [ "${interp}" != "/system/bin/linker64" ]; then
            echo "[ERROR] Bad dynamic loader on ${rel}: ${interp} (expected /system/bin/linker64)" >&2
            errors=$((errors + 1))
        fi
    elif [ "${ALLOW_MISSING_INTERP}" = "0" ]; then
        case "${rel}" in
            bin/*)
                # Shared libs don't live in bin/, so warn only if dynamically linked
                if "${READELF}" -d "${file}" 2>/dev/null | grep -q "(NEEDED)"; then
                    echo "[WARN] bin/ ELF without PT_INTERP: ${rel}" >&2
                fi
                ;;
        esac
    fi

    # Audit RUNPATH / NEEDED for forbidden paths
    dyn="$("${READELF}" -d "${file}" 2>/dev/null || true)"
    if echo "${dyn}" | grep -Eq "${FORBIDDEN_REGEX}"; then
        echo "[ERROR] Forbidden hardcoded path in ELF dynamic section (${rel}):" >&2
        echo "${dyn}" | grep -E "${FORBIDDEN_REGEX}" >&2
        errors=$((errors + 1))
    fi

    chmod "${orig_mode}" "${file}" || true
done < <(find "${STAGE_DIR}" -type f -print0)

# 3. Audit shebangs & text scripts for Termux / Nix store paths
while IFS= read -r -d '' file; do
    is_elf "${file}" && continue
    rel="${file#${STAGE_DIR}/}"
    first_line="$(head -n1 "${file}" 2>/dev/null | tr -d '\0' || true)"
    if [[ "${first_line}" =~ ^#! ]]; then
        if echo "${first_line}" | grep -Eq "${FORBIDDEN_REGEX}"; then
            echo "[ERROR] Forbidden shebang in ${rel}: ${first_line}" >&2
            errors=$((errors + 1))
        fi
    fi
done < <(find "${STAGE_DIR}" -type f -size -2M -print0)

if [ "${errors}" -gt 0 ]; then
    echo "[ERROR] ELF normalization/audit failed with ${errors} error(s) across ${elf_count} ELF file(s)." >&2
    exit 1
fi

echo "[OK] Normalized and verified ${elf_count} ELF file(s) in ${STAGE_DIR}."
