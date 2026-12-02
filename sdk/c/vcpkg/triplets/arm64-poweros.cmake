# SPDX-License-Identifier: MIT
# vcpkg's triplet for PowerOS on AArch64: static libraries, release
# builds only, compiled by sdk/c/cmake/PowerOS.cmake's compilers. The
# system is Linux to vcpkg as it is to CMake - a port's portfile knows
# what to do for Linux, and the layer answers Linux's calls - so the
# ports built are those a Linux build of Ladybird has, less what
# scripts/build-ladybird-deps.sh leaves out.
set(VCPKG_TARGET_ARCHITECTURE arm64)
set(VCPKG_CRT_LINKAGE dynamic)
set(VCPKG_LIBRARY_LINKAGE static)
set(VCPKG_CMAKE_SYSTEM_NAME Linux)
set(VCPKG_CMAKE_SYSTEM_PROCESSOR aarch64)
set(VCPKG_BUILD_TYPE release)
set(VCPKG_CHAINLOAD_TOOLCHAIN_FILE "${CMAKE_CURRENT_LIST_DIR}/../../cmake/PowerOS.cmake")
set(VCPKG_FIXUP_ELF_RPATH OFF)

# vcpkg takes a build for Linux on a Mac of the same CPU for no cross
# build: meson and autotools would run the programs they test the
# compiler with. Each is told.
set(VCPKG_MESON_CROSS_FILE "${CMAKE_CURRENT_LIST_DIR}/../meson-cross.ini")
set(VCPKG_MESON_NATIVE_FILE "${CMAKE_CURRENT_LIST_DIR}/../meson-native.ini")
# Only --host: vcpkg pastes this into a shell's command line, and
# configure finds the machine it runs on itself.
set(VCPKG_MAKE_BUILD_TRIPLET "--host=aarch64-unknown-linux-musl")

# The sysroot's fingerprint (scripts/build-ladybird-deps.sh sets it): a
# variable passed through is part of what vcpkg tells a package's build
# by, so a new musl, libc++ or layer builds the packages again.
set(VCPKG_ENV_PASSTHROUGH POWEROS_SYSROOT_ID)

# vcpkg would build every package again for any change to poweros-cc,
# which it takes for the compiler. What is built depends on the sysroot,
# which the fingerprint above follows; a change to the driver, the
# toolchain file or the meson files that changes what is built is one
# more generation here, which builds everything again.
set(VCPKG_DISABLE_COMPILER_TRACKING ON)
# Toolchain generation: 1 (__linux__, stdc-predef.h, -shared as ld -r)
