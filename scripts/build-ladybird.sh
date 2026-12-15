#!/bin/sh
# SPDX-License-Identifier: MPL-2.0
# Ladybird for PowerOS on AArch64: its C++ through poweros-c++ against
# the dependencies scripts/build-ladybird-deps.sh built
# (toolchain/c-vcpkg), its Rust for aarch64-poweros-linux-musl
# (sdk/c/rust), both on musl and the PowerOS layer.
#
#   scripts/build-ladybird.sh [ninja's targets...]     # default: js
#
# Ladybird is the checkout of the PowerOS port: the submodule ladybird/
# when it is checked out, else ~/Documents/Dev/ladybird-poweros
# (LADYBIRD=<dir> to name another); the build is its
# Build/poweros, and the programs `./zig build c -Dc` puts on the disks
# are copied to toolchain/c-ladybird/bin. With the JavaScript JIT, which
# generates AArch64 code there as on Linux (JS_JIT=OFF for the interpreter
# alone: an existing build is configured again when it was told
# otherwise). POWEROS tells
# Ladybird's CMake PowerOS from Linux (set here, not in PowerOS.cmake: a
# change to that file is a change to every package vcpkg built with it).
#
# A change to the layer (`./zig build c-sysroot`) is linked in only by a
# program linked again: ninja does not see libpoweros.a, which
# poweros-cc adds.
#
# Rust: the toolchain is the one Ladybird pins (rust-toolchain.toml), with
# its rust-src: std is built from source for the target (-Zbuild-std),
# with thread-locals emulated as C's are and the static relocation model,
# since PowerOS has no thread pointer and elf2seg no GOT. That takes
# nightly's switches, which RUSTC_BOOTSTRAP lets a release have.
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
# The submodule (git submodule update --init ladybird), when it is there.
if [ -f "$root/ladybird/vcpkg.json" ]; then default_ladybird=$root/ladybird; else default_ladybird=$HOME/Documents/Dev/ladybird-poweros; fi
ladybird=${LADYBIRD:-$default_ladybird}
toolchain="$(cd "$root/toolchain" && pwd -P)"
build="$ladybird/Build/poweros"

if [ ! -d "$toolchain/c-vcpkg/arm64-poweros" ]; then
    echo "build-ladybird: no dependencies (scripts/build-ladybird-deps.sh)" >&2
    exit 1
fi

# poweros-cc is the Rust target's linker (its spec names it), and what
# the crates' build scripts compile C with.
PATH="$root/sdk/c/bin:$PATH"
RUSTC_BOOTSTRAP=1
RUST_TARGET_PATH="$root/sdk/c/rust"
CARGO_UNSTABLE_BUILD_STD=std,panic_unwind,panic_abort
CARGO_UNSTABLE_JSON_TARGET_SPEC=true
# A target named by its spec is unstable to rustc as well: every cargo
# asks it with -Zunstable-options - the crates' builds (through
# RUSTC_TARGET_CPU_FLAGS below, which they set this to) and the rest, the
# `cargo metadata` of Meta/generate-licenses.py.
CARGO_TARGET_AARCH64_POWEROS_LINUX_MUSL_RUSTFLAGS=-Zunstable-options
export PATH RUSTC_BOOTSTRAP RUST_TARGET_PATH CARGO_UNSTABLE_BUILD_STD CARGO_UNSTABLE_JSON_TARGET_SPEC CARGO_TARGET_AARCH64_POWEROS_LINUX_MUSL_RUSTFLAGS
toolchain_version=$(sed -n 's/^channel = "\(.*\)"/\1/p' "$ladybird/rust-toolchain.toml")
rustup component add rust-src --toolchain "$toolchain_version" >/dev/null 2>&1 || true

# The licenses are compressed by a brotli that runs here: the one vcpkg
# built for arm64-poweros is PowerOS's (and without one they are kept as
# they are).
brotli=$(command -v brotli || echo BROTLI_EXECUTABLE-NOTFOUND)

