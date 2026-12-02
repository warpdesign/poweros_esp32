#!/bin/sh
# SPDX-License-Identifier: MPL-2.0
# The sources of the C and C++ programs ported to PowerOS (build/c.zig's
# ports), each a release checked against its SHA-256, unpacked into
# toolchain/c-src/ports/. The zig build puts a port on the AArch64 disks
# (-Dc) when its sources are there.
#
#   scripts/fetch-c-ports.sh
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
ports="$root/toolchain/c-src/ports"
mkdir -p "$ports"

# fetch <name> <url> <sha256>: <name>/ from the tarball at <url>.
fetch() {
    name=$1 url=$2 sum=$3
    if [ -d "$ports/$name" ]; then return; fi
    tarball="$ports/$name.tar.gz"
    curl -fL -o "$tarball.part" "$url"
    echo "$sum  $tarball.part" | shasum -a 256 -c - >/dev/null || {
        echo "fetch-c-ports: $url is not the release it should be" >&2
        rm -f "$tarball.part"
        exit 1
    }
    mv "$tarball.part" "$tarball"
    mkdir -p "$ports/$name.part"
    tar -xzf "$tarball" -C "$ports/$name.part" --strip-components=1
    mv "$ports/$name.part" "$ports/$name"
    rm -f "$tarball"
    echo "fetch-c-ports: $name in $ports"
}

fetch lua-5.5.1 https://www.lua.org/ftp/lua-5.5.1.tar.gz 1c4b4068d67061f2a2231ad2b5422e77acea1487ea9890f6320af614f4373dce
# sqlite.org gives SHA3-256 (b6ced585...57d9c4); this is the same file's SHA-256.
fetch sqlite-3540100 https://sqlite.org/2026/sqlite-autoconf-3540100.tar.gz 926ef8d3eab93fbf6e06011901273eec076b25594a4e1cdadd50c987f4f6d64e
