# Rust's std on PowerOS

An ordinary Rust program - `fn main`, `println!`, `std::env::args`,
`HashMap`, `std::thread::spawn`, `Mutex` - built for PowerOS's own
target, `aarch64-unknown-poweros`,
against Rust's standard library with a PowerOS platform added. It is a
load file like any other: the shell runs it, `Version` reads it, and a
panic is a Guru.

Milestone 1 was what a command needs; milestone 2, threads and the
locks between them. Files and the network are the next ones (see
[What it has, and what not yet](#what-it-has-and-what-not-yet)).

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

`examples/threads` is `C:test/RustThreads`: a line for each of std's
threads, channels and locks it tries, and `all held` at the end.
`RustThreads detach` and `RustThreads exit` end the program with a
thread still running, `RustThreads panic` panics in a thread.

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

- **Threads** are dos processes, on whichever core is free, started with
  the program's input, output and error output lent (`println!` from any
  of them goes where the program's does). Each is called what its
  thread is (`ShowInfo TASKS`), gets 128 KiB of stack unless its
  `Builder` says otherwise, and its `ThreadId`'s OS number is its
  `Task.id`.
- **The program's end with threads.** A thread's process runs the
  program's code until its very end, so each is started with an end
  message, replied to the main task once nothing runs on its stack; the
  program's end waits for every one before its code may go. A thread
  still running when `main` returns - or calls `exit` - is ended with
  exec's `KillTask`, as a process's end ends its threads elsewhere.
- **Locks** - `Mutex`, `Condvar`, `RwLock`, `Once`, `park` - are std's
  futex ones. exec has no futex, so here it is one made of exec's
  spinlocks and waitables: 64 buckets of waiting tasks, each waiting on
  a waitable of its own with `WaitForAny`, which has the time limit
  `wait_timeout` and `recv_timeout` need.
- **Thread-locals.** The exception vectors use `TPIDR_EL0`, so there is
  no thread pointer and no native TLS: `thread_local!` is std's own,
  over keys, with a table per thread that std keeps - the main task's
  in a static, a thread's where its process's `tc_UserData` points. A
  thread's destructors run as it ends; the main task's do not (its
  memory goes with the program).

std cannot use the `poweros` crate, so its calls to exec, dos and
crypto go through vectors it writes itself (`sys/pal/poweros/abi.rs`).
`scripts/rust-std-vectors.py` checks every one against the generated
bindings.

## What it has, and what not yet

| | |
|---|---|
| has | `println!`/`eprintln!`/stdin, `env::args`, `process::exit`, the allocator (`Vec`, `String`, `Box`, `HashMap`, `BTreeMap`), `time::Instant`, `time::SystemTime`, random keys, panics as Gurus; `thread::spawn`, `Builder`, `scope`, `park`, `sleep`, `available_parallelism`, `thread_local!`, `Mutex`, `Condvar`, `RwLock`, `Barrier`, `OnceLock`, `LazyLock`, `mpsc` |
| not yet | `std::fs`, `std::net`, `std::process::Command`, `std::env::var` |

**What threads cannot do (yet):**

- `std::process::exit` is the main thread's: from another it aborts,
  since only the main task can get back to the entry's stack.
- A panic is an abort (the target has no unwinding), in a thread as
  anywhere: the Guru, not an `Err` from `join`.
- A thread the program's end kills leaves its Task behind - about 1 KiB
  each, as exec keeps a killed task's Task for whoever may still name it.
  A program that joins its threads leaves nothing.
- A task the `poweros` crate starts (`task::spawn`) may take std's
  locks, but has no thread-locals: `println!`, `thread::current` and
  the like abort there with a message. std's own threads are the ones
  for std.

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
| `std.patch` | the poweros arm in each of std's choices of platform (18 files) |
| `library/std/src/sys/` | the platform: `pal/poweros` (entry, end, calls, threads, futexes), `alloc`, `stdio`, `args`, `time`, `random`, `thread`, `thread_local/key` |
| `Cargo.toml`, `.cargo/config.toml`, `rust-toolchain.toml` | the workspace: the toolchain, the target, `-Zbuild-std`, the link |
| `examples/hello/` | `C:test/RustStd` |
| `examples/threads/` | `C:test/RustThreads` |
