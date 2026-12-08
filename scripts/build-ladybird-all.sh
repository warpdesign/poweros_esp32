#!/bin/sh
# SPDX-License-Identifier: MPL-2.0
# Ladybird for PowerOS from nothing but this checkout, every step in turn
# (sdk/c/LADYBIRD.md says what each one is):
#
#   scripts/build-ladybird-all.sh                      the build alone
#   scripts/build-ladybird-all.sh <dir> [<url>]        and the folder for a
#                                                      board, its fetch scripts
#   scripts/build-ladybird-all.sh --disk <image>       and a disk for QEMU
#
# The arguments are scripts/ladybird-tree.sh's. It can be run again after
# a failure: the toolchain, vcpkg's packages and Ladybird's build are kept
# (the ports of build-c-ports.sh are built again, a few minutes). A
# couple of hours the first time: Ladybird's dependencies and Ladybird.
#
# Needs macOS on Apple silicon with Homebrew's llvm lld cmake ninja
# autoconf autoconf-archive automake libtool nasm pkg-config, and rustup.
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"

step() { echo "==> $*"; }

if [ ! -f ladybird/vcpkg.json ]; then
    step "Ladybird's sources (the submodule)"
    git submodule update --init ladybird
fi

rust=$(sed -n 's/^channel = "\(.*\)"/\1/p' ladybird/rust-toolchain.toml)
step "Rust $rust, with its sources"
rustup toolchain install "$rust" --profile minimal --component rust-src

if [ ! -f toolchain/c-poweros/lib/libc++.a ]; then
    step "musl, compiler-rt and libc++ for PowerOS"
    scripts/build-c-toolchain.sh
fi
step "the ports' sources"
scripts/fetch-c-ports.sh
step "the PowerOS layer into the sysroot"
./zig build c-sysroot
step "zlib, brotli, zstd, nghttp2, OpenSSL and curl"
scripts/build-c-ports.sh
step "Ladybird's dependencies (vcpkg)"
scripts/build-ladybird-deps.sh
step "the root certificates"
scripts/fetch-certs.sh
step "Ladybird"
scripts/build-ladybird.sh ladybird Hub WebContent RequestServer ImageDecoder Compositor \
    AudioServer CameraServer MediaServer SystemProbe VideoDecoderServer WebRTCClient poweros_resources

if [ $# -gt 0 ]; then
    step "Ladybird as PowerOS runs it"
    scripts/ladybird-tree.sh "$@"
fi
