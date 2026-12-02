#!/bin/sh
# SPDX-License-Identifier: MIT
# Builds a crate of this folder for aarch64-poweros-linux-musl:
#   sdk/c/rust/build.sh crust     # -> crust/target/aarch64-poweros-linux-musl/release/crust
set -eu
here=$(cd "$(dirname "$0")" && pwd)
PATH="$here/../bin:$PATH" RUSTC_BOOTSTRAP=1 RUST_TARGET_PATH="$here" \
CARGO_UNSTABLE_BUILD_STD=std,panic_unwind,panic_abort CARGO_UNSTABLE_JSON_TARGET_SPEC=true \
CARGO_TARGET_AARCH64_POWEROS_LINUX_MUSL_RUSTFLAGS=-Zunstable-options \
    exec cargo +1.98.0 build --release --target aarch64-poweros-linux-musl --manifest-path "$here/$1/Cargo.toml"
