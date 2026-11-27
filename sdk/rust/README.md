# Programs in Rust

A PowerOS program for the AArch64 boards can be written in Rust. It
builds against the `poweros` crate here, is linked as a Zig program is
(`sdk/program_a64psci.ld`), and becomes a load file for dos's `LoadSeg`
through the same `elf2seg`. The shell, `Version` and the Guru treat it
like any other program.

This is for programs without Rust's std (`#![no_std]`), on stable Rust.
Ordinary programs with std - `fn main`, `println!` - are built in
`std/`, on a nightly toolchain with std patched for PowerOS:
[Rust's std on PowerOS](std/README.md).

A program has the whole of the system's API in `poweros::sys`, generated
from the SDK itself: every structure, constant and library call, under
the Zig SDK's names. Over that sit safe wrappers for what a program uses
most (`exec`, `dos`), its entry, its `$VER:` string, a panic handler,
and a heap: `alloc`'s `Box`, `Vec`, `String`, `BTreeMap` and `format!`
over exec's `AllocVec` (`poweros::heap`). It has no `std`.

## What it needs

- Rust's `cargo`, with rustup's freestanding AArch64 target:
  `rustup target add aarch64-unknown-none`. Stable Rust is enough.
- The rest of this tree's build, for `elf2seg` and the disk images.

## Building

```sh
./zig build rust                   # zig-out/bin/rust/: RustHello, RustPanic, RustHeap, RustWindow, RustFiles, RustTasks, RustDraw (.seg)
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

## The whole API: `poweros::sys`

`sys` is the system as the Zig SDK has it, by the same names and paths:
`sys::dos::FileHandle` is `sdk.dos.FileHandle`, and
`sys::intuition::windows::WA_Title` is `sdk.intuition.windows.WA_Title`.
A library's calls are methods of its base type, by their names in the
autodocs: `sys::interface::intuition::IntuitionBase::OpenWindowTagList`.
Each carries the documentation and argument names from the library's
`.fd` file, and calls through the jump table. The layer is raw: the
calls are `unsafe`, and they take and return pointers as the system
does.

```rust
use poweros::sys;
use poweros::sys::interface::intuition::IntuitionBase;
use poweros::sys::intuition::windows as wn;
use poweros::sys::utility::TagItem;

let lib = sys.open_library(sys::intuition::INTUITIONNAME, 0)?;
let ib = unsafe { lib.sys::<IntuitionBase>() };   // open by its NAME, so this is its base
let tags = [
    TagItem { tag: wn::WA_Title, data: c"Hello".as_ptr() as usize },
    TagItem { tag: wn::WA_CloseGadget, data: 1 },
    TagItem::default(),                            // TAG_DONE
];
let w = unsafe { ib.OpenWindowTagList(tags.as_ptr()) };
```

`poweros::tags!` writes the same list without the `TagItem`s and the
`TAG_DONE`: `tags![wn::WA_Title => c"Hello", wn::WA_CloseGadget => true]`.
A tag's data may be a number, a `bool`, a `&CStr`, a reference or a raw
pointer (`tags::TagData`). What a pointer points at has to live as long
as whoever keeps the list does: a title as long as its window.

`examples/window` is the whole program: a window, text drawn into it
with its layer held, and its messages until the close gadget or Ctrl-C.

How the SDK's types come out in Rust:

| Zig | Rust |
|---|---|
| `extern struct` | `#[repr(C)]` struct, `Clone + Copy`, `Default` with Zig's defaults where every field has one |
| a field `u64 align(4)` (the ESP32 layouts') | `Align4<u64>`, a packed wrapper: `.0` or `.get()` |
| `extern union` | `#[repr(C)]` union |
| `packed struct(u32)` | `#[repr(transparent)]` newtype of the `u32`, a constant per field: its mask, or for a wider field `<name>_shift` and `<name>_mask` |
| `enum(u8)` | `#[repr(transparent)]` newtype of the `u8`, its values as constants (`NodeType::task`). Not a Rust enum: a value the program does not know would be undefined behaviour in one |
| `opaque`, a library's base | an opaque struct, only behind a pointer or a reference |
| `*T`, `?*T`, `[*]T` | `*mut T` / `*const T`: null where Zig's is optional |
| `?*const fn (...) callconv(.c)` | `Option<unsafe extern "C" fn(...)>` |
| a constant | `pub const`: an integer, a `bool`, a float, a string (`&CStr`, `&str`), an enum's value, a struct's value |

The size, alignment and offset of every field the bindings define are
written beside them as assertions (8445 of them), which rustc checks
as it builds the crate for the board. A layout Rust saw differently
would not build.

**Regenerating.** The bindings are made by `sdk/tools/rustgen` and kept
in the tree, as the Zig interfaces are. A type or an interface changed
in the SDK is a `../zig build rust-sys` in `sdk/`. The SDK's
`../zig build test` fails while they are out of date, naming the file.
The generator compiles a walk of the whole SDK, so it takes about a
minute. It sees the types as the `a64v80` chip does
(`poweros_chip` in its root, `sdk/hardware/hardware.zig`); the A76
chip's are the same.

Zig's own functions in the SDK (`dos.stdio.Printf`, the tag-list
builders, the list helpers) are Zig code, not system calls, and are not
in `sys`: Rust has its own for them (`core::fmt`, arrays of `TagItem`).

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

## Windows: `poweros::gui`

`Gui::open(sys)` opens intuition.library, graphics.library and
layers.library together. `Window::open(&gui, &tags![...])` opens a
window and closes it when dropped. `wait(signals)` waits for its next
message (or Ctrl-C). `messages()` takes each waiting message, replies to
it at once, and answers a copy (`gui::Message`: class, code, qualifier,
and the pointer's place from the inside's top left corner).
`inner_size()` and `attr(WA_*)` read the window.

`window.paint()` holds the window's layer and gathers the drawing for
the display (`BeginDraw` and `EndDraw`) until the `Painter` is dropped.
Its coordinates are the inside's, (0, 0) inside the border, and its
calls chain: `color(0xAARRGGBB)`, `move_to`, `line_to`, `text`,
`text_width`, `fill`, `frame`, `circle`, `erase`, `clear`. Colours are
32-bit: the graphics are true colour.

```rust
let gui = Gui::open(sys)?;
let window = Window::open(&gui, &tags![
    wn::WA_Title => c"Rust draws",
    wn::WA_InnerWidth => 360,
    wn::WA_InnerHeight => 220,
    wn::WA_CloseGadget => true,
    wn::WA_DragBar => true,
    wn::WA_IDCMP => wn::IDCMP_CLOSEWINDOW | wn::IDCMP_MOUSEBUTTONS,
])?;
window.paint().color(0xFF2F6FDB).fill(24, 24, 84, 74);
loop {
    window.wait(0);
    for msg in window.messages() {
        match msg.class {
            wn::IDCMP_CLOSEWINDOW => return dos::RETURN_OK,
            wn::IDCMP_MOUSEBUTTONS => { window.paint().fill(msg.x - 4, msg.y - 4, msg.x + 4, msg.y + 4); }
            _ => {}
        }
    }
}
```

## Files and directories: `poweros::fs`

`File` opens (`open`, `create`, `open_shared`), reads, writes and seeks a
file, and closes it when dropped. `fmt::Write` is there for `writeln!`,
and with the heap, `read_to_end`. `Lock` holds a shared or exclusive lock
until dropped: its `metadata` (name, size, type, protection, date), its
full path (`name`), and `read_dir`, the entries of a directory.
`fs::remove`, `rename`, `create_dir`, `metadata`, `read` and `write`
take a path. A path is dos's (`RAM:notes`, `Work:a/b`, `/x` for the
parent's `x`), given as a `&str`, at most 511 bytes.

An error is dos's code (`fs::Error`, `ERROR_*`), what `IoErr` said, and
it prints as dos says it: `NOWHERE:: device (or volume) is not mounted`.

```rust
use poweros::fs::{self, File, Lock};

fs::write(&dos, "RAM:notes", b"hello")?;
let mut file = File::create(&dos, "RAM:list")?;
writeln!(file, "line 1").ok();
for entry in Lock::shared(&dos, "SYS:C")?.read_dir()? {
    let entry = entry?;
    writeln!(out, "{:>8} {}", entry.size, entry.name()).ok();
}
```

## Tasks and locks: `poweros::task`, `poweros::sync`

`task::spawn(&dos, closure)` starts the closure as a process of its own
(dos's `CreateNewProc`), on whichever core is free, and answers a
`JoinHandle`. `join()` waits for it and gives back what the closure
answered. `task::Builder` names the task, sizes its stack (64 KiB by
default, where dos's own is 8 KiB), keeps it to one core (`core(n)`) or
sets its priority. A task writes to the program's output, lent and not
closed.

The handle waits for dos's end message (`NP_EndMsg`), which comes once
the process has ended and nothing runs on its stack any more. Only then
may the program's code, which the task ran, be unloaded. So dropping a
handle waits as well: no task outlives its handle, nor the program. The
closure is `Send + 'static`. A task opens the libraries it uses itself
(`Dos::open` inside the closure): a library is opened and closed by one
task. `Exec` may be taken along.

`sync::Mutex<T>` is exec's `SignalSemaphore` around the data. A task
waiting for it sleeps, whichever core it is on. The semaphore is made in
a block of its own on the first `lock`, because an initialised
semaphore points into itself and cannot move, so `Mutex::new` is
`const`. Locking it again from the task that holds it panics rather than
nest, as exec would allow.

```rust
let counter = Arc::new(Mutex::new(0u64));
let handles: Vec<_> = (0..4).map(|_| {
    let counter = counter.clone();
    task::spawn(&dos, move || for _ in 0..10_000 { *counter.lock() += 1 })
}).collect::<Result<_, _>>()?;
for handle in handles { handle.join(); }
assert_eq!(*counter.lock(), 40_000);
```

`task::current_core()`, `task::core_count()`, `task::current()` and
`task::delay(&dos, ticks)` are there too.

## The heap

`poweros::heap` is the global allocator (the crate's default `heap`
feature): a program says `extern crate alloc;` and has `Box`, `Vec`,
`String` and the rest. Every allocation is an `AllocVec` block,
16-byte aligned. A type aligned to more than that is placed in a block
that much larger, at the aligned address in it. A block is given back
when what holds it is dropped. Nothing gives it back when the program
ends, so a leaked block stays gone until the machine restarts. Running
out of memory is a panic, and so a Guru.

## In a std program

The crate's features are `rt` (the panic handler), `heap` (the global
allocator) and `alloc` (what needs `alloc`: tasks, `fs::read`,
`read_to_end`), which `heap` brings. `rt` and `heap` are on by default.
A program written with std ([Rust's std on PowerOS](std/README.md)) has
std's entry, panic handler and allocator, so it takes the crate with
`alloc` alone, and gets exec's base from std:

```toml
poweros = { path = "../../../poweros", default-features = false, features = ["alloc"] }
```

```rust
let base = std::ptr::NonNull::new(std::os::poweros::exec_base().cast()).unwrap();
// SAFETY: exec's base, which std was handed.
let exec = unsafe { poweros::exec::Exec::from_raw(base) };
poweros::rt::set_exec(&exec); // for tasks and error texts
```

Its tasks may use std there as std's threads do: `println!`,
`thread::current`, thread-locals.

## What to keep in mind

- **The stack.** A command runs on `CLI_DEFAULT_STACK`, 32 KiB on the
  64-bit boards, with a guard word at its bottom and no guard page. Deep
  formatting or large arrays on the stack want `Stack 65536` in the
  shell first.
- **Every core.** Tasks run on all four cores at once, so `Send` and
  `Sync` mean what they say. `Exec` may go anywhere. A library opened by
  a task is that task's to close, which is why `OpenLibrary`, and so
  `Dos`, is not `Send`.
- **One address space.** Everything runs at EL1, in one address space
  with the whole system. Rust keeps a program's own memory safe, but
  nothing keeps another task out of it.

## Layout

| | |
|---|---|
| `Cargo.toml` | the workspace: its members and the release profile |
| `.cargo/config.toml` | the target, the CPU and the link |
| `poweros/` | the crate: `exec`, `dos`, `fs`, `gui`, `task`, `sync`, `tags` (safe wrappers), `rt` (entry, `$VER:`, panic), `heap` (the allocator), `library` (jump tables) |
| `poweros/src/sys.rs`, `sys/` | the whole API, generated by `sdk/tools/rustgen`: do not edit |
| `examples/hello/` | `C:test/RustHello`: the guide's first program |
| `examples/panic/` | `C:test/RustPanic`: a failed check and its Guru |
| `examples/heap/` | `C:test/RustHeap`: `Vec`, `String`, `BTreeMap`, an over-aligned `Box`, and the memory all given back |
| `examples/window/` | `C:test/RustWindow`: Hello in a window, through `sys` |
| `examples/files/` | `C:test/RustFiles`: a self-test of `fs` in `RAM:`, or `RustFiles <dir>` to list one |
| `examples/tasks/` | `C:test/RustTasks`: a sum across every core, a counter under a `Mutex`, a task kept to each core |
| `std/` | programs written with Rust's std, and std's PowerOS platform ([its guide](std/README.md)) |
| `examples/draw/` | `C:test/RustDraw`: a window drawn into, clicked on and resized, through `gui` with no `unsafe` |
