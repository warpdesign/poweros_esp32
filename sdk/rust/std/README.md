# Rust's std on PowerOS

An ordinary Rust program - `fn main`, `println!`, `std::env::args`,
`HashMap`, `std::thread::spawn`, `Mutex` - built for PowerOS's own
target, `aarch64-unknown-poweros`,
against Rust's standard library with a PowerOS platform added. It is a
load file like any other: the shell runs it, `Version` reads it, and a
panic unwinds, as on other systems.

Milestone 1 was what a command needs; milestone 2, threads and the
locks between them, panics that unwind, `exit` from any thread, and std
in tasks the `poweros` crate starts; milestone 3, files and drawers
through dos, with dos's paths, commands the shell runs, and dos's
variables as the environment. The network is the next one (see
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
thread still running. `RustThreads exit-busy`, `exit-join`, `exit-sleep`
and `exit-read` exit from a thread while the main task computes, joins,
sleeps or reads a line; `exit-task` exits from a `poweros` crate task the
main task joins. `RustThreads panic` panics on main.

`examples/files` is `C:test/RustStdFiles`: files written, read, appended
to, moved in and cut, their metadata, a drawer's entries, renames,
drawers made and removed, the current drawer, a read-only file, and
errors, in `T:RustStdFiles` - or in `<drawer>/RustStdFiles` with
`RustStdFiles Work:`. `RustStdFiles leave` ends with a file still open,
which the next run deletes.

`examples/command` is `C:test/RustCommand`: the shell's commands and the
other test programs run with `std::process::Command` - their output read
back, a return code, a line to one's input, errors apart from output,
an argument with quotes and stars, a variable, a drawer, NIL:, a file,
one left running, waited for and stopped with `kill`.

`examples/env` is `C:test/RustEnv`: local variables set, read, listed
and removed, a global one (ENV:) read and hidden behind a local one,
variables handed to a thread and to a command, and the shell's put back:
`Set RUSTENV_SHELL mine`, then `RustEnv`, which changes it, and `Get
RUSTENV_SHELL` says `mine` again.

`examples/net` is `C:test/RustNet`: on the machine itself (lo0), with no
network, a TCP echo over IPv4 and IPv6, two threads reading and writing
one stream at once, timeouts, a socket that does not wait, a connection
refused, a port in use and one listened on again past TIME_WAIT, a peek,
a stream shut for writing, UDP datagrams, the options, `localhost`
looked up and `hostname`. `RustNet connect 10.0.2.2:7777 hello` talks to
an echo server on the host of QEMU's user network, `RustNet serve 5555`
echoes one connection made to the machine, `RustNet lookup example.com`
asks the name servers, and `RustNet exit` exits from a thread while the
main task waits in an `accept`.

`examples/crates` is `C:test/RustCrates`: crates from crates.io, as they
are, each used by a check - regex, serde and serde_json, clap, anyhow,
tempfile and walkdir, rand and getrandom, sha2, flate2, chrono, rayon,
crossbeam-channel, tiny_http (a server on lo0, asked twice), log and
env_logger, uuid, toml, parking_lot's locks contended, and tokio's
runtimes, both kinds,
with timers, tasks, channels and `spawn_blocking`. `RustCrates --only
tokio` runs one check, `--list` names them, and `RustCrates --get
http://10.0.2.2:8000/` fetches a page with ureq from the host of QEMU's
user network (`python3 -m http.server 8000` there). A check a crate
cannot make on PowerOS yet prints `n/a`.

`examples/tokio` is `C:test/RustTokio`: tokio's net, on mio and socket2
as the workspace takes them. A TCP echo with 16 clients at once, a
mebibyte through it both ways at once (`into_split`), a connection
refused, a read ended by tokio's timer, UDP datagrams and their senders,
`TcpSocket`'s options, listener and connect (socket2), a linger set by
`SockRef`, a task woken from a thread outside the runtime, and the
current-thread runtime. Every socket call and every poll is a call on
the net task, so a round trip is some 2.3 ms through tokio in QEMU, 0.85
through std's blocking calls (`RustTokio latency`).

`examples/https` is `C:test/RustHttps`: HTTPS with rustls, ring's
cryptography under it, and ureq over it. ring's digests, HMAC, AES-GCM,
ChaCha20-Poly1305, X25519, Ed25519 and ECDSA P-256 against their
standards' test vectors, offline; then the clock, a TLS 1.3 and a TLS
1.2 handshake with example.com over a `TcpStream` and a request over
each, pages with ureq, and badssl.com's expired, wrong-name and
self-signed certificates each refused for that reason. With no network,
or the clock not set (`C:net/TimeSync`), those print `n/a`.
`RustHttps crypto` runs one check; `RustHttps --get <url>` fetches a
page.

`examples/stress` is `C:test/RustStress`: one kind of that work over and
over, a line before and after each round - `RustStress mutex 1000`, or
`RustStress all` for each kind in turn until it is stopped - to tell
which kind of work makes a machine stop, and after how much of it.

## How it works

The platform is std's `sys` for `target_os = "poweros"`: new files in
`library/std/src/sys/` (a `poweros` module in each area), and
`std.patch`, which adds the arm that picks them to std's existing
choices.

- **The entry.** dos starts a program at `_program_entry(SysBase, args,
  len)`, on the command's stack (32 KiB, or the shell's `Stack`).
  `start` keeps exec's base, opens dos.library, makes the program's
  memory pool, tells the unwinder where the program's tables are, and
  takes the argument line off the input. Then it runs the `main` rustc
  writes, which runs the program's own through std, on a stack of its own
  (exec's `NewStackRun`, 256 KiB or the shell's `Stack` if more), since
  unwinding takes more than the command's. `main` runs in a main frame, a
  few lines of assembly that keep the callee-saved registers. `main`'s
  result is the return code.