# ICU's data as a file (sdk/c/ladybird/icudata.c): vcpkg's libicudata.a
# made into icudt78l.dat, which scripts/ladybird-tree.sh puts in
# share/icu, and ICU's stub linked in its place - the programs map the
# file, one copy for all of them, rather than each holding 28 MB.
llvm=$(for dir in "${POWEROS_LLVM:-}/bin" /opt/homebrew/opt/llvm/bin /usr/local/opt/llvm/bin; do
    if [ -x "$dir/llvm-objcopy" ]; then echo "$dir"; break; fi
done)
icu_lib="$toolchain/c-vcpkg/arm64-poweros/lib/libicudata.a"
icu="$build/poweros-icu"
if [ ! -f "$icu/libicudata.a" ] || [ "$icu_lib" -nt "$icu/libicudata.a" ] || [ "$root/sdk/c/ladybird/icudata.c" -nt "$icu/libicudata.a" ]; then
    rm -rf "$icu"
    mkdir -p "$icu/data"
    (cd "$icu/data" && "$llvm/llvm-ar" x "$icu_lib")
    member=$(ls "$icu/data")
    name=${member%_dat.o}
    "$llvm/llvm-objcopy" -O binary --only-section=.rodata "$icu/data/$member" "$icu/$name.dat"
    rm -rf "$icu/data"
    poweros-cc -O2 -I"$toolchain/c-vcpkg/arm64-poweros/include" -c "$root/sdk/c/ladybird/icudata.c" -o "$icu/icudata.o"
    "$llvm/llvm-ar" rcs "$icu/libicudata.a" "$icu/icudata.o"
fi
if [ -f "$build/CMakeCache.txt" ] && ! grep -q "^ICU_DATA_LIBRARY_RELEASE:FILEPATH=$icu/libicudata.a\$" "$build/CMakeCache.txt"; then
    cmake "$build" -DICU_DATA_LIBRARY_RELEASE="$icu/libicudata.a" -Dz_vcpkg_skia_link_libs_icudata_RELEASE="$icu/libicudata.a"
fi

js_jit=${JS_JIT:-ON}
if [ -f "$build/CMakeCache.txt" ] && ! grep -q "^ENABLE_JS_JIT:BOOL=$js_jit\$" "$build/CMakeCache.txt"; then
    cmake "$build" -DENABLE_JS_JIT="$js_jit"
fi

if [ ! -f "$build/build.ninja" ]; then
    cmake -S "$ladybird" -B "$build" -G Ninja \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_TOOLCHAIN_FILE="$toolchain/vcpkg/scripts/buildsystems/vcpkg.cmake" \
        -DVCPKG_CHAINLOAD_TOOLCHAIN_FILE="$root/sdk/c/cmake/PowerOS.cmake" \
        -DVCPKG_TARGET_TRIPLET=arm64-poweros \
        -DVCPKG_HOST_TRIPLET=arm64-osx \
        -DVCPKG_INSTALLED_DIR="$toolchain/c-vcpkg" \
        -DVCPKG_MANIFEST_INSTALL=OFF \
        -DPOWEROS=ON \
        -DBUILD_SHARED_LIBS=OFF \
        -DBUILD_TESTING=OFF \
        -DENABLE_GUI_TARGETS=ON \
        -DENABLE_JS_JIT="$js_jit" \
        -DENABLE_VAAPI=OFF \
        -DENABLE_INSTALL_HEADERS=OFF \
        -DENABLE_INSTALL_FREEDESKTOP_FILES=OFF \
        -DLADYBIRD_ENABLE_UPDATE_CHECK=OFF \
        -DLADYBIRD_ENABLE_CCACHE=OFF \
        -DRUST_TARGET_TRIPLE=aarch64-poweros-linux-musl \
        -DRUSTC_TARGET_CPU_FLAGS=-Zunstable-options \
        -DBROTLI_EXECUTABLE="$brotli" \
        -DICU_DATA_LIBRARY_RELEASE="$icu/libicudata.a" \
        -Dz_vcpkg_skia_link_libs_icudata_RELEASE="$icu/libicudata.a"
fi

if [ $# = 0 ]; then set -- js; fi
ninja -C "$build" "$@"

# What `./zig build c` puts on the disks (build/c.zig's `built`).
mkdir -p "$toolchain/c-ladybird/bin"
for program in js; do
    if [ -f "$build/bin/$program" ]; then
        cp -p "$build/bin/$program" "$toolchain/c-ladybird/bin/$program"
    fi
done
