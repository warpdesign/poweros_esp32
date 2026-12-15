/* SPDX-License-Identifier: MIT */
/*
 * Memory layout of a C or C++ program for PowerOS on AArch64, the input
 * of sdk/tools/elf2seg: the SDK's (sdk/program_a64psci.ld) - code, then
 * rodata and data, then bss, from 0 in one run, which elf2seg makes one
 * segment - with what C and C++ need besides:
 *
 * - `.init_array` and `.fini_array`, a C++ program's constructors and
 *   destructors of static objects (and C's __attribute__((constructor))):
 *   musl's __libc_start_main runs the first from __init_array_start to
 *   __init_array_end, and exit the second backwards. Each entry is a word
 *   holding an address, which elf2seg records for the loader as any other;
 * - the unwind tables, `.eh_frame` and the linker's index of it,
 *   `.eh_frame_hdr` (--eh-frame-hdr), between the symbols libunwind looks
 *   for on a machine without a dynamic loader (__eh_frame_start ...
 *   __eh_frame_hdr_end): a C++ exception unwinds the stack by them;
 * - the GOT that lld keeps for what it relaxed, in the data;
 * - where the code starts and ends, `__poweros_text_start` and
 *   `__poweros_text_end`, as in a Rust std program's layout;
 * - the read-only data after the code, before what is written: LoadSeg
 *   shares a program's pages between its running copies up to the first
 *   that is written or relocated (elf2seg --share), so what has no
 *   pointers in it comes first - ICU's data, 28 MB in each of Ladybird's
 *   programs, the strings, the constants - and the rest, whose pointers
 *   every copy relocates, after. Each copy then has its data, not the
 *   read-only data too, as pages of its own;
 * - code that holds addresses after that, where each copy's pages are:
 *   dav1d's (the AV1 decoder in Ladybird's page and image processes),
 *   whose hand-written NEON has jump tables of absolute addresses in its
 *   text, would otherwise end the shared pages inside the code.
 */
ENTRY(_program_entry)

SECTIONS
{
  . = 0x00000000;

  .text : ALIGN(16)
  {
    __poweros_text_start = .;
    *(EXCLUDE_FILE(*libdav1d.a:*) .text.unlikely EXCLUDE_FILE(*libdav1d.a:*) .text.unlikely.*)
    *(EXCLUDE_FILE(*libdav1d.a:*) .text.startup EXCLUDE_FILE(*libdav1d.a:*) .text.startup.*)
    *(EXCLUDE_FILE(*libdav1d.a:*) .text EXCLUDE_FILE(*libdav1d.a:*) .text.*)
    . = ALIGN(16);
    __poweros_text_end = .;
  }

  .eh_frame_hdr : ALIGN(8)
  {
    __eh_frame_hdr_start = .;
    *(.eh_frame_hdr)
    __eh_frame_hdr_end = .;
  }

  .eh_frame : ALIGN(8)
  {
    __eh_frame_start = .;
    KEEP(*(.eh_frame))
    __eh_frame_end = .;
  }

  .rodata : ALIGN(16)
  {
    *libicudata.a:*(.rodata .rodata.*)
    *(.rodata.str*)
    *(.rodata.cst*)
  }

  /* Each copy's own from here: what is relocated. */
  .text.relocated : ALIGN(16)
  {
    *libdav1d.a:*(.text .text.* .text.unlikely .text.unlikely.* .text.startup .text.startup.*)
  }

  .rodata.relocated : ALIGN(16)
  {
    *(.rodata .rodata.*)
  }

  /* On a page of its own: the shared pages end where it starts. */
  .data : ALIGN(4096)
  {
    /* The "$VER:" string, which nothing refers to: without KEEP the
       linker collects it, and `Version <file>` would find nothing. */
    KEEP(*(.version))
    . = ALIGN(8);
    __init_array_start = .;
    KEEP(*(SORT_BY_INIT_PRIORITY(.init_array.*) SORT_BY_INIT_PRIORITY(.ctors.*)))
    KEEP(*(.init_array .ctors))
    __init_array_end = .;
    __fini_array_start = .;
    KEEP(*(SORT_BY_INIT_PRIORITY(.fini_array.*) SORT_BY_INIT_PRIORITY(.dtors.*)))
    KEEP(*(.fini_array .dtors))
    __fini_array_end = .;
    *(.data .data.* .data.rel.ro .data.rel.ro.*)
    *(.gcc_except_table .gcc_except_table.*)
    /* The GOT lld keeps for the reaches of weak symbols it relaxed
       (elf2seg's gotReach): no code loads from it but for a weak symbol
       nothing defined, whose entry is 0. */
    *(.got .got.*)
    /* Up to the bss's own alignment, which a variable aligned to a
       cache line (128 bytes) makes more than 16: elf2seg takes the bss
       right after the data, with no more than a few bytes between. */
    . = ALIGN(MAX(16, ALIGNOF(.bss)));
  }

  .bss (NOLOAD) : ALIGN(16)
  {
    *(.bss .bss.* COMMON)
    . = ALIGN(16);
  }

  /DISCARD/ : { *(.comment) *(.note .note.*) }
}