- **The end.** Returning from `main` and `std::process::exit(n)` both end
  in the main frame. `exit` gets back to it by putting the stack pointer
  back, without unwinding, as C's `exit` does. There std's net task is
  ended, closing the sockets left, then the threads still running, while
  the stack a scoped thread may borrow from is still there; then `NewStackRun` gives the stack back, and `finish`
  deletes the memory pool and closes the libraries.
- **`exit` from another thread** stores the code and has the main task
  get to the main frame. It signals a waitable that std's waits on the
  main task include (a futex's, `sleep`'s), and raises the main task's
  task exception until the program is ending. The main task only leaves
  from where that drops nothing it must not. A std wait leaves once the
  wait is over and off every list. The exception leaves when it
  interrupted the program's own code: where the main task was, its link
  register and every return address up to the main frame are the
  program's, no thread is being started, and no socket call is waiting
  on the net task (which writes the answer to the main task's stack: the
  call is given up first). In `Wait`, or in a library's code, the
  exception does nothing and the next one tries again, so a main task
  reading the console leaves once its line has come. The thread that
  exits waits to be ended with the rest.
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
  `CNTFRQ_EL0`), the same on every core. `SystemTime` is UTC: dos's
  date (`DateStamp`), and a file's, are the local time of the zone in
  `ENV:Sys/timezone`, which utility.library's `DateToUtc` and
  `UtcToDate` turn into UTC and back (as the system's own `TimeSync` and
  `Date` do). Neither the Pi 4 nor QEMU's virt has a clock that keeps
  the date over a power cut that PowerOS reads, so the date is 1 January
  1978 until `C:net/TimeSync` sets it: the boot does
  (`S:Network-Startup`) once the network is up.
