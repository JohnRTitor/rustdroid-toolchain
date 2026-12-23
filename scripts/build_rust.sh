#!/usr/bin/env bash
# Per-component wrapper to build and package rustc.tar.xz.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec "${SCRIPT_DIR}/build_rust_toolchain.sh" --only rustc "$@"
