/* SPDX-License-Identifier: MIT */
/*
 * Memory layout of a std program for PowerOS on AArch64: the SDK's
 * (sdk/program_a64psci.ld) - code, then rodata and data, then bss, from
 * 0 in one run, which elf2seg makes one segment - with what std needs
 * besides:
 *
 * - the unwind tables, `.eh_frame` and the linker's index of it,
 *   `.eh_frame_hdr` (--eh-frame-hdr): a panic unwinds the stack by them
 *   (std's sys/pal/poweros). Their pointers are PC-relative, right
 *   wherever the segment is loaded, since it moves as a whole;
 * - where the code starts and ends, `__poweros_text_start` and
 *   `__poweros_text_end`: what std asks of an address it finds on the
 *   main task's stack, whether it is the program's own code.
 */
ENTRY(_program_entry)

SECTIONS
{
  . = 0x00000000;

  .text : ALIGN(16)
  {
    __poweros_text_start = .;
    *(.text .text.*)
    . = ALIGN(16);
    __poweros_text_end = .;
  }

  .eh_frame_hdr : ALIGN(8)
  {
    __poweros_eh_frame_hdr = .;
    *(.eh_frame_hdr)
  }

  .eh_frame : ALIGN(8)
  {
    KEEP(*(.eh_frame))
    /* Up to .data's alignment, which a table may raise to a page -
       ring's P-256 one is 4096: .data follows with no gap (elf2seg).
       The zeros end the frames as their terminator would. */
    . = ALIGN(MAX(8, ALIGNOF(.data)));
  }

  .data : ALIGN(16)
  {
    /* The "$VER:" string, which nothing refers to: without KEEP the
       linker collects it, and `Version <file>` would find nothing. */
    KEEP(*(.version))
    *(.rodata .rodata.* .data .data.* .data.rel.ro .data.rel.ro.* .gcc_except_table .gcc_except_table.*)
    /* Up to .bss's own alignment, which a static may raise past 16 -
       crossbeam's CachePadded is 128 on AArch64: the load file's .bss
       follows its data with no gap (elf2seg). */
    . = ALIGN(MAX(16, ALIGNOF(.bss)));
  }

  .bss (NOLOAD) : ALIGN(16)
  {
    *(.bss .bss.* COMMON)
    . = ALIGN(16);
  }

  /DISCARD/ : { *(.comment) }
}