- **Random.** `HashMap`'s keys and std's random bytes come from
  crypto.library's `RandomBytes`, the machine's generator: the Pi 4's
  RNG200. QEMU's virt has none, and gets them from timing jitter there.
  The `getrandom` crate (rand's, uuid's, and many another crate's) has no
  backend for PowerOS: the workspace builds it with its custom one
  (`--cfg getrandom_backend="custom"` in `.cargo/config.toml`), whose
  function - `__getrandom_v03_custom` for 0.3, `__getrandom_custom` for
  0.2 - std defines with the same bytes. A program of its own workspace
  sets the same flag.
- **A panic** unwinds the stack, as on other systems. The unwinder is
  the `unwinding` crate's, as on Xous, and reads the program's own unwind
  tables, which its link keeps (`program_std.ld`, `--eh-frame-hdr`). A
  thread's panic comes back from its `join` as an `Err`, and a `Mutex` it
  held is poisoned. `catch_unwind` catches one. A panic on main that
  nothing catches prints std's message on the error output and ends the
  program with return code 101:

  ```
  thread 'main' (29) panicked at examples/hello/src/main.rs:55:26:
  asked to panic, with 2 arguments
  ```

  An abort - a panic while panicking, or one that would unwind past a
  library's frames - is a dead-end Guru, `AN_ProgramPanic`.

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
- **Files and drawers** are dos's: a `File` is a file handle (`Open`),
  read and written with nothing buffered on the way, moved in with
  `Seek` and cut with `SetFileSize`; metadata and a drawer's entries are
  a lock and `Examine`/`ExNext`. `OpenOptions` pick dos's mode - an
  existing file, a new or emptied one, or either as it is - and look
  first whether the file is there where POSIX's flags would. A file
  whose protection forbids writing is not opened to be written. `rename`
  replaces a file that is there, as on other systems, though dos's own
  does not. A file or a drawer left open when the program ends - after
  `exit`, or in a thread the end killed - is closed then: dos would keep
  it in use for as long as the machine runs.
- **Commands** are lines the shell runs (`SystemTagList`), as a command
  typed at a prompt is: `Command::new("Dir").arg("SYS:")` is `Dir SYS:`,
  found where the shell finds a command, its status its return code (0,
  5 WARN, 10 ERROR, 20 FAIL). An argument with a space or a character of
  the shell's or `ReadArgs`'s is quoted; one without stays as it is, so
  `ALL` is still a keyword. A thread of std's runs each and keeps its
  code, which `wait` joins. Its input and output are the program's,
  NIL:, a file or a pipe - dos's PIPE: handler, which `std::io::pipe`
  is too; its errors go where the shell sends a command's, its output,
  unless they are NIL: or a pipe of their own (`*>`). Variables set for
  it are the shell's local ones (`Set`, before it), its drawer the shell
  starts in (`NP_CurrentDir`). `kill` is Ctrl-C to that shell, as
  `Break` sends it: a command stops where it looks for it.
- **The environment** is dos's variables: `env::var` is what the
  shell's `$name` is - the local variable (`Set`), else the global one
  in ENV: (`Setenv`) - and `env::vars` lists both, a local one hiding a
  global one of its name. `set_var` and `remove_var` change the calling
  thread's local ones: each thread is a process with its own, copied
  from the thread that started it, as a command's are; the global ones
  stay as they are. A variable removed while a global one has its name
  is hidden from then on. The main task's are the shell's, so what the
  program changed there is put back as it ends.
- **Networking** is bsdsocket.library's: `TcpStream`, `TcpListener`,
  `UdpSocket`, IPv4 and IPv6. A library base belongs to the task that
  opened it - its sockets, its error number, a signal of its task's that
  its waits use - while a Rust socket moves from thread to thread, so std
  opens the library once, on a task of its own (`std net`, started by
  the first call), and makes every socket call there. Its sockets never
  wait: a call that would (a read with nothing come, an `accept`, a
  `connect`) is kept and made again when `WaitSelect` says the socket is
  ready, so two threads may read and write one stream at once, and the
  timeouts are the task's (a read out of time is `WouldBlock`, as on
  Unix). The calling thread waits on a futex. A name is looked up
  (`lookup_host`, `ToSocketAddrs`) on the thread that asks, with a base
  of its own for that one call, since a lookup may wait for the name
  servers; `net::hostname` likewise. A listener has `SO_REUSEADDR`, as on
  Unix: it may listen again on its port while its last connections wait
  out TIME_WAIT (bsdsocket.library 1.21, which never shares a port with
  another listener). Not there: an IPv4 socket's TTL (`set_ttl`), and a
  linger with a time, which would hold the net task.
