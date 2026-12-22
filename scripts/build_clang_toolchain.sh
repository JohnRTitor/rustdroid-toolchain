#!/usr/bin/env bash
# Cross-compile LLVM/Clang/LLD from upstream/llvm-project using host cmake +
# ninja and Android NDK, staging and packaging:
#   - clang_toolchain_aarch64.tar.xz
#   - linker_tools.tar.xz
#
# Note: host ninja is used purely as a build tool; Ninja is NOT packaged for
# Android.
#
# Usage:
#   ./scripts/build_clang_toolchain.sh [--target TRIPLE] [--api-level N] [--work-dir DIR] [--output-dir DIR] [--only clang_toolchain|linker_tools|both]

set -euo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh
source "${SCRIPT_DIR}/common.sh"

ONLY="both"

usage() {
    cat <<'EOF'
Usage: build_clang_toolchain.sh [OPTIONS]

Options:
  --target TRIPLE        Target triple (default: aarch64-linux-android)
  --api-level N          Android API level (default: 24)
  --work-dir DIR         Working/staging directory
  --output-dir DIR       Output directory for packaged archives
  --formats LIST         Comma-separated formats (default: tar.xz)
  --only WHAT            clang_toolchain, linker_tools, or both (default: both)
  --no-strip             Skip llvm-strip during ELF normalization
  --jobs N               Parallel build jobs
EOF
}

