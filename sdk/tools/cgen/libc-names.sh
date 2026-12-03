#!/bin/sh
# SPDX-License-Identifier: MIT
#
# libc-names.sh: the names the C library's headers define (musl's, in the
# sysroot of scripts/build-c-toolchain.sh) - its functions, variables,
# types, struct tags, enum constants and macros, one a line - into
# sdk/tools/cgen/libc-names.txt, which cgen reads: a name of the SDK's
# that is one of them carries its library's prefix in <poweros/sys.h>, so
# a program includes both. A macro's line starts with `#`: a field or an
# argument of that name would be expanded, and gets a `_` after it. Run
# again when the sysroot's musl changes.

set -e
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
inc="$root/toolchain/c-poweros/include"
cc="$root/sdk/c/bin/poweros-cc"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# Every header of musl's own (not the kernel's linux/ and asm/), as a
# program built with _GNU_SOURCE sees them all.
{
    echo '#define _GNU_SOURCE 1'
    (cd "$inc" && ls *.h sys/*.h netinet/*.h arpa/*.h net/*.h scsi/*.h 2>/dev/null) |
        grep -vE '^(stdatomic|threads|tgmath|complex)\.h$' | sed 's/.*/#include <&>/'
} > "$tmp/all.c"

{
    # The macros.
    "$cc" -w -E -dM "$tmp/all.c" | awk '$1 == "#define" { sub(/\(.*/, "", $2); print "#" $2 }'
    # What is declared at file scope, and the enums' constants.
    "$cc" -w -fsyntax-only -Xclang -ast-dump "$tmp/all.c" 2>/dev/null | sed 's/\x1b\[[0-9;]*m//g' |
        awk '
            /^\|-(FunctionDecl|VarDecl|TypedefDecl)/ || /^`-(FunctionDecl|VarDecl|TypedefDecl)/ {
                for (i = 2; i <= NF; i++) if ($i ~ /^\x27/) { print $(i - 1); break }
            }
            /^[|`]-(RecordDecl|EnumDecl)/ {
                for (i = 2; i <= NF; i++) if ($i == "struct" || $i == "union" || $i == "enum") { if ($(i + 1) != "definition") print $(i + 1); break }
            }
            /EnumConstantDecl/ {
                for (i = 2; i <= NF; i++) if ($i ~ /^\x27/) { print $(i - 1); break }
            }'
} | grep -E '^#?[A-Za-z_][A-Za-z0-9_]*$' | grep -vE '^#?__' | LC_ALL=C sort -u > "$here/libc-names.txt"
wc -l < "$here/libc-names.txt"
