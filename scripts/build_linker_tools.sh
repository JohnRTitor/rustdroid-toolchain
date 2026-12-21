#!/usr/bin/env bash
# Per-component wrapper to build and package linker_tools.{zip,tar.zst}.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec "${SCRIPT_DIR}/build_clang_toolchain.sh" --only linker_tools "$@"
