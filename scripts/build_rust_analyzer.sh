#!/usr/bin/env bash
# Per-component wrapper to build and package rust_analyzer.{zip,tar.zst} (in-tree from upstream/rust).
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec "${SCRIPT_DIR}/build_rust_toolchain.sh" --only rust_analyzer "$@"
