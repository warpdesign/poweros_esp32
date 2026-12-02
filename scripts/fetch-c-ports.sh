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
# curl and OpenSSL, the releases Ladybird's vcpkg.json has; built by
# scripts/build-c-ports.sh with their own build systems. The roots they
# trust are scripts/fetch-certs.sh's, as the system's own TLS's are.
fetch openssl-3.6.5 https://github.com/openssl/openssl/releases/download/openssl-3.6.5/openssl-3.6.5.tar.gz a2157c2830efdec3788939b00c9b0638306d3f0bbb76dc4832ee503bb397df98
fetch curl-8.23.0 https://curl.se/download/curl-8.23.0.tar.gz e3de77cfa6367083c776a26647fc9f633b538c06c3baa73d931a252ac8f72b49
