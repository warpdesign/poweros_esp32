#!/bin/sh
# SPDX-License-Identifier: MPL-2.0
# The C and C++ toolchain for PowerOS on AArch64: a sysroot in
# toolchain/c-poweros that sdk/c/bin/poweros-cc and poweros-c++ compile
# and link against, with Homebrew's clang and lld.
#
#   scripts/build-c-toolchain.sh             all of it
#   scripts/build-c-toolchain.sh musl        only musl
#   scripts/build-c-toolchain.sh headers     only Linux's headers
#   scripts/build-c-toolchain.sh builtins    only compiler-rt's builtins
#   scripts/build-c-toolchain.sh cxx         only libunwind, libc++abi, libc++
#
# What it builds:
#
# 1. musl ($musl_version), the C library, with sdk/c/musl/ laid over its
#    sources: the few files that would talk to a Linux kernel or to
#    TPIDR_EL0 call the PowerOS layer instead (sdk/c/poweros), and
#    sdk/c/musl.patch has names looked up by bsdsocket.library. Its
#    headers and libc.a go into the sysroot.
# 1b. Linux's headers for programs (linux/, asm/, asm-generic/...), as
#    Alpine's linux-headers package has them for AArch64: what a musl
#    system has beside musl's own, and what code written for Linux
#    includes for the calls the layer answers by Linux's numbers
#    (linux/futex.h for libc++'s atomic waits).
# 2. compiler-rt's builtins from LLVM's sources at the clang's own
#    version: what the compiler calls for what the CPU has no instruction
#    for, the 128-bit long double's arithmetic above all.
# 3. libunwind, libc++abi and libc++, for C++: exceptions and the
#    standard library, built static, on musl's headers.
#
# The PowerOS layer itself, libpoweros.a, is the zig build's
# (`./zig build c-sysroot` puts it in the sysroot).
#
# Needs Homebrew's llvm and lld (brew install llvm lld), cmake, ninja and
# git. Downloads go to toolchain/c-src/; run it again after a change to
# sdk/c/musl/.
set -eu

musl_version=1.2.6
musl_sha256=d585fd3b613c66151fc3249e8ed44f77020cb5e6c1e635a616d3f9f82460512a
# Alpine 3.24's package, signed by Alpine; its sum as fetched.
linux_headers=linux-headers-7.0.0-r1
linux_headers_url=https://dl-cdn.alpinelinux.org/alpine/v3.24/main/aarch64/$linux_headers.apk
linux_headers_sha256=d61656e81116040ebac0bc8d9046a3ba97f01a00ee085809103576e8a437468f

root=$(cd "$(dirname "$0")/.." && pwd)
src="$root/toolchain/c-src"
sysroot="$root/toolchain/c-poweros"
build="$root/toolchain/c-build"

find_llvm() {
    for dir in "${POWEROS_LLVM:-}/bin" /opt/homebrew/opt/llvm/bin /usr/local/opt/llvm/bin; do
        if [ -x "$dir/clang" ]; then echo "$dir"; return; fi
    done
    echo "build-c-toolchain: no clang (brew install llvm, or POWEROS_LLVM=<llvm>)" >&2
    exit 1
}
llvm=$(find_llvm)
clang="$llvm/clang"
llvm_version=$("$clang" -dumpversion)
resource=$("$clang" -print-resource-dir)
jobs=$(sysctl -n hw.ncpu 2>/dev/null || nproc)

# The code every part of the sysroot is built as: poweros-cc's flags.
target=aarch64-unknown-none-elf
cflags="--target=$target -mcpu=cortex-a72+nocrypto -mno-outline-atomics"
cflags="$cflags -fno-pic -fno-pie -mcmodel=small -femulated-tls"
cflags="$cflags -fno-omit-frame-pointer -momit-leaf-frame-pointer"
cflags="$cflags -ffunction-sections -fdata-sections -D__poweros__ -D__linux__ -D__linux -D__unix__ -D__unix"

mkdir -p "$src" "$sysroot" "$build"

build_musl() {
    tarball="$src/musl-$musl_version.tar.gz"
    if [ ! -f "$tarball" ]; then
        curl -fL -o "$tarball.part" "https://musl.libc.org/releases/musl-$musl_version.tar.gz"
        mv "$tarball.part" "$tarball"
    fi
    echo "$musl_sha256  $tarball" | shasum -a 256 -c - >/dev/null || {
        echo "build-c-toolchain: $tarball is not the release it should be" >&2
        exit 1
    }
    dir="$build/musl-$musl_version"
    rm -rf "$dir"
    tar -xzf "$tarball" -C "$build"
    cp -R "$root/sdk/c/musl/." "$dir/"
    patch -s -p1 -d "$dir" < "$root/sdk/c/musl.patch"
    (
        cd "$dir"
        CC="$clang" AR="$llvm/llvm-ar" RANLIB="$llvm/llvm-ranlib" \
            CFLAGS="$cflags -O2" LIBCC="" \
            ./configure --target=aarch64 --prefix="$sysroot" \
            --disable-shared --disable-wrapper >/dev/null
        make -j"$jobs" >/dev/null
        rm -rf "$sysroot/include/bits" "$sysroot/include/sys"
        make install >/dev/null
    )
    echo "build-c-toolchain: musl $musl_version in $sysroot"
}

