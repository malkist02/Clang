#!/usr/bin/env bash
# shellcheck shell=bash disable=SC2034
set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
: "${WORK:=$ROOT/work}"
: "${SRC:=$WORK/llvm-project}"
: "${BUILD:=$WORK/build}"
: "${STAGE1_PREFIX:=$WORK/stage1}"
: "${INSTALL_PREFIX:=$WORK/install}"
: "${PROFDATA:=$WORK/clang.profdata}"
: "${LINUX_SRC:=$WORK/linux}"
: "${TARGETS:=AArch64;ARM;X86}"
: "${JOBS:=$(nproc)}"
: "${VENDOR:=malkist}"
: "${PGO:=1}"
: "${LTO:=thin}"
: "${MLGO:=1}"
: "${BOLT:=1}"
: "${HOST_CC:=clang}"
: "${HOST_CXX:=clang++}"

export CCACHE_DIR="${CCACHE_DIR:-$WORK/ccache}"
export CCACHE_BASEDIR="$WORK"
export CCACHE_COMPILERCHECK=content
export CCACHE_NOHASHDIR=1
export CCACHE_MAXSIZE="${CCACHE_MAXSIZE:-3G}"

log() { printf '\n\033[1;32m==> %s\033[0m\n' "$*"; }
warn() { printf '::warning::%s\n' "$*"; }
die() { printf '::error::%s\n' "$*"; exit 1; }
on() { [[ "${1,,}" =~ ^(1|y|yes|true|on)$ ]]; }

llvm_major() { sed -n 's/^ *set(LLVM_VERSION_MAJOR \([0-9]*\))/\1/p' "$SRC/cmake/Modules/LLVMVersion.cmake" 2>/dev/null || sed -n 's/^ *set(LLVM_VERSION_MAJOR \([0-9]*\))/\1/p' "$SRC/llvm/CMakeLists.txt"; }

fetch_llvm() {
    local sha="${1:?LLVM commit required}"
    if [[ -d "$SRC/.git" ]] && [[ "$(git -C "$SRC" rev-parse HEAD 2>/dev/null)" == "$sha" ]]; then
        return 0
    fi
    log "Fetching llvm-project $sha"
    rm -rf "$SRC"
    mkdir -p "$SRC"
    git -C "$SRC" init -q
    git -C "$SRC" remote add origin https://github.com/llvm/llvm-project.git
    local i
    for i in 1 2 3; do
        git -C "$SRC" fetch -q --depth 1 origin "$sha" && break
        [[ $i == 3 ]] && die "git fetch of $sha failed"
        sleep 20
    done
    git -C "$SRC" -c advice.detachedHead=false checkout -q FETCH_HEAD
}

ccache_args() {
    if command -v ccache >/dev/null; then
        echo "-DLLVM_CCACHE_BUILD=ON"
    fi
}

