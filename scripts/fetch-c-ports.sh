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
# What Ladybird's curl is built with besides: zlib, brotli and zstd for
# compressed answers, nghttp2 for HTTP/2. zlib's sum is zlib.net's,
# nghttp2's its release's checksums.txt, zstd's its release's .sha256;
# brotli has no tarball of its own, and its sum is that of GitHub's
# archive of the v1.2.1 tag.
fetch zlib-1.4 https://github.com/madler/zlib/releases/download/v1.4/zlib-1.4.tar.gz 02dd159783677a749c04adbdd02b55b8a2bcc7e054f51b76b549199a916ad584
fetch brotli-1.2.1 https://github.com/google/brotli/archive/refs/tags/v1.2.1.tar.gz 98d35d11a78dc453aebb7d10c3748f3f73ff78c8267c0dc697b8631f67bf7e8f
fetch zstd-1.6.0 https://github.com/meta/zstd/releases/download/v1.6.0/zstd-1.6.0.tar.gz 2ba599ae2a257976278e7e71e998433a387bfd18aa7b78678229fd5d84f5e9b8
fetch nghttp2-1.71.0 https://github.com/nghttp2/nghttp2/releases/download/v1.71.0/nghttp2-1.71.0.tar.gz 0cdd35ecec77919b4b7b245f87fe8d2216e3d62da854eb0838c594ff058042fc
