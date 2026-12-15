# C and C++ on PowerOS

A C or C++ program as it is written for a POSIX system - `main`,
`printf`, `fopen`, `malloc`, `pthread_create`, `std::thread`,
`std::filesystem`, exceptions - built with clang for the AArch64 boards
(the Raspberry Pi 4 and 5, QEMU's virt) against musl and libc++. It is a
load file like any other: the shell runs it with its arguments, `Version`
reads it, and its return code is `exit`'s.

There is no Linux kernel under musl: its few files that would make a
system call or touch `TPIDR_EL0` are replaced (`musl/`), and each of its
system calls is a call into the **PowerOS layer** (`poweros/`, in Zig),
which does what Linux would with exec's and dos's calls. Programs share
the machine's one address space, as every PowerOS program does.

What is ported so far, as its releases are: Lua 5.5 (`C:Lua`),
SQLite 3.54 (`C:SQLite3`), OpenSSL 3.6 (`C:net/openssl`), and curl 8.23
(`C:net/curl`) on OpenSSL, zlib 1.4, brotli 1.2 (`C:brotli`), zstd 1.6
(`C:zstd`) and nghttp2 1.71: HTTP/1.1 and HTTP/2, HTTPS, WebSockets,
answers compressed by gzip, deflate, br or zstd - curl as Ladybird
builds it, at the releases it has, with its three patches to curl
(`ports/curl/`), but HTTP/3, which Ladybird only tries where a site
offers it and goes without. The rest unchanged.

The layer is the PowerOS side of each call: files and drawers through
dos, memory from the program's pool, threads as dos processes, commands
the shell runs, pipes of PIPE:, sockets of bsdsocket.library.

## What it needs

```sh
brew install llvm lld cmake ninja
scripts/build-c-toolchain.sh        # once, and after a change to musl/ or llvm/
scripts/fetch-c-ports.sh            # the ports' sources
./zig build c-sysroot               # the layer into the sysroot
scripts/build-c-ports.sh            # zlib, brotli, zstd, nghttp2, OpenSSL, curl
scripts/build-ladybird-deps.sh      # Ladybird's dependencies, by vcpkg
scripts/fetch-certs.sh              # the roots TLS trusts (SYS:Certificates)
```

Building and running Ladybird, on the Pi 4B and in QEMU: [LADYBIRD.md](LADYBIRD.md).

`build-c-toolchain.sh` builds the sysroot, `toolchain/c-poweros`, with
Homebrew's clang: musl 1.2.6 with `musl/` laid over it, compiler-rt's
builtins at the clang's version, and libunwind, libc++abi and libc++ from
the same LLVM release (`llvm/poweros.patch` has libc++ take PowerOS for
Linux where musl is what it asks about). It takes a minute. `musl.patch`
is laid on musl's sources too: names looked up by bsdsocket.library.

`build-c-ports.sh` builds the ports that come with build systems of their
own as their releases are built anywhere - CMake's for zlib, brotli, zstd
and nghttp2, OpenSSL's `Configure`, curl's `configure` - with `poweros-cc`
as the compiler (OpenSSL's linux-aarch64, its C code; curl as
`aarch64-unknown-linux-musl`), into the prefix
`toolchain/c-ports`, where a port finds the libraries of those before
it. The zig build makes load files of the programs in its `bin/` (`built`
in `build/c.zig`). Run it again after a change to the layer, with
`c-sysroot` first: their programs are linked with the sysroot's. Both
trust Mozilla's roots, the PEM file of `fetch-certs.sh`, which the disk
has as `SYS:Certificates/cert.pem` beside the system's own store of them
(OPENSSLDIR is `/SYS/Certificates`); the clock has to be right for a
certificate to be, which `C:net/timesync` sees to.

## Building

```sh
./zig build c                       # zig-out/bin/c/*.seg
./zig build virt64 -Dc              # QEMU's virt, the programs in C: and C:test/
./zig build card -Dboard=rpi4b -Dcard-size=1024 -Dc   # the Pi 4's card
./zig build c-sysroot               # the layer into the sysroot, for poweros-cc on its own
```

`build/c.zig` lists the programs: the SDK's examples (`examples/`) and the
ports, which are built when their sources are there.

Outside the zig build, `bin/poweros-cc` and `bin/poweros-c++` are used as
a compiler is - by hand, from make or CMake (`CC=poweros-cc`):

```sh
sdk/c/bin/poweros-cc -O2 -c hello.c
sdk/c/bin/poweros-cc hello.o -o hello
zig-out/bin/elf2seg hello hello.seg     # the load file
```

They compile for the Pi 4's Cortex-A72 (which the A76 boards run as it is)
and link the way elf2seg wants a program: the static relocation model and
the small code model, laid out from 0 by `program_c.ld`, its relocations
kept. The target is `aarch64-unknown-none-elf` with `__poweros__`,
`__linux__` and `__unix__` defined (and `_GNU_SOURCE` for C++, as on
Linux): LLVM has no PowerOS target, and the none target gives the right
code.

**`__linux__`**, because what a program calls is Linux's: musl, Linux's
headers (`linux/`, `asm/`, from Alpine's linux-headers), the system calls
the layer answers by Linux's numbers. Code written for Linux takes its
Linux paths - libc++'s atomic waits are futexes, libvpx and opus ask
`getauxval(AT_HWCAP)` what the CPU has - as on WSL's first version. Code
that must tell PowerOS apart looks at `__poweros__` first. A Linux call
the layer does not have fails with ENOSYS at run time, and is logged
once.

`AT_HWCAP` is Linux's bits for what every core has: FP and Advanced SIMD
always, AES, PMULL, SHA1, SHA2, SHA512 and CRC32 where platform.resource
says so (`0xfb` on QEMU's A76; the Pi 4's A72 has no crypto
extensions).

Nothing is a shared object here, and builds ask for one anyway:
`-fPIC`, `-fPIE` and `-pie` are dropped, and a link with `-shared` makes
one relocatable object of the library's own objects (`ld -r`), which a
program that links it takes in as any object - what the library was to
be linked with is the program's to link.

For CMake, `cmake/PowerOS.cmake` is the toolchain file
(`-DCMAKE_TOOLCHAIN_FILE=sdk/c/cmake/PowerOS.cmake`): the two compilers,
LLVM's tools, the system named Linux - what a project knows what to do
with - libraries and headers looked for in the sysroot and in
`toolchain/c-ports` alone, pkg-config's files the ports' own, everything
static.

**Ladybird's dependencies** are vcpkg's, as Ladybird builds them:
`scripts/build-ladybird-deps.sh` clones vcpkg at Ladybird's baseline into
`toolchain/vcpkg` and builds Ladybird's list - from the port's own
checkout, `~/Documents/Dev/ladybird-poweros` (`LADYBIRD=` for another),
with its overlay ports - for the triplet `vcpkg/triplets/arm64-poweros`,
into `toolchain/c-vcpkg`. Left out: ANGLE, Vulkan, D-Bus and Qt; added:
ncurses, which libedit takes from a Linux system. vcpkg takes a build for
Linux on a Mac of the same CPU for no cross build, so the triplet tells
autotools `--host` and hands meson `vcpkg/meson-cross.ini` (PowerOS's
compilers, static libraries) and `vcpkg/meson-native.ini` (the Mac's,
for the tools a port runs while it builds). The sysroot's fingerprint is
in each package's hash: a new musl, libc++ or layer builds them again.

## A program

```c
#include <stdio.h>

static const char version[] __attribute__((section(".version"), used)) =
    "\0$VER: Hello 1.0 (02.12.2026)\r\n";

int main(int argc, char **argv)
{
    printf("Hello from C, with %d arguments\n", argc - 1);
    return 0;
}
```

## How it is on PowerOS

**Start and end.** dos starts the program at the layer's
`_program_entry`: it makes the argument line into argv - the command's
name, then the words as ReadArgs splits them (spaces between, a word in
double quotes as one, in which `*N` is a line end, `*"` a quote and `**` a star) - and the
environment from dos's variables, then runs `main` through musl on a
stack of its own: 256 KiB, or what the shell's `Stack` gives the command
if that is more. `exit` - `main`'s return, or called anywhere, on any
thread - runs the atexit functions and the destructors and flushes stdio,
as musl does; then the layer ends every thread, closes the files left
open, puts the shell's current directory back and frees all the memory
the program had. The return code is `exit`'s as it is: `exit(1)` is 1,
which a script's `If WARN` (5) does not see.

**Files.** A path with a colon is dos's own (`Work:src/main.c`, `T:x`).
Any other is POSIX's, made dos's: `.` and `..` (`../x` is dos's `/x`),
`/Volume/rest` for `Volume:rest`, `/tmp` for `T:`, `/dev/null` for
`NIL:`, `/dev/tty` for the console; getcwd answers the same way
(`/Work/src`). `/dev/urandom` and `/dev/zero` are the layer's.
Descriptors 0, 1 and 2 are the process's input, output and error output.
A file may be seeked past its end, as POSIX's may; fcntl's locks lock
nothing and always succeed.

**The environment** is a copy of dos's variables as the program starts:
its process's local ones (`Set`), then the global ones (`Setenv`, ENV:)
of names no local one has. setenv changes the copy, not dos's.

**Memory** is the program's memory pool. mmap gives page-aligned blocks
of it, cleared; there is no virtual memory to map, so a mapping is only
ever RAM, protections are not had (mprotect does nothing) and a file is
mapped by copying it in (MAP_SHARED to be written is refused).

**Threads** are dos processes of their own, each on the stack musl makes
for it; their locks and condition variables are futexes made of exec's
spinlocks and waitables. Every core runs them.

**Thread-locals** (`_Thread_local`, `thread_local`) are emulated
(`-femulated-tls`): `TPIDR_EL0` is the exception vectors' scratch, so
there is no thread pointer for the compiler to use. musl's own thread
pointer is the layer's.

**Signals** a program sends itself - raise, abort, kill of its own pid -
run their handlers; a signal left to its default ends the program, with
128 and the signal's number as the return code (abort: 134).

**Time.** `CLOCK_MONOTONIC` is the system counter; `CLOCK_REALTIME` dos's
date, which is local time taken for UTC, finer than its fiftieths of a
second by the counter. Sleeps are dos's Delay, to the fiftieth above.

**Commands** - posix_spawn, and so system and popen - are lines dos's
shell runs (`SystemTagList`), as Rust's `std::process::Command` has them:
`C:List SYS:` for `posix_spawn("C:List", {"List", "SYS:"})`, an argument
the shell would take for its own put in quotes, a name without a slash
found as the shell finds commands, and `/bin/sh -c line` the line itself.
The command reads its 0 and writes its 1 as the file actions leave them
(a pipe, a file, NIL: for one closed); its errors go to its 2 - through a
relay of the layer's when that is not its output, since a channel of
PIPE: takes one writer. Its environment is what the program's differs by
from dos's variables (`Set` lines before it). Its return code is its exit
status, 127 when it could not start; waitpid waits for it, and kill sends
its shell Ctrl-C. execve runs the command in the program's place: started,
waited for, the program ended with its status. The program's end waits
for the commands it started that still run. fork is not had.

A command is given the program's descriptors past 2 as Linux's child
would have them after its exec: those not closed on exec, then
posix_spawn's file actions played on them (a `dup2` onto 5 is the
command's 5). They are handed through the AF_UNIX registry (below), and
the command's layer takes them before `main`, each on its number
(`__POWEROS_FDS` names the handing; the command's environment does not
show it); what a command that is no C program never takes is let go of
when it ends. What may not leave the program is not handed: the net
task's sockets, eventfds, and 0, 1 and 2 as the program was given them.

**Pipes** are dos's PIPE: channels, one of their own each
(`PIPE:c-<pid>-<n>`): a read waits while the writer holds its end.

**Sockets** are bsdsocket.library's - IPv4 and IPv6, TCP and UDP - made
on a process of the layer's ("C net") that holds the library's one base,
since a base is its opener's and the program's sockets are used from any
thread. The library's sockets never wait there: a call that would is kept
until WaitSelect says the socket is ready, or its time is up (SO_RCVTIMEO,
SO_SNDTIMEO). poll and select take sockets, files and consoles together.
Linux's numbers - addresses, options, flags, errors - are made BSD's and
back. Names are looked up by the library (getaddrinfo, gethostbyname),
with the name servers the machine has; /etc/hosts and the numbers first,
as musl does (`musl.patch`). No SIGPIPE is raised: the write fails with
EPIPE.

**AF_UNIX** stream sockets are the layer's (`poweros/unix.zig`), between
the threads of a program and between programs: socketpair, a listener
bound to a path or an abstract name and its connections, and descriptors
sent in a message (SCM_RIGHTS), which come with the bytes they were sent
with - a read stops before them, and after. A program's layer is its
own, so what they share is the system's: one registry, in the system's
memory, found by the name of an exec semaphore - its names, its
connections and their bytes, the descriptors on their way - and the open
files a descriptor stands for are the system's memory too, so that
another program can hold them once this one has ended. A wait for one is
a waiter on the registry's list, signalled at each change (a poll with
the net task's sockets beside them waits in the net task). A name is
the registry's, not a file's: it is let go when its socket closes, and
stat and unlink do not see it. SO_PEERCRED's pid is the peer's program's.

**memfd_create** is memory as a file (`poweros/memfd.zig`), which
programs share by sending its descriptor - Ladybird's AnonymousBuffer.
It is the system's memory, page-aligned; mapped with MAP_SHARED it is its
own address, in every program, and a mapping holds it as its descriptors
do (MAP_PRIVATE is a copy). ftruncate sizes it, and once mapped it grows
only within what it had; read, write, seek, fstat and Linux's seals
(F_ADD_SEALS, F_GET_SEALS) are had.

**eventfd** is a counter of the layer's, which poll sees with the rest: a
write from another thread ends a poll that waits on sockets too (the net
task answers it, and poll looks again) - the way curl's multi handle
wakes itself.

**The main stack** is one the layer runs `main` on (NewStackRun): as big
as the shell's `Stack`, 256 KiB at least, or what the program asks for by
defining `const size_t __poweros_stack_size` (libc.a's is 0) - Linux
gives 8 MiB, which a deep recursion counts on. pthread_getattr_np tells
its bounds, as a garbage collector that scans it asks; a thread's stack
is the one musl made for it.

**Windows.** `<poweros/window.h>` (`include/`, which poweros-cc puts on
the include path) is PowerOS's own, not Linux's: a window of the default
screen for a program that paints its own pixels, with no toolkit in
between - `poweros_window_open`, `poweros_window_blit` of 32-bit pixels
(RGBA or BGRA, converted to the screen's), and
`poweros_window_next_event` for the close gadget, its size, the pointer,
the buttons, the wheel and the keys, waiting as long as it is told to.
The layer answers it over intuition.library and graphics.library
(`poweros/window.zig`), and closes the windows a program leaves open.
`C:test/CWindow` paints a moving gradient in one; Ladybird's
`--headless=window` shows its page in one.

**The system's own calls.** `<poweros/sys.h>` is the SDK in C: every
type a library takes, its constants and each library's calls as inline
functions through the base's jump table, the base first -
`OpenWindowTagList(ib, tags)`, `OpenLibrary(SysBase, INTUITIONNAME, 0)`;
`SysBase` and `DOSBase` are the program's exec and dos, which the layer
opened. It is generated from the SDK's Zig (`zig build c-sys` in sdk/,
sdk/tools/cgen) and checks every layout as it is compiled. The names are
the SDK's; one that more than one library has, or that the C library's
headers have too (sdk/tools/cgen/libc-names.txt), carries its library's
prefix - `graphics_Rect`, `bsdsocket_sockaddr`, `intuition_SendMessage`.
In C++ it is all in `namespace poweros`, its macros aside.
`C:test/CToolbar` is a window of buttons, a text field and a canvas made
with it.

**Tracing.** `Set CTRACE 1` before a program has the layer write every
call it makes - its Linux number, arguments and answer - to the system
log; a call the layer does not have is logged in any case, once.

**Fewer cores.** `SetEnv CCPUS 2` before a program has it told it has
two cores, when there are more (`sched_getaffinity`, and so `sysconf`'s
counts and Rust's `available_parallelism`): what sizes its thread pools
by them starts fewer threads. exec still runs its threads on every core.

**Smaller stacks.** `SetEnv CSTACK 6M` caps what a thread made after it
asks for its stack (`pthread_attr_setstacksize`; bytes, or K or M). On
AArch64 a thread's stack has memory only where it is touched, and the
cap is not needed; elsewhere it is RAM, all of it.

**Memory.** `SetEnv CMEM 60` before a program has the layer write what
its memory is to the system log every 60 seconds and as it ends - its
reservations and how much of them has memory, its other mappings, the
memfds it maps; `CMEM 0` only as it ends. `signal <task> E` (the exec
shell's) asks a running program for it at once. `C:memowners` says the rest: each
owner's largest blocks, and the VM pool's.

## The checks

`C:test/CTest` (files, directories, the environment, memory, signals,
time), `CThreads`, `CSpawn` (commands and pipes; needs C:Lua), `CNet`
(sockets on the loopback, and eventfd; `CNet example.com` also looks the
name up and fetches its page's head over QEMU's user network) and
`CUnix` (AF_UNIX in one program, and between it and commands it starts:
a socket handed on descriptor 5, a file, a socket and a memfd sent back
and forth, a connection by name; memfd's mappings and seals) each say PASS or FAIL for every check and return how
many failed.

## What it has, and what not yet

Not yet: `fork`, AF_UNIX datagrams, descriptors of the net task's
sockets and of eventfds sent or handed on, signals from outside the program (Ctrl-C as SIGINT), the CPU's exceptions
as SIGSEGV, `dlopen`, the time zone database, memory protections and
reservations larger than the RAM - which is what a browser engine's heaps
and WebAssembly ask for.
