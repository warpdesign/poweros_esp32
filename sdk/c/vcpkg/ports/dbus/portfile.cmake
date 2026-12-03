# vcpkg's dbus port at Ladybird's baseline, for PowerOS: libdbus as a
# static library (vcpkg's port is dynamic only, and PowerOS links all
# statically), and without the daemon and its tools - PowerOS runs no bus.
# What a program does with libdbus finds no bus to connect to, as on a
# Linux system without one.

vcpkg_from_gitlab(
    GITLAB_URL https://gitlab.freedesktop.org/
    OUT_SOURCE_PATH SOURCE_PATH
    REPO dbus/dbus
    REF "dbus-${VERSION}"
    SHA512 267c5346e5974682ade56f7bffaac74d356afaec9e569d49f3140eaeb6271d8c242fbe90f487f15c9bc5d656b742eb71e488c9137226be638d639fecdf6506a8
    HEAD_REF master
    PATCHES
        cmake.dep.patch
        pkgconfig.patch
        getpeereid.patch # missing check from configure.ac
        libsystemd.patch
        remove-path.patch
        remove-var-lib-dbus-creation.patch
        session-socket-dir.diff
)

# The library as BUILD_SHARED_LIBS says (vcpkg's linkage), and only it.
vcpkg_replace_string("${SOURCE_PATH}/CMakeLists.txt" "set(BUILD_SHARED_LIBS ON)" "")
vcpkg_replace_string("${SOURCE_PATH}/dbus/CMakeLists.txt" "add_library(dbus-1 SHARED" "add_library(dbus-1")
vcpkg_replace_string("${SOURCE_PATH}/CMakeLists.txt" "add_subdirectory( bus )" "")
vcpkg_replace_string("${SOURCE_PATH}/CMakeLists.txt" "add_subdirectory( tools )" "")
vcpkg_replace_string("${SOURCE_PATH}/CMakeLists.txt" "add_subdirectory( doc )" "")

vcpkg_check_features(OUT_FEATURE_OPTIONS options
    FEATURES
        systemd ENABLE_SYSTEMD
        x11     DBUS_BUILD_X11
        x11     CMAKE_REQUIRE_FIND_PACKAGE_X11
)

unset(ENV{DBUSDIR})

vcpkg_cmake_configure(
    SOURCE_PATH "${SOURCE_PATH}"
    OPTIONS
        -DDBUS_BUILD_TESTS=OFF
        -DDBUS_ENABLE_DOXYGEN_DOCS=OFF
        -DDBUS_ENABLE_XML_DOCS=OFF
        -DDBUS_INSTALL_SYSTEM_LIBS=OFF
        -DDBUS_WITH_GLIB=OFF
        -DTHREADS_PREFER_PTHREAD_FLAG=ON
        -DXSLTPROC_EXECUTABLE=FALSE
        -DDBUS_RUNSTATEDIR=/run
        "-DCMAKE_INSTALL_SYSCONFDIR=${CURRENT_PACKAGES_DIR}/etc/${PORT}"
        ${options}
    OPTIONS_RELEASE
        -DDBUS_DISABLE_ASSERT=OFF
        -DDBUS_ENABLE_STATS=OFF
        -DDBUS_ENABLE_VERBOSE_MODE=OFF
    MAYBE_UNUSED_VARIABLES
        DBUS_BUILD_X11
        DBUS_WITH_GLIB
        ENABLE_SYSTEMD
        THREADS_PREFER_PTHREAD_FLAG
)
vcpkg_cmake_install()
vcpkg_cmake_config_fixup(PACKAGE_NAME "DBus1" CONFIG_PATH "lib/cmake/DBus1")
vcpkg_fixup_pkgconfig()

file(REMOVE_RECURSE
    "${CURRENT_PACKAGES_DIR}/debug/include"
    "${CURRENT_PACKAGES_DIR}/debug/share"
    "${CURRENT_PACKAGES_DIR}/debug/var/"
    "${CURRENT_PACKAGES_DIR}/etc"
    "${CURRENT_PACKAGES_DIR}/share/dbus-1"
    "${CURRENT_PACKAGES_DIR}/share/doc"
    "${CURRENT_PACKAGES_DIR}/var"
)

vcpkg_install_copyright(FILE_LIST "${SOURCE_PATH}/COPYING")
