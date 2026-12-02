# SPDX-License-Identifier: MIT
# CMake's toolchain file for PowerOS programs on AArch64:
#
#   cmake -DCMAKE_TOOLCHAIN_FILE=sdk/c/cmake/PowerOS.cmake ...
#
# The compilers are sdk/c/bin/poweros-cc and poweros-c++, which compile
# and link as elf2seg wants a program (README.md). The system is named
# Linux to CMake: a project asks CMake what it builds for, and the answer
# it knows what to do with is Linux - POSIX's calls, musl's headers,
# static libraries - which is what the layer gives. A program tells
# PowerOS by `__poweros__`.
#
# Libraries and headers are looked for in the sysroot and in the ports'
# prefix (toolchain/c-ports, POWEROS_C_PORTS to name another), never the
# Mac's; programs CMake runs while building are the Mac's. Everything is
# static: there are no shared objects.
#
# Under vcpkg (sdk/c/vcpkg/triplets/arm64-poweros.cmake chain-loads this
# file) the ports' prefix is vcpkg's installed tree, which vcpkg adds to
# the paths itself, and its pkg-config files are vcpkg's to name.

set(CMAKE_SYSTEM_NAME Linux)
set(CMAKE_SYSTEM_PROCESSOR aarch64)
# For a project that has to tell PowerOS from Linux - what it would load
# with dlopen, a shared object it would ship - as __poweros__ tells code.
set(POWEROS TRUE)

get_filename_component(_poweros_c "${CMAKE_CURRENT_LIST_DIR}/.." ABSOLUTE)
get_filename_component(_poweros_root "${_poweros_c}/../.." ABSOLUTE)
if(DEFINED ENV{POWEROS_C_SYSROOT})
    set(_poweros_sysroot "$ENV{POWEROS_C_SYSROOT}")
else()
    set(_poweros_sysroot "${_poweros_root}/toolchain/c-poweros")
endif()
if(DEFINED ENV{POWEROS_C_PORTS})
    set(_poweros_ports "$ENV{POWEROS_C_PORTS}")
else()
    set(_poweros_ports "${_poweros_root}/toolchain/c-ports")
endif()

set(CMAKE_C_COMPILER "${_poweros_c}/bin/poweros-cc")
set(CMAKE_CXX_COMPILER "${_poweros_c}/bin/poweros-c++")
set(CMAKE_ASM_COMPILER "${_poweros_c}/bin/poweros-cc")
foreach(_tool ar ranlib nm objcopy objdump strip readelf)
    string(TOUPPER "${_tool}" _TOOL)
    find_program(CMAKE_${_TOOL} "llvm-${_tool}"
        HINTS "$ENV{POWEROS_LLVM}/bin" /opt/homebrew/opt/llvm/bin /usr/local/opt/llvm/bin
        NO_DEFAULT_PATH)
endforeach()

if(DEFINED VCPKG_TARGET_TRIPLET OR DEFINED ENV{VCPKG_ROOT} OR DEFINED Z_VCPKG_ROOT_DIR)
    set(_poweros_vcpkg TRUE)
else()
    set(_poweros_vcpkg FALSE)
endif()
list(APPEND CMAKE_FIND_ROOT_PATH "${_poweros_sysroot}")
if(NOT _poweros_vcpkg)
    list(APPEND CMAKE_FIND_ROOT_PATH "${_poweros_ports}")
endif()
set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)
set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_PACKAGE ONLY)
set(CMAKE_FIND_LIBRARY_SUFFIXES ".a")
set(BUILD_SHARED_LIBS OFF CACHE BOOL "PowerOS has no shared objects")
set(CMAKE_POSITION_INDEPENDENT_CODE OFF)

# pkg-config's .pc files are the ports' own, not Homebrew's.
if(NOT _poweros_vcpkg)
    set(ENV{PKG_CONFIG_LIBDIR} "${_poweros_ports}/lib/pkgconfig")
    set(ENV{PKG_CONFIG_SYSROOT_DIR} "")
endif()
