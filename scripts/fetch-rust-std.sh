#!/bin/sh
# SPDX-License-Identifier: MPL-2.0
# Rust's standard library for PowerOS: the pinned nightly toolchain, its
# library's sources with PowerOS's platform added (sdk/rust/std/), as a
# rustup toolchain of its own called `poweros`, in toolchain/rust-poweros.
#
#   scripts/fetch-rust-std.sh        make it, or make it again
#
# What it does:
#
# 1. Installs the nightly the patch was made against ($nightly below),
#    with its library's sources (rust-src). A std for a target of its own
#    is built from those sources by cargo (-Zbuild-std), which nightly
#    alone can.
# 2. Copies that toolchain to toolchain/rust-poweros - cloned where the
#    file system can (APFS), so it costs almost nothing - and patches the
#    copy's sources: the new files of sdk/rust/std/library/ go in, and
#    sdk/rust/std/std.patch adds PowerOS to the choices std makes for
#    each platform.
# 3. Links it to rustup as `poweros`, which sdk/rust/std/'s programs are
#    built with (their rust-toolchain.toml says so).
#
# Run it again after a change to sdk/rust/std/library or std.patch.
# Moving to a newer nightly is a new $nightly and a patch remade against
# its sources.
set -eu

nightly=nightly-2026-11-26
root=$(cd "$(dirname "$0")/.." && pwd)
std="$root/sdk/rust/std"
dest="$root/toolchain/rust-poweros"

command -v rustup >/dev/null || {
    echo "fetch-rust-std: no rustup (https://rustup.rs)" >&2
    exit 1
}

rustup toolchain install "$nightly" --profile minimal --component rust-src
sysroot=$(rustc +"$nightly" --print sysroot)

rm -rf "$dest"
mkdir -p "$root/toolchain"
# A clone of every file where the file system makes them (macOS's cp -c),
# a copy where it does not.
cp -Rc "$sysroot" "$dest" 2>/dev/null || {
    rm -rf "$dest"
    cp -a "$sysroot" "$dest"
}

library="$dest/lib/rustlib/src/rust/library"
cp -R "$std/library/." "$library/"
(cd "$library" && patch -p1 -s --no-backup-if-mismatch < "$std/std.patch")

rustup toolchain link poweros "$dest"
# cargo does not see a change to the sources of a std it builds
# (-Zbuild-std): the std programs' std is built again from these.
(cd "$std" && cargo clean -q) 2>/dev/null || true
echo "fetch-rust-std: toolchain 'poweros' in $dest ($nightly, std patched for PowerOS)"
