# Rust's std on PowerOS

An ordinary Rust program - `fn main`, `println!`, `std::env::args`,
`HashMap` - built for PowerOS's own target, `aarch64-unknown-poweros`,
against Rust's standard library with a PowerOS platform added. It is a
load file like any other: the shell runs it, `Version` reads it, and a
panic is a Guru.

This is milestone 1: what a command needs. Files, threads and the
network are the next ones (see [What it has, and what not yet](#what-it-has-and-what-not-yet)).

## What it needs

```sh
scripts/fetch-rust-std.sh      # once, and after a change to this folder's library/ or std.patch
```

The script installs the pinned nightly (`nightly-2026-11-26`) with its
library's sources, and copies that toolchain to `toolchain/rust-poweros`
(a clone on APFS, so it costs almost nothing). It patches the copy's std
for PowerOS and links it to rustup as `poweros`, which this workspace
builds with (`rust-toolchain.toml`). std itself is built from those
sources along with the program (`-Zbuild-std`), which needs nightly.

## Building

```sh
./zig build rust-std                    # zig-out/bin/rust/RustStd.seg
./zig build virt64 -Drust -Drust-std    # QEMU's virt, with RustStd in C:test/
./zig build card -Dboard=rpi4b -Drust -Drust-std -Dboot=...   # the Pi 4's card
```

`cargo build --release` here builds the same ELF files, in
`target/aarch64-unknown-poweros/release/`.

## A program

```rust
use std::collections::HashMap;

#[used]
#[unsafe(link_section = ".version")]
static VERSION: [u8; 34] = *b"\0$VER: RustStd 1.0 (26.11.2026)\r\n\0";

fn main() {
    let args: Vec<String> = std::env::args().collect();
    println!("Hello from std, with {:?}", args);
    let mut counts: HashMap<&str, usize> = HashMap::new();
    for word in "a b a".split_whitespace() {
        *counts.entry(word).or_default() += 1;
    }
    if counts["a"] != 2 {
        std::process::exit(10);
    }
}
```

`examples/hello` is `C:test/RustStd`. `RustStd exit 3` ends it with
return code 3, `RustStd ask` reads a line from stdin, and `RustStd
panic` shows what a panic gives.

## How it works

The platform is std's `sys` for `target_os = "poweros"`: new files in
`library/std/src/sys/` (a `poweros` module in each area), and
`std.patch`, which adds the arm that picks them to std's existing
choices.

- **The entry.** dos starts a program at `_program_entry(SysBase, args,
  len)`. A few lines of assembly save the caller's registers and its
  stack pointer and call `start`. `start` keeps exec's base, opens
  dos.library, makes the program's memory pool, takes the argument line
  off the input, and runs the `main` rustc writes, which runs the
  program's own through std. `main`'s result is the return code.
- **The end.** Returning from `main` and `std::process::exit(n)` both end
  in `finish`. `exit` gets back to the entry's frame by putting the stack
  pointer back, without unwinding, as C's `exit` does. `finish` deletes
  the memory pool and closes the libraries.
- **Memory.** Every allocation is a block of the program's pool (exec's
  `AllocPooled`). Deleting the pool at the end gives back everything,
  whatever the program leaked: `Avail` reads the same before a run and
  after.
- **stdin, stdout, stderr** are the process's `Input()`, `Output()` and
  `ErrorOutput()` (stderr is `Output()` where there is none), so `<`, `>`
  and the console all work.
- **The argument line on stdin.** The shell lends a command its argument
  line as the first bytes of its input, for `ReadArgs` to read
  (`RunCommand`). std splits its arguments from the line itself, so the
  line is taken off the input before `main` runs: stdin starts with what
  is typed after the command. It is taken only when the input's
  read-ahead is that line.
- **Arguments.** `args()` is the command's name (`GetProgramName`), then
  the line split as `ReadArgs` splits it: double quotes keep spaces, and
  `*"`, `**`, `*N` and `*E` inside them are a quote, a star, a newline and
  an escape.
- **Time.** `Instant` is the system counter (`CNTVCT_EL0`, at
  `CNTFRQ_EL0`), the same on every core. `SystemTime` is dos's date
  (`DateStamp`), the machine's own time, taken as UTC.
- **Random.** `HashMap`'s keys and std's random bytes come from
  crypto.library's `RandomBytes`, the machine's generator: the Pi 4's
  RNG200. QEMU's virt has none, and gets them from timing jitter there.
- **A panic** prints std's message on the error output, then a dead-end
  Guru, `AN_ProgramPanic`:

  ```
  thread 'main' (1) panicked at examples/hello/src/main.rs:55:26:
  asked to panic, with 2 arguments
  *** Guru Meditation #81000101.424D7A38
  *** a Rust program aborted: its panic is on its error output
  ```

std cannot use the `poweros` crate, so its calls to exec, dos and
crypto go through vectors it writes itself (`sys/pal/poweros/abi.rs`).
`scripts/rust-std-vectors.py` checks every one against the generated
bindings.

## What it has, and what not yet

| | |
|---|---|
| has | `println!`/`eprintln!`/stdin, `env::args`, `process::exit`, the allocator (`Vec`, `String`, `Box`, `HashMap`, `BTreeMap`), `time::Instant`, `time::SystemTime`, `thread::sleep`, `thread::available_parallelism`, random keys, panics as Gurus |
| not yet | `std::fs`, `std::thread::spawn`, `std::net`, `std::process::Command`, `std::env::var`, thread-locals and locks between threads |

**One task.** std starts no threads yet, and what it keeps - the locks
behind `stdout`, its thread-locals - is the main task's. A program may
still start tasks with the `poweros` crate (`task::spawn`). Those tasks
use the crate's calls, not std's own state (`println!`,
`std::io::stdout()`), and do not call `std::process::exit`. That is
milestone 2's: threads, with locks that hold between them.

**Paths** are still std's Unix rules. dos's (`SYS:C`, `/` for the
parent) come with `std::fs`.

## Moving to a newer nightly

The patch is made against one nightly's sources. A newer one is a new
`nightly` in the script, the patch made again against its sources, and
`library/` brought up to what that std's `sys` asks of a platform.

## Layout

| | |
|---|---|
| `aarch64-unknown-poweros.json` | the target |
| `std.patch` | the poweros arm in each of std's choices of platform (17 files) |
| `library/std/src/sys/` | the platform: `pal/poweros` (entry, end, calls), `alloc`, `stdio`, `args`, `time`, `random`, `thread` |
| `Cargo.toml`, `.cargo/config.toml`, `rust-toolchain.toml` | the workspace: the toolchain, the target, `-Zbuild-std`, the link |
| `examples/hello/` | `C:test/RustStd` |
