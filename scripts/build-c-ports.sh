#!/bin/sh
# SPDX-License-Identifier: MPL-2.0
# The ports that are built with their own build systems - configure and
# make, as their releases are built anywhere - with sdk/c/bin/poweros-cc
# as the compiler. Their libraries and headers go into toolchain/c-ports
# (a prefix, as /usr/local is), where the next port finds them; their
# programs' ELF files into toolchain/c-ports/bin, which the zig build
# makes load files of and puts on the AArch64 disks (build/c.zig's
# `built`).
#
#   scripts/build-c-ports.sh            all of them, in order
#   scripts/build-c-ports.sh <name>...  those only: zlib, brotli, zstd,
#                                       nghttp2, openssl, curl
#
# Those with CMake builds are built with sdk/c/cmake/PowerOS.cmake.
#
# 0. zlib, brotli, zstd and nghttp2: the libraries curl is built with for
#    Ladybird - compressed answers (gzip and deflate, br, zstd) and
#    HTTP/2. brotli's and zstd's commands too, C:brotli and C:zstd.
# 1. OpenSSL: libcrypto, libssl and the openssl command, without the
#    assembly (C's code is the same on every board). OPENSSLDIR is
#    SYS:Certificates - /SYS/Certificates, as the layer names it - where
#    the disk has Mozilla's roots as one PEM file, cert.pem, beside the
#    system's own store of them (scripts/fetch-certs.sh).
# 2. curl: libcurl and the curl command, on OpenSSL and the libraries of
#    0, with SYS:Certificates/cert.pem as its CA bundle - and Ladybird's
#    patches to it (sdk/c/ports/curl/), laid on a copy of its sources.
#
# Needs the sysroot (scripts/build-c-toolchain.sh, then `./zig build
# c-sysroot`), the sources of scripts/fetch-c-ports.sh, perl and make.
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
ports="$root/toolchain/c-src/ports"
build="$root/toolchain/c-build/ports"
prefix="$root/toolchain/c-ports"
cc="$root/sdk/c/bin/poweros-cc"
jobs=$(sysctl -n hw.ncpu 2>/dev/null || nproc)

find_llvm() {
    for dir in "${POWEROS_LLVM:-}/bin" /opt/homebrew/opt/llvm/bin /usr/local/opt/llvm/bin; do
        if [ -x "$dir/llvm-ar" ]; then echo "$dir"; return; fi
    done
    echo "build-c-ports: no llvm-ar (brew install llvm, or POWEROS_LLVM=<llvm>)" >&2
    exit 1
}
llvm=$(find_llvm)

openssl_version=3.6.5
curl_version=8.23.0
zlib_version=1.4
brotli_version=1.2.1
zstd_version=1.6.0
nghttp2_version=1.71.0

# pkg-config finds the ports' libraries, never Homebrew's.
PKG_CONFIG_LIBDIR="$prefix/lib/pkgconfig"
PKG_CONFIG_PATH=
export PKG_CONFIG_LIBDIR PKG_CONFIG_PATH

need() {
    if [ ! -d "$ports/$1" ]; then
        echo "build-c-ports: no $ports/$1 (scripts/fetch-c-ports.sh)" >&2
        exit 1
    fi
}

# cmake_port <name> <source dir> <cmake options>...: configured, built
# and installed into the prefix.
cmake_port() {
    name=$1 source=$2
    shift 2
    dir="$build/$name"
    rm -rf "$dir"
    cmake -S "$source" -B "$dir" -G Ninja \
        -DCMAKE_TOOLCHAIN_FILE="$root/sdk/c/cmake/PowerOS.cmake" \
        -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$prefix" \
        -DCMAKE_INSTALL_LIBDIR=lib "$@"
    cmake --build "$dir" -j "$jobs"
    cmake --install "$dir"
}

build_zlib() {
    need "zlib-$zlib_version"
    cmake_port zlib "$ports/zlib-$zlib_version" \
        -DZLIB_BUILD_SHARED=OFF -DZLIB_BUILD_STATIC=ON -DZLIB_BUILD_TESTING=OFF
}

build_brotli() {
    need "brotli-$brotli_version"
    cmake_port brotli "$ports/brotli-$brotli_version" -DBUILD_SHARED_LIBS=OFF -DBUILD_TESTING=OFF
}

build_zstd() {
    need "zstd-$zstd_version"
    cmake_port zstd "$ports/zstd-$zstd_version/build/cmake" \
        -DZSTD_BUILD_SHARED=OFF -DZSTD_BUILD_STATIC=ON -DZSTD_BUILD_PROGRAMS=ON \
        -DZSTD_BUILD_TESTS=OFF -DZSTD_MULTITHREAD_SUPPORT=ON
}

build_nghttp2() {
    need "nghttp2-$nghttp2_version"
    cmake_port nghttp2 "$ports/nghttp2-$nghttp2_version" \
        -DENABLE_LIB_ONLY=ON -DBUILD_SHARED_LIBS=OFF -DBUILD_STATIC_LIBS=ON \
        -DENABLE_DOC=OFF -DBUILD_TESTING=OFF
}

build_openssl() {
    need "openssl-$openssl_version"
    dir="$build/openssl"
    rm -rf "$dir"
    mkdir -p "$dir"
    # linux-aarch64 for its build of POSIX's calls; the layer answers
    # them. no-asm: the C code; no-dso and no-module: no shared objects to
    # load; no-afalgeng: no Linux kernel crypto.
    (cd "$dir" && perl "$ports/openssl-$openssl_version/Configure" linux-aarch64 \
        no-asm no-shared no-dso no-module no-afalgeng no-tests no-docs \
        --prefix="$prefix" --libdir=lib --openssldir=/SYS/Certificates \
        CC="$cc" AR="$llvm/llvm-ar" RANLIB="$llvm/llvm-ranlib")
    make -C "$dir" -j"$jobs"
    make -C "$dir" install_sw
}

build_curl() {
    need "curl-$curl_version"
    dir="$build/curl"
    source="$build/curl-src"
    rm -rf "$dir" "$source"
    mkdir -p "$dir"
    cp -R "$ports/curl-$curl_version" "$source"
    for p in "$root"/sdk/c/ports/curl/*.patch; do
        patch -d "$source" -p1 --quiet < "$p"
    done
    (cd "$dir" && "$source/configure" \
        --host=aarch64-unknown-linux-musl --prefix="$prefix" \
        --disable-shared --enable-static \
        --with-openssl="$prefix" --with-ca-bundle=/SYS/Certificates/cert.pem --without-ca-path \
        --with-zlib="$prefix" --with-brotli="$prefix" --with-zstd="$prefix" \
        --with-nghttp2="$prefix" --without-libpsl --without-libidn2 \
        --disable-ldap --disable-docs \
        CC="$cc" AR="$llvm/llvm-ar" RANLIB="$llvm/llvm-ranlib")
    make -C "$dir" -j"$jobs"
    make -C "$dir" install
}

if [ $# = 0 ]; then set -- zlib brotli zstd nghttp2 openssl curl; fi
for port in "$@"; do
    case "$port" in
        zlib | brotli | zstd | nghttp2 | openssl | curl) "build_$port" ;;
        *) echo "build-c-ports: no port $port (zlib, brotli, zstd, nghttp2, openssl, curl)" >&2; exit 1 ;;
    esac
done
