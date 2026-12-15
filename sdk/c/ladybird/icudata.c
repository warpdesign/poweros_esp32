// SPDX-License-Identifier: MIT
//
// ICU's data for Ladybird on PowerOS: a file, not a part of each program.
//
// vcpkg's libicudata.a is the data itself, 28 MB that every program
// linked with it has of its own - Ladybird's five, and every page process
// copies the part its loader cannot share. This is a libicudata.a in its
// place (scripts/build-ladybird.sh builds it, and makes the data
// icudt78l.dat): ICU's own stub, whose table of contents is empty, so
// that ICU looks for icudt78l.dat in its data directory and maps it - and
// the layer shares a file mapped to be read by all the programs that map
// it (sdk/c/poweros/mapfile.zig), so there is one copy.
//
// The directory is /Ladybird/share/icu (scripts/ladybird-tree.sh puts the
// file there), unless the variable ICU_DATA names another.

#include <stdint.h>
#include <stdlib.h>
#include <unicode/putil.h>
#include <unicode/udata.h>
#include <unicode/utypes.h>

// ICU's stubdata.h's.
typedef struct {
    uint16_t headerSize;
    uint8_t magic1, magic2;
    UDataInfo info;
    char padding[8];
    uint32_t count, reserved;
    uint64_t fakeNameAndData[2];
} __attribute__((aligned(16))) ICU_Data_Header;

const ICU_Data_Header U_ICUDATA_ENTRY_POINT = {
    32, 0xda, 0x27,
    {
        sizeof(UDataInfo), 0,
        0, // little-endian
        U_CHARSET_FAMILY, sizeof(UChar), 0,
        { 0x54, 0x6f, 0x43, 0x50 }, // "ToCP"
        { 1, 0, 0, 0 },
        { 0, 0, 0, 0 },
    },
    { 's', 't', 'u', 'b', 'd', 'a', 't', 'a' },
    0, 0,
    { 0, 0 },
};

// Before any constructor of Ladybird's can ask ICU for its data.
__attribute__((constructor(101))) static void poweros_icu_data_directory(void)
{
    char const* dir = getenv("ICU_DATA");
    if (!dir || !*dir)
        u_setDataDirectory("/Ladybird/share/icu");
}
