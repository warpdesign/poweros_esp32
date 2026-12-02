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
#   scripts/build-c-ports.sh openssl    only OpenSSL
#   scripts/build-c-ports.sh curl       only curl (needs OpenSSL's)
#
# 1. OpenSSL: libcrypto, libssl and the openssl command, without the
#    assembly (C's code is the same on every board). OPENSSLDIR is
#    SYS:Certificates - /SYS/Certificates, as the layer names it - where
#    the disk has Mozilla's roots as one PEM file, cert.pem, beside the
#    system's own store of them (scripts/fetch-certs.sh).
# 2. curl: libcurl and the curl command, on OpenSSL, with
#    SYS:Certificates/cert.pem as its CA bundle.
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

need() {
    if [ ! -d "$ports/$1" ]; then
        echo "build-c-ports: no $ports/$1 (scripts/fetch-c-ports.sh)" >&2
        exit 1
    fi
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
    rm -rf "$dir"
    mkdir -p "$dir"
    (cd "$dir" && "$ports/curl-$curl_version/configure" \
        --host=aarch64-unknown-linux-musl --prefix="$prefix" \
        --disable-shared --enable-static \
        --with-openssl="$prefix" --with-ca-bundle=/SYS/Certificates/cert.pem --without-ca-path \
        --without-libpsl --without-zlib --without-brotli --without-zstd \
        --without-nghttp2 --without-libidn2 --disable-ldap --disable-docs \
        CC="$cc" AR="$llvm/llvm-ar" RANLIB="$llvm/llvm-ranlib")
    make -C "$dir" -j"$jobs"
    make -C "$dir" install
}

case "${1:-all}" in
    openssl) build_openssl ;;
    curl) build_curl ;;
    all) build_openssl; build_curl ;;
    *) echo "build-c-ports: openssl, curl or all" >&2; exit 1 ;;
esac
