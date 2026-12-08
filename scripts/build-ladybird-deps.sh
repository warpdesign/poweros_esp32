#!/bin/sh
# SPDX-License-Identifier: MPL-2.0
# Ladybird's dependencies for PowerOS on AArch64, built by vcpkg as
# Ladybird has them built: at the versions its vcpkg.json pins, with its
# overlay ports (its patches to curl, ICU, Skia, ffmpeg...), for the
# triplet arm64-poweros (sdk/c/vcpkg/triplets), whose compilers are
# sdk/c/cmake/PowerOS.cmake's.
#
#   scripts/build-ladybird-deps.sh [vcpkg install's options...]
#
# Ladybird is the checkout of the PowerOS port: the submodule ladybird/
# when it is checked out, else ~/Documents/Dev/ladybird-poweros
# (LADYBIRD=<dir> to name another): its vcpkg.json, made into the
# list PowerOS builds (below), and Meta/CMake/vcpkg/overlay-ports. vcpkg
# itself is cloned into toolchain/vcpkg at Ladybird's builtin-baseline.
# What is built is installed in toolchain/c-vcpkg/arm64-poweros; the
# tools some ports build with are the Mac's (arm64-osx). A port that fails
# does not stop the rest (--keep-going): the summary at the end names
# those that did.
#
# Left out of Ladybird's list, as PowerOS has nothing they would draw on:
# ANGLE, Vulkan and Qt (Ladybird's Qt UI is not the one PowerOS will
# have). D-Bus is kept, as Linux has it: Ladybird's Linux code is
# PowerOS's, and finds no bus to talk to; Skia without Vulkan, ffmpeg without VA-API and
# Vulkan, curl without HTTP/3, SDL3 without its X11, Wayland and IBus.
# Added: ncurses, which libedit takes from a Linux system.
#
# Needs the sysroot (scripts/build-c-toolchain.sh, `./zig build
# c-sysroot`), git, cmake, ninja and python3.
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
# The submodule (git submodule update --init ladybird), when it is there.
if [ -f "$root/ladybird/vcpkg.json" ]; then default_ladybird=$root/ladybird; else default_ladybird=$HOME/Documents/Dev/ladybird-poweros; fi
ladybird=${LADYBIRD:-$default_ladybird}
# toolchain/ may be a link (a worktree's): vcpkg wants its root as it is.
vcpkg_root="$(cd "$root/toolchain" && pwd -P)/vcpkg"
work="$root/toolchain/c-build/ladybird-deps"
installed="$root/toolchain/c-vcpkg"

if [ ! -f "$ladybird/vcpkg.json" ]; then
    echo "build-ladybird-deps: no Ladybird in $ladybird (LADYBIRD=<dir>)" >&2
    exit 1
fi
if [ ! -f "$root/toolchain/c-poweros/lib/libc.a" ]; then
    echo "build-ladybird-deps: no sysroot (scripts/build-c-toolchain.sh)" >&2
    exit 1
fi
baseline=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["builtin-baseline"])' "$ladybird/vcpkg.json")

# vcpkg at Ladybird's baseline.
if [ ! -d "$vcpkg_root/.git" ]; then
    git clone https://github.com/microsoft/vcpkg.git "$vcpkg_root"
fi
if [ "$(git -C "$vcpkg_root" rev-parse HEAD)" != "$baseline" ]; then
    git -C "$vcpkg_root" fetch -q origin
    git -C "$vcpkg_root" checkout -q "$baseline"
    rm -f "$vcpkg_root/vcpkg"
fi
if [ ! -x "$vcpkg_root/vcpkg" ]; then
    (cd "$vcpkg_root" && ./bootstrap-vcpkg.sh -disableMetrics)
fi

# The list PowerOS builds, made of Ladybird's.
mkdir -p "$work"
python3 - "$ladybird/vcpkg.json" "$work/vcpkg.json" <<'EOF'
import json, sys

source, target = sys.argv[1:3]
manifest = json.load(open(source))

left_out = {
    "angle", "vulkan", "vulkan-headers", "vulkan-memory-allocator",
    "qtbase", "qtpositioning",
}
features_left_out = {
    "curl": {"http3"},
    "ffmpeg": {"vaapi", "vulkan"},
    "skia": {"vulkan", "metal", "direct3d"},
}
without_defaults = {"sdl3"}
# What a Linux system has of its own and PowerOS has not: ncurses, for
# libedit's terminal.
added = ["ncurses"]

def feature_name(feature):
    return feature if isinstance(feature, str) else feature["name"]

dependencies = []
for dependency in manifest["dependencies"]:
    if isinstance(dependency, str):
        dependency = {"name": dependency}
    name = dependency["name"]
    if name in left_out:
        continue
    dependency = dict(dependency)
    if "features" in dependency:
        dropped = features_left_out.get(name, set())
        dependency["features"] = [f for f in dependency["features"] if feature_name(f) not in dropped]
    if name in without_defaults:
        dependency["default-features"] = False
    dependencies.append(dependency)
dependencies += [{"name": name} for name in added]

json.dump({
    "name": "ladybird-poweros-dependencies",
    "version-string": "0",
    "builtin-baseline": manifest["builtin-baseline"],
    "dependencies": dependencies,
    "overrides": manifest.get("overrides", []),
}, open(target, "w"), indent=2)
open(target, "a").write("\n")
EOF

# The sysroot's fingerprint, which the triplet passes through to vcpkg's
# hash of each package's build: a package built on older headers is built
# again. The packages are cached apart from other
# vcpkg builds'.
# Its headers: the packages are static libraries, compiled against the
# sysroot and linked by the programs that use them, so a change to musl's
# or the layer's code builds none of them again; one to a header does.
POWEROS_SYSROOT_ID=$(cd "$root/toolchain/c-poweros/include" && find . -type f | LC_ALL=C sort | xargs shasum -a 256 | shasum -a 256 | cut -c1-16)
export POWEROS_SYSROOT_ID
mkdir -p "$work/archives" "$root/toolchain/c-src/vcpkg-downloads"
VCPKG_ROOT="$vcpkg_root"
VCPKG_DISABLE_METRICS=1
export VCPKG_ROOT VCPKG_DISABLE_METRICS
exec "$vcpkg_root/vcpkg" install \
    --x-manifest-root="$work" \
    --x-install-root="$installed" \
    --x-buildtrees-root="$work/buildtrees" \
    --x-packages-root="$work/packages" \
    --downloads-root="$root/toolchain/c-src/vcpkg-downloads" \
    --binarysource="clear;files,$work/archives,readwrite" \
    --overlay-ports="$root/sdk/c/vcpkg/ports" \
    --overlay-ports="$ladybird/Meta/CMake/vcpkg/overlay-ports" \
    --overlay-triplets="$root/sdk/c/vcpkg/triplets" \
    --triplet=arm64-poweros --host-triplet=arm64-osx \
    --keep-going "$@"