sanitize_cross_env
parse_common_args "$@"
for ((i=0; i<${#EXTRA_ARGS[@]}; i++)); do
    case "${EXTRA_ARGS[$i]}" in
        --only) i=$((i+1)); ONLY="${EXTRA_ARGS[$i]:-both}" ;;
        *) die "Unknown argument: ${EXTRA_ARGS[$i]}" ;;
    esac
done

setup_ndk

LLVM_SRC="$(require_submodule llvm-project)"
HOST_TBLGEN_DIR="${WORK_DIR}/llvm/host-tblgen"
CROSS_BUILD_DIR="${WORK_DIR}/llvm/cross-build"
LLVM_PREFIX="${WORK_DIR}/llvm/prefix"
CLANG_STAGE="${WORK_DIR}/stage/clang_toolchain"
LINKER_STAGE="${WORK_DIR}/stage/linker_tools"

# Ensure zlib is available for compressed debug sections / bitcode
"${SCRIPT_DIR}/build_tls_deps.sh" \
    --target "${TARGET}" --api-level "${API_LEVEL}" \
    --work-dir "${WORK_DIR}" --output-dir "${OUTPUT_DIR}" --jobs "${JOBS}"
DEPS_PREFIX="${WORK_DIR}/deps/prefix"

# 1. Build host llvm-tblgen / clang-tblgen (needed for cross-compiling LLVM)
if [ ! -x "${HOST_TBLGEN_DIR}/bin/llvm-tblgen" ] || [ ! -x "${HOST_TBLGEN_DIR}/bin/clang-tblgen" ]; then
    log_info "Building host llvm-tblgen & clang-tblgen ..."
    mkdir -p "${HOST_TBLGEN_DIR}"
    cmake -S "${LLVM_SRC}/llvm" -B "${HOST_TBLGEN_DIR}" -G Ninja \
        -DCMAKE_BUILD_TYPE=Release \
        -DLLVM_ENABLE_PROJECTS="clang;lld" \
        -DLLVM_TARGETS_TO_BUILD="AArch64" \
        -DLLVM_INCLUDE_TESTS=OFF \
        -DLLVM_INCLUDE_EXAMPLES=OFF \
        -DLLVM_INCLUDE_BENCHMARKS=OFF \
        -DLLVM_INCLUDE_DOCS=OFF \
        -DCLANG_INCLUDE_TESTS=OFF
    cmake --build "${HOST_TBLGEN_DIR}" --target llvm-tblgen clang-tblgen llvm-config -j "${JOBS}"
    log_ok "Host tablegen tools ready."
fi

# 2. Cross-compile LLVM, Clang, LLD, and libc++ for aarch64-linux-android
if [ ! -x "${LLVM_PREFIX}/bin/clang" ] || [ ! -x "${LLVM_PREFIX}/bin/lld" ]; then
    log_info "Cross-compiling LLVM/Clang/LLD for ${TARGET} (API ${API_LEVEL}) ..."
    mkdir -p "${CROSS_BUILD_DIR}" "${LLVM_PREFIX}"
    cmake -S "${LLVM_SRC}/llvm" -B "${CROSS_BUILD_DIR}" -G Ninja \
        -DCMAKE_TOOLCHAIN_FILE="${NDK_CMAKE_TOOLCHAIN}" \
        -DANDROID_ABI="${ANDROID_ABI}" \
        -DANDROID_PLATFORM="android-${API_LEVEL}" \
        -DANDROID_STL=c++_shared \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_INSTALL_PREFIX="${LLVM_PREFIX}" \
        -DCMAKE_INSTALL_RPATH='$ORIGIN/../lib' \
        -DCMAKE_BUILD_WITH_INSTALL_RPATH=ON \
        -DLLVM_HOST_TRIPLE="${TARGET}" \
        -DLLVM_DEFAULT_TARGET_TRIPLE="${TARGET}" \
        -DLLVM_TARGETS_TO_BUILD="AArch64;X86;WebAssembly" \
        -DLLVM_ENABLE_PROJECTS="clang;lld" \
        -DLLVM_BUILD_LLVM_DYLIB=ON \
        -DLLVM_LINK_LLVM_DYLIB=ON \
        -DLLVM_ENABLE_ZLIB=ON \
        -DZLIB_ROOT="${DEPS_PREFIX}" \
        -DLLVM_ENABLE_TERMINFO=OFF \
        -DLLVM_ENABLE_LIBEDIT=OFF \
        -DLLVM_ENABLE_Z3_SOLVER=OFF \
        -DLLVM_ENABLE_BINDINGS=OFF \
        -DLLVM_INCLUDE_TESTS=OFF \
        -DLLVM_INCLUDE_EXAMPLES=OFF \
        -DLLVM_INCLUDE_BENCHMARKS=OFF \
        -DLLVM_INCLUDE_DOCS=OFF \
        -DLLVM_INCLUDE_UTILS=OFF \
        -DCLANG_INCLUDE_TESTS=OFF \
        -DCLANG_INCLUDE_DOCS=OFF \
        -DCLANG_ENABLE_ARCMT=OFF \
        -DCLANG_ENABLE_STATIC_ANALYZER=OFF \
        -DCLANG_PLUGIN_SUPPORT=OFF \
        -DLLVM_TABLEGEN="${HOST_TBLGEN_DIR}/bin/llvm-tblgen" \
        -DCLANG_TABLEGEN="${HOST_TBLGEN_DIR}/bin/clang-tblgen" \
        -DLLVM_CONFIG_PATH="${HOST_TBLGEN_DIR}/bin/llvm-config" \
        -DLLVM_NATIVE_TOOL_DIR="${HOST_TBLGEN_DIR}/bin"
    cmake --build "${CROSS_BUILD_DIR}" -j "${JOBS}"
    cmake --install "${CROSS_BUILD_DIR}"
    # Copy NDK libc++_shared.so into staging prefix (never mutate NDK itself)
    cp -f "${NDK_SYSROOT}/usr/lib/${TARGET}/libc++_shared.so" "${LLVM_PREFIX}/lib/libc++_shared.so"
    cp -f "${DEPS_PREFIX}/lib/libz.so"* "${LLVM_PREFIX}/lib/" 2>/dev/null || true
    log_ok "LLVM/Clang/LLD installed into ${LLVM_PREFIX}"
fi

# 3. Stage clang_toolchain
if [ "${ONLY}" = "both" ] || [ "${ONLY}" = "clang_toolchain" ]; then
    rm -rf "${CLANG_STAGE}"
    mkdir -p "${CLANG_STAGE}/bin" "${CLANG_STAGE}/lib"

    for bin in clang clang++ cc c++ llvm-config llvm-symbolizer llvm-profdata llvm-cov; do
        if [ -e "${LLVM_PREFIX}/bin/${bin}" ] || [ -L "${LLVM_PREFIX}/bin/${bin}" ]; then
            cp -a "${LLVM_PREFIX}/bin/${bin}" "${CLANG_STAGE}/bin/"
        fi
    done
    # Copy versioned clang binary if symlinked (e.g. clang-23)
    cp -a "${LLVM_PREFIX}/bin/clang-"* "${CLANG_STAGE}/bin/" 2>/dev/null || true
    ln -sf clang "${CLANG_STAGE}/bin/cc"
    ln -sf clang++ "${CLANG_STAGE}/bin/c++"

    # Shared libs & clang resource headers
    cp -a "${LLVM_PREFIX}/lib/libLLVM"*.so* "${CLANG_STAGE}/lib/" 2>/dev/null || true
    cp -a "${LLVM_PREFIX}/lib/libclang"*.so* "${CLANG_STAGE}/lib/" 2>/dev/null || true
    cp -a "${LLVM_PREFIX}/lib/libc++_shared.so" "${CLANG_STAGE}/lib/"
    cp -a "${LLVM_PREFIX}/lib/libz.so"* "${CLANG_STAGE}/lib/" 2>/dev/null || true
    if [ -d "${LLVM_PREFIX}/lib/clang" ]; then
        cp -a "${LLVM_PREFIX}/lib/clang" "${CLANG_STAGE}/lib/"
    fi

    install_cacert "${CLANG_STAGE}"
    run_normalize_elf "${CLANG_STAGE}"
    package_stage "${CLANG_STAGE}" "clang_toolchain_aarch64"
fi

# 4. Stage linker_tools (requires clang_toolchain's libLLVM.so + libc++_shared.so)
if [ "${ONLY}" = "both" ] || [ "${ONLY}" = "linker_tools" ]; then
    rm -rf "${LINKER_STAGE}"
    mkdir -p "${LINKER_STAGE}/bin"

    for bin in lld ld.lld ld64.lld lld-link wasm-ld \
               llvm-ar llvm-ranlib llvm-nm llvm-objcopy llvm-objdump \
               llvm-readelf llvm-readobj llvm-strip llvm-size llvm-strings; do
        if [ -e "${LLVM_PREFIX}/bin/${bin}" ] || [ -L "${LLVM_PREFIX}/bin/${bin}" ]; then
            cp -a "${LLVM_PREFIX}/bin/${bin}" "${LINKER_STAGE}/bin/"
        fi
    done
    run_normalize_elf "${LINKER_STAGE}"
    package_stage "${LINKER_STAGE}" "linker_tools"
fi