- **Errors** are dos's codes: `IoErr` is the OS error, its kind told
  from the code (`ERROR_OBJECT_NOT_FOUND` is `NotFound`), its text
  dos's (`Fault`): `object not found (os error 205)`. A socket's are
  bsdsocket.library's errnos, BSD's numbers, below dos's: `connection
  refused (os error 61)` is `ConnectionRefused`.
- **Paths** are dos's, handed to it as they are: `SYS:C/Dir`, `RAM:x`, a
  name from the current drawer, `/` for its parent. A path with a `:`
  before its first `/` is absolute, so one joined onto another replaces
  it, and nothing goes between a `:` and what follows (`RAM:` and `x`
  are `RAM:x`). The rest is std's `Path`: it splits at `/` only, so the
  volume stays in the first part (`SYS:C`), and it takes a `/` at the
  start for a root. `env::current_dir` is dos's name for the current
  drawer, `set_current_dir` changes the calling thread's (each is a
  process with its own, which the threads it starts begin in) - the main
  task's is the shell's, put back as the program ends. `temp_dir` is
  `T:`; `current_exe` is the program's drawer (`PROGDIR:`) and name.
- **Tasks std did not start** - the `poweros` crate's `task::spawn` -
  use std as a thread does: `println!`, `thread::current`, thread-locals.
  Such a task gets a block the first time it takes a thread-local. The
  block is on a list of its own, known by the task and its number
  (`Task.id`, never another task's), since its `tc_UserData` is not
  std's. Its destructors are not run: std does not see it end. A block
  whose task has gone is freed when the next such task's is made.

std cannot depend on the `poweros` crate, so its calls to exec, dos and
crypto go through vectors it writes itself (`sys/pal/poweros/abi.rs`).
`scripts/rust-std-vectors.py` checks every one against the generated
bindings.

A program may use the crate all the same, without its entry, panic
handler and allocator, which std has. `std::os::poweros` hands it exec's
base:

```toml
poweros = { path = "../../../poweros", default-features = false, features = ["alloc"] }
```

```rust
let base = std::ptr::NonNull::new(std::os::poweros::exec_base().cast()).unwrap();
// SAFETY: exec's base, which std was handed.
let exec = unsafe { poweros::exec::Exec::from_raw(base) };
poweros::rt::set_exec(&exec); // for its tasks and its error texts
```

## What it has, and what not yet

| | |
|---|---|
| has | `println!`/`eprintln!`/stdin, `env::args`, `env::var`, `vars`, `set_var`, `remove_var` (dos's local and global variables), `std::net` (`TcpStream`, `TcpListener`, `UdpSocket`, IPv4 and IPv6, timeouts, non-blocking, multicast, `lookup_host`, `hostname`), `process::Command` (`status`, `output`, `spawn`, `wait`, `try_wait`, `kill` as Ctrl-C, pipes, NIL:, files, variables, `current_dir`), `std::io::pipe`, `std::fs` (files, metadata, `read_dir`, `create_dir_all`, `remove_dir_all`, `rename`, `copy`, read-only), `env::current_dir`, `set_current_dir`, `temp_dir`, `current_exe`, dos's errors as `io::Error`s, `process::exit` (from any thread), the allocator (`Vec`, `String`, `Box`, `HashMap`, `BTreeMap`), `time::Instant`, `time::SystemTime`, random keys, panics that unwind (`catch_unwind`, a thread's in its `join`, poisoned locks); `std::os::poweros` (and its `net`: a socket's descriptor, bsdsocket.library's calls on the net task, a poll of many sockets); `thread::spawn`, `Builder`, `scope`, `park`, `sleep`, `available_parallelism`, `thread_local!`, `Mutex`, `Condvar`, `RwLock`, `Barrier`, `OnceLock`, `LazyLock`, `mpsc` |
| not yet | an IPv4 socket's TTL, a linger with a time; a global variable set from std (they are files in ENV:, `Setenv`'s); a command's cleared environment (`env_clear`); a command's errors apart while its output is the program's; file locks, links, `File::try_clone`, a file's creation time (dos keeps one date, the last change's, which `accessed` answers too) |

**What threads cannot do (yet):**

- `exit` from a thread waits for the main task to be somewhere it may
  leave from: a main task blocked in a library call - reading the
  console - ends the program once the call has returned.
- A task the program's end kills leaves its Task behind - 928 bytes
  each, as exec keeps a killed task's Task for whoever may still name it.
  That is a thread still running at the end, or the thread that called
  `exit`. A program that joins its threads and returns leaves nothing.
- A task std did not start keeps its thread-locals until the program
  ends: their destructors are not run, and the values stay in the
  program's memory.
- A panic that would unwind past a library's frames - out of a callback
  a library called - aborts there.

**dos refuses** to delete a file that is open, or to rename over one:
close it first. A file being made (`File::create`, `create_new`) is its
handle's alone until it is closed - no other handle opens it, not even
to read, and it is not renamed - though `metadata` and `exists` see it.

**Crates.** A crate that needs only std builds and runs as it is
(`examples/crates`). One that picks its code by system has nothing for
PowerOS until it is taught it:

- **libc's systems only:** `ctrlc`, `crossterm`, `console` and
  `indicatif`, `dirs`. They do not build. `socket2` and `mio`, and so
  `tokio::net`, did not either: the workspace takes them, and tokio, with
  PowerOS among their systems (`[patch.crates-io]` in `Cargo.toml`, a
  pull request to each), on `std::os::poweros::net` - socket2's calls on
  the net task, mio's selector on its `Poller` (`examples/tokio`).
  `hyper` and `reqwest` are tokio's and socket2's, untried yet. `ureq`
  makes HTTP and HTTPS requests on std's sockets as they are.
- **A stub for other systems:** `tempfile`'s named files
  (`NamedTempFile`, `tempfile()`, `persist`) answer "operation not
  supported on this platform"; `tempdir` works. With a backend of
  std::fs's (a pull request to the crate) they work as dos lets them: a named file
  is made, written, deleted when dropped, and a `TempPath` persisted;
  `persist` while the file is open, `persist_noclobber` (no hard links),
  `tempfile()` and `reopen` are refused - `RustCrates` checks each once
  the crate has it.
- **C, and a list of systems:** `ring`, rustls's cryptography (so
  ureq's `rustls` feature), compiles C and assembly for the systems it
  names, and draws its random numbers from getrandom on those alone.
  The workspace takes it with PowerOS among them (`[patch.crates-io]`
  in `Cargo.toml`: ring 0.17.14 and that, a pull request to the crate)
  and builds its C with clang and zig's archiver (`.cargo/config.toml`,
  `tools/ar`). Its getrandom is 0.2, whose `custom` feature a program
  turns on itself (`examples/https/Cargo.toml`). `aws-lc-rs`, rustls's
  default provider, needs CMake and a C library: rustls is taken with
  `default-features = false` and `ring`.
- **A generic fallback:** `parking_lot` parks a thread by spinning on its
  core until it is woken: its locks work, but a thread waiting on one of
  them keeps a core busy - beside six waiting threads, `RustCrates
  --only locks` takes 4 to 6 times as long over its work. With a parker
  on std's `thread::park` (a pull request to the crate) the waiters
  sleep, and the work takes as long as alone; a Condvar's hand-over from
  thread to thread is a wake then, some 25 µs.

## Moving to a newer nightly

The patch is made against one nightly's sources. A newer one is a new
`nightly` in the script, the patch made again against its sources, and
`library/` brought up to what that std's `sys` asks of a platform.

## Layout

| | |
|---|---|
| `aarch64-unknown-poweros.json` | the target: panics unwind, frame pointers kept |
| `program_std.ld` | the link: the SDK's layout, with the unwind tables kept, the code's bounds named, and `.data` and `.bss` as aligned as what is in them asks, with no gap before either |
| `std.patch` | the poweros arm in each of std's choices of platform, and in the unwinder's, `panic_unwind`'s and the personality's, and `std::os`, and dos's paths in `Path`, `std::net`'s (34 files) |
| `library/std/src/sys/` | the platform: `pal/poweros` (entry, end, calls, threads, futexes, `exit` from a thread, unwind tables), `alloc`, `stdio`, `args`, `time`, `random`, `thread`, `thread_local/key`, `fs`, `io/error`, `path`, `paths`, `pipe`, `process`, `env`, `net/connection` (with the net task, `server.rs`), `net/hostname`; `pal/poweros/open.rs` keeps what is open of dos's |
| `library/std/src/os/poweros/` | `std::os::poweros`: exec's and dos's bases, `ffi`'s `OsStrExt` and `OsStringExt`, `net`'s raw sockets, calls on the net task and `Poller` |
| `Cargo.toml`, `.cargo/config.toml`, `rust-toolchain.toml` | the workspace: the toolchain, the target, `-Zbuild-std` with `panic_unwind`, the link, ring with PowerOS, the C compiler for crates' C |
| `tools/ar` | the archiver of crates' C: zig's (LLVM's) |
| `examples/hello/` | `C:test/RustStd` |
| `examples/threads/` | `C:test/RustThreads` |
| `examples/stress/` | `C:test/RustStress` |
| `examples/files/` | `C:test/RustStdFiles` |
| `examples/command/` | `C:test/RustCommand` |
| `examples/env/` | `C:test/RustEnv` |
| `examples/net/` | `C:test/RustNet` |
| `examples/crates/` | `C:test/RustCrates` |
| `examples/https/` | `C:test/RustHttps` |
| `examples/tokio/` | `C:test/RustTokio` |
