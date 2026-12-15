#!/bin/sh
# SPDX-License-Identifier: MPL-2.0
# Ladybird's build (scripts/build-ladybird.sh) as PowerOS runs it: its
# programs made load files by elf2seg (--share: a program started again
# shares its code with the copy that runs), its resources, and the
# fontconfig file and cache folder it is told of, in a folder Ladybird/:
#
#   Ladybird/bin/ladybird, ladybird-hub, ladybird-net...
#   Ladybird/share/Lagom/...  Ladybird/share/fontconfig/fonts.conf
#   Ladybird/share/icu/icudt78l.dat (ICU's data, sdk/c/ladybird/icudata.c)
#   Ladybird/cache/fontconfig/
#
# which PowerOS has as Ladybird: (a volume of that name, or an assign).
#
#   scripts/ladybird-tree.sh <dir> [<url>]
#       the folder in <dir>/Ladybird; with <url>, the address <dir> is
#       served at (python3 -m http.server 8000 in <dir>: http://<mac>:8000),
#       <dir>/fetchall.script and <dir>/fetchbin.script too: a machine
#       that runs them (Execute) takes the folder, or its programs alone,
#       to Work:Ladybird (DEST=<path> for another place) with C:net/HTTPGet.
#       The programs are fetched with ICU's data, which is built with them.
#   scripts/ladybird-tree.sh --disk <image>
#       a disk image of its own (GPT, a posfs volume called Ladybird) for
#       QEMU: ./zig build virt64-display -Dc -Dvirt-mem=3G -Dvirt-drive=<image>
#
# LADYBIRD=<dir> names the checkout, as for build-ladybird.sh.
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
if [ -f "$root/ladybird/vcpkg.json" ]; then default_ladybird=$root/ladybird; else default_ladybird=$HOME/Documents/Dev/ladybird-poweros; fi
ladybird=${LADYBIRD:-$default_ladybird}
build="$ladybird/Build/poweros"
tools="$root/toolchain/c-build/host-tools"

usage() {
    echo "usage: scripts/ladybird-tree.sh <dir> [<url>] | --disk <image>" >&2
    exit 2
}
[ $# -ge 1 ] || usage
disk=
if [ "$1" = --disk ]; then
    [ $# -eq 2 ] || usage
    case $2 in /*) disk=$2 ;; *) disk=$(pwd)/$2 ;; esac
    out=$(mktemp -d)
    trap 'rm -rf "$out"' EXIT
else
    out=$1
    url=${2:-}
fi

if [ ! -x "$build/bin/ladybird-hub" ]; then
    echo "ladybird-tree: no Ladybird built in $build (scripts/build-ladybird.sh)" >&2
    exit 1
fi

# elf2seg, the SDK's, and mkfs, the build's.
(cd "$root/sdk" && ../zig build -p "$tools" >/dev/null)
if [ -n "$disk" ]; then
    (cd "$root" && ./zig build mkfs -p "$tools" >/dev/null)
fi

tree="$out/Ladybird"
rm -rf "$tree"
mkdir -p "$tree/bin" "$tree/share/fontconfig" "$tree/share/icu" "$tree/cache/fontconfig"
for elf in "$build"/bin/ladybird "$build"/bin/ladybird-*; do
    "$tools/bin/elf2seg" --share "$elf" "$tree/bin/$(basename "$elf")"
done
cp -R "$build/share/Lagom" "$tree/share/Lagom"
cp "$root/sdk/c/ladybird/fonts.conf" "$tree/share/fontconfig/fonts.conf"
cp "$build"/poweros-icu/*.dat "$tree/share/icu/"
du -sh "$tree/bin" "$tree/share"

if [ -n "$disk" ]; then
    "$tools/bin/mkfs" --gpt="$disk" --gpt-bytes=$((2048 * 1024 * 1024)) --gpt-tree="$tree" --gpt-boot-pri=-128 Ladybird DH2
    echo "ladybird-tree: $disk"
    exit 0
fi

# fetch <list> <script>: a script that makes the folders and fetches the
# files of <list> (paths under Ladybird/). FailAt 21: a folder that is
# there already (MakeDir's 20) does not stop it.
[ -n "$url" ] || exit 0
dest=${DEST:-Work:Ladybird}
fetch() {
    {
        echo "FailAt 21"
        echo "MakeDir $dest"
        (cd "$tree" && find . -mindepth 1 -type d | sed 's|^\./||' | sort) | while read -r d; do
            echo "MakeDir $dest/$d"
        done
        echo "$1" | while read -r f; do
            [ -n "$f" ] && echo "C:net/HTTPGet $url/Ladybird/$f TO $dest/$f QUIET"
        done
    } > "$2"
}
fetch "$(cd "$tree" && find . -type f | sed 's|^\./||' | sort)" "$out/fetchall.script"
fetch "$(cd "$tree" && find bin share/icu -type f | sort)" "$out/fetchbin.script"
echo "ladybird-tree: $tree, $out/fetchall.script, $out/fetchbin.script"