build_headers() {
    apk="$src/$linux_headers.apk"
    if [ ! -f "$apk" ]; then
        curl -fL -o "$apk.part" "$linux_headers_url"
        mv "$apk.part" "$apk"
    fi
    echo "$linux_headers_sha256  $apk" | shasum -a 256 -c - >/dev/null || {
        echo "build-c-toolchain: $apk is not the package it should be" >&2
        exit 1
    }
    dir="$build/$linux_headers"
    rm -rf "$dir"
    mkdir -p "$dir"
    tar -xzf "$apk" -C "$dir" usr/include 2>/dev/null
    # Each of its drawers in place of the one there, musl's own left be.
    for d in "$dir"/usr/include/*/; do
        name=$(basename "$d")
        rm -rf "$sysroot/include/$name"
        cp -R "$d" "$sysroot/include/$name"
    done
    echo "build-c-toolchain: $linux_headers in $sysroot/include"
}

# LLVM's sources at the clang's version, only the runtimes' folders.
# (libc for libc++'s from_chars, which takes LLVM libc's float parser.)
fetch_llvm() {
    llvm_src="$src/llvm-project-$llvm_version"
    if [ ! -d "$llvm_src/.git" ]; then
        rm -rf "$llvm_src"
        git clone -q --depth 1 --branch "llvmorg-$llvm_version" --filter=blob:none --sparse \
            https://github.com/llvm/llvm-project.git "$llvm_src"
    fi
    git -C "$llvm_src" sparse-checkout set cmake compiler-rt libc libcxx libcxxabi libunwind \
        runtimes llvm/cmake llvm/utils/llvm-lit llvm/utils/lit third-party
    # PowerOS where libc++ and libc++abi name Linux for what musl has:
    # the locale calls, __cxa_thread_atexit (sdk/c/llvm/poweros.patch).
    if ! git -C "$llvm_src" apply -R --check "$root/sdk/c/llvm/poweros.patch" 2>/dev/null; then
        git -C "$llvm_src" apply "$root/sdk/c/llvm/poweros.patch"
    fi
}

build_builtins() {
    fetch_llvm
    dir="$build/builtins"
    rm -rf "$dir"
    cmake -G Ninja -S "$llvm_src/compiler-rt" -B "$dir" \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_SYSTEM_NAME=Generic \
        -DCMAKE_C_COMPILER="$clang" -DCMAKE_CXX_COMPILER="$llvm/clang++" \
        -DCMAKE_ASM_COMPILER="$clang" \
        -DCMAKE_AR="$llvm/llvm-ar" -DCMAKE_RANLIB="$llvm/llvm-ranlib" \
        -DCMAKE_NM="$llvm/llvm-nm" \
        -DCMAKE_C_COMPILER_TARGET=$target -DCMAKE_ASM_COMPILER_TARGET=$target \
        -DCMAKE_C_FLAGS="$cflags -nostdinc -isystem $sysroot/include -isystem $resource/include" \
        -DCMAKE_ASM_FLAGS="$cflags" \
        -DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY \
        -DCOMPILER_RT_BAREMETAL_BUILD=ON \
        -DCOMPILER_RT_DEFAULT_TARGET_ONLY=ON \
        -DCOMPILER_RT_BUILD_BUILTINS=ON \
        -DCOMPILER_RT_BUILD_CRT=OFF \
        -DCOMPILER_RT_BUILD_SANITIZERS=OFF -DCOMPILER_RT_BUILD_XRAY=OFF \
        -DCOMPILER_RT_BUILD_LIBFUZZER=OFF -DCOMPILER_RT_BUILD_PROFILE=OFF \
        -DCOMPILER_RT_BUILD_MEMPROF=OFF -DCOMPILER_RT_BUILD_ORC=OFF \
        -DCOMPILER_RT_BUILD_CTX_PROFILE=OFF -DCOMPILER_RT_BUILD_GWP_ASAN=OFF \
        -DCOMPILER_RT_EXCLUDE_ATOMIC_BUILTIN=OFF \
        -DLLVM_CMAKE_DIR="$llvm_src/llvm/cmake/modules" >/dev/null
    ninja -C "$dir" builtins >/dev/null
    mkdir -p "$sysroot/lib"
    cp "$(find "$dir" -name 'libclang_rt.builtins*.a' | head -1)" "$sysroot/lib/libclang_rt.builtins.a"
    # Pointer authentication's emulation, C++ built for the host: there is
    # no pointer authentication here, and lld would warn of the member.
    "$llvm/llvm-ar" d "$sysroot/lib/libclang_rt.builtins.a" emupac.cpp.obj 2>/dev/null || true
    echo "build-c-toolchain: compiler-rt $llvm_version builtins in $sysroot/lib"
}

# libunwind, libc++abi and libc++, in one build of LLVM's runtimes:
# static, on musl's headers, with pthreads (musl's, on the layer's
# threads). libunwind finds the unwind tables by the symbols
# program_c.ld sets (_LIBUNWIND_IS_BAREMETAL): a program has no program
# headers to walk at run time. The time zone database is not built - it
# would read /usr/share/zoneinfo. UNIX, which CMake's Generic system is
# not, is what has libc++abi build __cxa_thread_atexit - its own, as
# musl has no __cxa_thread_atexit_impl (CMake's checks link nothing, and
# would find one).
build_cxx() {
    fetch_llvm
    dir="$build/cxx"
    rm -rf "$dir"
    # _GNU_SOURCE, as clang has it for C++ on Linux: libc++ and libc++abi
    # take POSIX's and musl's extensions from the C headers.
    cxxflags="$cflags -D_GNU_SOURCE -nostdinc -isystem $sysroot/include -isystem $resource/include"
    cmake -G Ninja -S "$llvm_src/runtimes" -B "$dir" \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_SYSTEM_NAME=Generic \
        -DCMAKE_INSTALL_PREFIX="$sysroot" \
        -DCMAKE_C_COMPILER="$clang" -DCMAKE_CXX_COMPILER="$llvm/clang++" \
        -DCMAKE_ASM_COMPILER="$clang" \
        -DCMAKE_AR="$llvm/llvm-ar" -DCMAKE_RANLIB="$llvm/llvm-ranlib" \
        -DCMAKE_NM="$llvm/llvm-nm" \
        -DCMAKE_C_COMPILER_TARGET=$target -DCMAKE_CXX_COMPILER_TARGET=$target \
        -DCMAKE_ASM_COMPILER_TARGET=$target \
        -DCMAKE_C_FLAGS="$cxxflags" -DCMAKE_CXX_FLAGS="$cxxflags" -DCMAKE_ASM_FLAGS="$cflags" \
        -DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY \
        -DUNIX=ON \
        -DLLVM_ENABLE_RUNTIMES="libunwind;libcxxabi;libcxx" \
        -DLLVM_ENABLE_PER_TARGET_RUNTIME_DIR=OFF \
        -DLLVM_INCLUDE_TESTS=OFF -DLLVM_INCLUDE_DOCS=OFF \
        -DLIBUNWIND_ENABLE_SHARED=OFF -DLIBUNWIND_ENABLE_STATIC=ON \
        -DLIBUNWIND_IS_BAREMETAL=ON -DLIBUNWIND_ENABLE_THREADS=ON \
        -DLIBUNWIND_USE_COMPILER_RT=ON -DLIBUNWIND_INCLUDE_TESTS=OFF \
        -DLIBCXXABI_ENABLE_SHARED=OFF -DLIBCXXABI_ENABLE_STATIC=ON \
        -DLIBCXXABI_USE_LLVM_UNWINDER=ON -DLIBCXXABI_ENABLE_STATIC_UNWINDER=ON \
        -DLIBCXXABI_ENABLE_THREADS=ON -DLIBCXXABI_HAS_PTHREAD_API=ON \
        -DLIBCXXABI_USE_COMPILER_RT=ON -DLIBCXXABI_INCLUDE_TESTS=OFF \
        -DLIBCXXABI_HAS_CXA_THREAD_ATEXIT_IMPL=OFF \
        -DLIBCXX_ENABLE_SHARED=OFF -DLIBCXX_ENABLE_STATIC=ON \
        -DLIBCXX_CXX_ABI=libcxxabi -DLIBCXX_ENABLE_STATIC_ABI_LIBRARY=OFF \
        -DLIBCXX_HAS_MUSL_LIBC=ON -DLIBCXX_HAS_PTHREAD_API=ON \
        -DLIBCXX_ENABLE_THREADS=ON -DLIBCXX_ENABLE_MONOTONIC_CLOCK=ON \
        -DLIBCXX_ENABLE_FILESYSTEM=ON -DLIBCXX_ENABLE_LOCALIZATION=ON \
        -DLIBCXX_ENABLE_WIDE_CHARACTERS=ON -DLIBCXX_ENABLE_RANDOM_DEVICE=ON \
        -DLIBCXX_ENABLE_TIME_ZONE_DATABASE=OFF \
        -DLIBCXX_USE_COMPILER_RT=ON -DLIBCXX_INCLUDE_BENCHMARKS=OFF \
        -DLIBCXX_INCLUDE_TESTS=OFF -DLIBCXX_INCLUDE_DOCS=OFF \
        -DLIBCXX_HARDENING_MODE=fast >/dev/null
    ninja -C "$dir" >/dev/null
    ninja -C "$dir" install >/dev/null
    echo "build-c-toolchain: libunwind, libc++abi and libc++ $llvm_version in $sysroot"
}

case "${1:-all}" in
    musl) build_musl ;;
    headers) build_headers ;;
    builtins) build_builtins ;;
    cxx) build_cxx ;;
    all) build_musl; build_headers; build_builtins; build_cxx ;;
    *) echo "usage: $0 [musl|headers|builtins|cxx|all]" >&2; exit 2 ;;
esac
