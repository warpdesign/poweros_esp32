# Programs in Rust

A PowerOS program for the AArch64 boards can be written in Rust. It
builds against the `poweros` crate here, is linked as a Zig program is
(`sdk/program_a64psci.ld`), and becomes a load file for dos's `LoadSeg`
through the same `elf2seg`. The shell, `Version` and the Guru treat it
like any other program.

This is the start of the port. A program has exec's libraries, memory
and alerts, dos's output, its entry, its `$VER:` string, a panic
handler, and a heap: `alloc`'s `Box`, `Vec`, `String`, `BTreeMap` and
`format!` over exec's `AllocVec` (`poweros::heap`). It has no `std`. Everything else in the API is to come,
made from the same `.fd` files the Zig SDK's interfaces are
(`sdk/fd/`).

## What it needs

- Rust's `cargo`, with rustup's freestanding AArch64 target:
  `rustup target add aarch64-unknown-none`. Stable Rust is enough.
- The rest of this tree's build, for `elf2seg` and the disk images.

## Building

```sh
./zig build rust                   # zig-out/bin/rust/RustHello.seg, RustPanic.seg, RustHeap.seg
./zig build virt64 -Drust          # QEMU's AArch64 virt, with them in C:test/
./zig build card -Dboard=rpi4b -Drust -Dboot=...   # the Raspberry Pi 4B's card, with them
```

`-Drust` puts the programs on both AArch64 disk images, the A76
machines' (`a64psci`: QEMU's virt, the CM5) and the ARMv8.0 machines'
(`a64v80`: the Raspberry Pi 4B, the CM4). It is the same load file on
both. Without `-Drust` the build never calls cargo.

`cargo build --release` in `sdk/rust/` builds the same ELF files in
`target/aarch64-unknown-none/release/`, which the `rust` step shares.
`sdk/zig-out/bin/elf2seg <elf> <seg>` makes one into a load file by
hand, and `-Dextra=a64psci,a64v80:c/hello=<seg>` puts that on the disks.

## A program

```rust
#![no_std]
#![no_main]

use core::fmt::Write;

use poweros::dos::{self, Dos};
use poweros::exec::Exec;

poweros::entry!(main);
poweros::version!("Hello", "1.0", "26.11.2026");

fn main(sys: &Exec, args: &[u8]) -> i32 {
    let Some(dos) = Dos::open(sys) else { return dos::RETURN_FAIL };
    let _ = writeln!(dos.output(), "Hello, world!");
    dos::RETURN_OK
}
```

`entry!` writes `_program_entry`, the function dos starts a program at,
around `main`. `main` gets exec and the rest of the command line, and
returns the command's return code. A library opened with
`Exec::open_library`, or a wrapper such as `Dos::open`, is closed again
when it is dropped. `version!` is the string `Version <file>` finds.

A new program is a crate in `examples/` (or anywhere in the workspace),
named in `Cargo.toml`'s `members`. For `-Drust` to put it on the disks,
`build/rust.zig`'s `programs` also needs its place on the disk.

## How it is built

`.cargo/config.toml` holds it all:

- **The target** is `aarch64-unknown-none`, at the Cortex-A72: ARMv8.0,
  without the LSE atomics or the AES and SHA instructions, which the
  BCM2711's cores were made without. The A76s run that code as it is,
  so one load file serves every AArch64 board. Atomics are exclusive
  loads and stores, and the vector registers are free to use: a task
  carries all 32.
- **The static relocation model and the small code model**, as Zig's
  programs are built (`sdk/build.zig`, `addProgram`). An ADRP pair
  reaches its data relative to its own page, which holds wherever the
  loader puts the segment, since the loader moves it by whole pages. A
  word that holds an address is an `R_AARCH64_ABS64`, which elf2seg
  records and the loader relocates. elf2seg refuses anything else: a
  GOT, TLS, or an absolute address in the code.
- **The linker script** is `sdk/program_a64psci.ld`. The `poweros`
  crate's build script puts `sdk/` on the linker's search path for it.
  The link keeps its relocations (`--emit-relocs`) for elf2seg.
- **A panic aborts**: there is no unwinding, and the script throws
  `.eh_frame` away.

## When a check fails

A panic is a dead-end Guru, `AN_ProgramPanic`, as a Zig program's is
(`sdk/docs/guides/programs.md`, "When a check fails"):

```
*** Guru Meditation #81000101.423BA550
*** main.rs:27: index out of bounds: the len is 3 but the index is 7
*** at 0x00000000423BA550 in RustPanic at +0x550
```

The text is the check's file, line and message. The offset is where the
panic handler returns to in core's `panic_fmt`, which is linked into the
program, so it names the program's load file. `llvm-addr2line -f -e
target/aarch64-unknown-none/release/panic 0x54c` (the offset less 4,
the call itself) resolves it on the ELF file, whose line tables the
release profile keeps. `C:test/RustPanic 7` makes that Guru.

The panic handler finds exec through what the entry kept, never through
`AbsExecBase`. That address is the board's (0x401F_F000 on the A76
boards, 0x001F_F000 on the Raspberry Pi 4), while the program is the
same on every one.

## The heap

`poweros::heap` is the global allocator (the crate's default `heap`
feature): a program says `extern crate alloc;` and has `Box`, `Vec`,
`String` and the rest. Every allocation is an `AllocVec` block,
16-byte aligned. A type aligned to more than that is placed in a block
that much larger, at the aligned address in it. A block is given back
when what holds it is dropped. Nothing gives it back when the program
ends, so a leaked block stays gone until the machine restarts. Running
out of memory is a panic, and so a Guru.

## What to keep in mind

- **The stack.** A command runs on `CLI_DEFAULT_STACK`, 32 KiB on the
  64-bit boards, with a guard word at its bottom and no guard page. Deep
  formatting or large arrays on the stack want `Stack 65536` in the
  shell first.
- **Every core.** Tasks run on all four cores at once, so `Send` and
  `Sync` mean what they say. `Exec` may go anywhere. A library opened by
  a task is that task's to close, which is why `OpenLibrary` is not
  `Send`.
- **One address space.** Everything runs at EL1, in one address space
  with the whole system. Rust keeps a program's own memory safe, but
  nothing keeps another task out of it.

## Layout

| | |
|---|---|
| `Cargo.toml` | the workspace: its members and the release profile |
| `.cargo/config.toml` | the target, the CPU and the link |
| `poweros/` | the crate: `library` (jump tables), `exec`, `dos`, `rt` (entry, `$VER:`, panic), `heap` (the allocator) |
| `examples/hello/` | `C:test/RustHello`: the guide's first program |
| `examples/panic/` | `C:test/RustPanic`: a failed check and its Guru |
| `examples/heap/` | `C:test/RustHeap`: `Vec`, `String`, `BTreeMap`, an over-aligned `Box`, and the memory all given back |