# Defines shared by every stage. Mirrors tc-build's kernel-oriented slim profile.
common_cmake_args() {
    local a=(
        -G Ninja -Wno-dev
        -DCMAKE_BUILD_TYPE=Release
        -DCMAKE_POLICY_VERSION_MINIMUM=3.5
        -DLLVM_ENABLE_ASSERTIONS=OFF
        -DLLVM_ENABLE_WARNINGS=OFF
        -DLLVM_INCLUDE_TESTS=OFF
        -DLLVM_INCLUDE_EXAMPLES=OFF
        -DLLVM_INCLUDE_BENCHMARKS=OFF
        -DLLVM_INCLUDE_DOCS=OFF
        -DLLVM_ENABLE_BINDINGS=OFF
        -DLLVM_ENABLE_OCAMLDOC=OFF
        -DLLVM_EXTERNAL_CLANG_TOOLS_EXTRA_SOURCE_DIR=
        -DCLANG_ENABLE_STATIC_ANALYZER=OFF
        -DCLANG_ENABLE_ARCMT=OFF
        -DCLANG_PLUGIN_SUPPORT=OFF
        -DLLVM_ENABLE_LIBXML2=OFF
        -DLLVM_ENABLE_LIBEDIT=OFF
        -DLLVM_ENABLE_LIBPFM=OFF
        -DLLVM_ENABLE_Z3_SOLVER=OFF
        -DLLVM_ENABLE_CURL=OFF
        -DLLVM_ENABLE_HTTPLIB=OFF
        -DLLVM_ENABLE_TERMINFO=OFF
        -DLLVM_ENABLE_ZLIB=FORCE_ON
        -DLLVM_ENABLE_ZSTD=FORCE_ON
        -DLLVM_USE_STATIC_ZSTD=ON
        -DCOMPILER_RT_BUILD_LIBFUZZER=OFF
        -DCOMPILER_RT_BUILD_XRAY=OFF
        -DCOMPILER_RT_BUILD_MEMPROF=OFF
        -DCOMPILER_RT_BUILD_ORC=OFF
        -DCOMPILER_RT_BUILD_GWP_ASAN=OFF
        -DCOMPILER_RT_BUILD_CTX_PROFILE=OFF
        -DCOMPILER_RT_DEFAULT_TARGET_ONLY=ON
    )
    printf '%s\n' "${a[@]}"
}

# Compilers for stages built by the stage 1 toolchain.
stage1_compiler_args() {
    [[ -x "$STAGE1_PREFIX/bin/clang" ]] || die "stage 1 toolchain missing at $STAGE1_PREFIX"
    printf '%s\n' \
        "-DCMAKE_C_COMPILER=$STAGE1_PREFIX/bin/clang" \
        "-DCMAKE_CXX_COMPILER=$STAGE1_PREFIX/bin/clang++" \
        "-DCMAKE_AR=$STAGE1_PREFIX/bin/llvm-ar" \
        "-DCMAKE_RANLIB=$STAGE1_PREFIX/bin/llvm-ranlib" \
        "-DCMAKE_NM=$STAGE1_PREFIX/bin/llvm-nm" \
        "-DLLVM_USE_LINKER=lld"
}

kernel_arch_jobs() {
    # arch:config:target[:extra-config]
    printf '%s\n' \
        "arm64:defconfig:vmlinux" \
        "arm64:defconfig:vmlinux:LTO_CLANG_THIN" \
        "arm:multi_v7_defconfig:vmlinux" \
        "x86_64:defconfig:vmlinux"
}

fetch_linux() {
    [[ -f "$LINUX_SRC/Makefile" ]] && return 0
    local ver="${LINUX_VERSION:-}"
    if [[ -z "$ver" ]]; then
        ver="$(curl -fsSL --retry 3 https://www.kernel.org/releases.json | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["latest_stable"]["version"])' || true)"
        [[ -n "$ver" ]] || ver=7.3.6
    fi
    local major="${ver%%.*}"
    local tarball="linux-$ver.tar.xz"
    local base="https://cdn.kernel.org/pub/linux/kernel/v$major.x"
    mkdir -p "$WORK/dl"
    log "Fetching Linux $ver"
    if [[ ! -f "$WORK/dl/$tarball" ]]; then
        curl -fsSL --retry 3 -o "$WORK/dl/$tarball.tmp" "$base/$tarball"
        mv "$WORK/dl/$tarball.tmp" "$WORK/dl/$tarball"
    fi
    local want
    want="$(curl -fsSL --retry 3 "$base/sha256sums.asc" | awk -v f="$tarball" '$2 == f {print $1}')"
    [[ -n "$want" ]] || die "no checksum for $tarball"
    echo "$want  $WORK/dl/$tarball" | sha256sum -c --quiet - || die "checksum mismatch for $tarball"
    rm -rf "$LINUX_SRC"
    mkdir -p "$LINUX_SRC"
    tar -xf "$WORK/dl/$tarball" -C "$LINUX_SRC" --strip-components=1
    echo "$ver" >"$WORK/linux-version.txt"
}
