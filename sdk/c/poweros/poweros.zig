// SPDX-License-Identifier: MIT
//! The PowerOS layer under musl: what a C or C++ program built with
//! poweros-cc has instead of a Linux kernel. musl is musl, with the few
//! files that would trap into a kernel or touch TPIDR_EL0 changed
//! (sdk/c/musl/); each of its system calls is a call to
//! `__poweros_syscall`, which does what Linux would with exec's and dos's
//! calls. A program links it as libpoweros.a, after libc.a.
//!
//! - `start.zig`: dos's entry, `_program_entry`, the argument line made
//!   into argv, and `main` started on a stack of its own through musl's
//!   `__libc_start_main`; the program's end, wherever `exit` is called.
//! - `syscall.zig`: the calls, by Linux's numbers for AArch64.
//! - `files.zig`: file descriptors, as dos's handles and locks.
//! - `paths.zig`: a POSIX path as dos names it.
//! - `memory.zig`: mmap, from the program's memory pool.
//! - `thread.zig`: threads, each a dos process; the thread pointer musl
//!   keeps a thread's state at, and the thread-locals a program has
//!   (`-femulated-tls`).
//! - `futex.zig`: the futexes musl's locks are made of.
//! - `env.zig`: the environment, dos's variables.
//! - `process.zig`: commands - posix_spawn, waitpid, execve - as lines
//!   dos's shell runs.
//! - `sockets.zig`: sockets on bsdsocket.library, its calls made on a
//!   task of the layer's; poll and select over them; names looked up.
//! - `signals.zig`: signal handlers, run when the program raises one.
//! - `window.zig`: windows to paint pixels in, <poweros/window.h>.
//! - `flock.zig`: whole-file locks between programs.
//!
//! Everything a program takes - memory, files, locks - is given back
//! when it ends, however it ends, as the pool and the descriptor table
//! hold it all.

const sdk = @import("sdk");
const exec = sdk.exec;
const ExecBase = sdk.interface.exec.ExecBase;
const DosBase = sdk.interface.dos.DosBase;

/// A failed safety check is a Guru naming it, as in any program.
pub const panic = sdk.exec.panic;

comptime {
    _ = @import("start.zig");
    _ = @import("syscall.zig");
    _ = @import("thread.zig");
    _ = @import("signals.zig");
    _ = @import("process.zig");
    _ = @import("sockets.zig");
    _ = @import("window.zig");
}

/// exec, as the entry was handed it.
pub var sys: *ExecBase = undefined;
/// dos.library, opened by the entry.
pub var dos: *DosBase = undefined;
/// The same two for C: <poweros/sys.h>'s `SysBase` and `DOSBase`, which a
/// program calls exec and dos with as the SDK's interfaces have them.
pub export var SysBase: ?*ExecBase = null;
pub export var DOSBase: ?*DosBase = null;

/// The task the program was started on, which runs `main`.
pub var main_task: *exec.Task = undefined;

/// The program's memory pool, and the semaphore its calls are made
/// under: a pool is no more than one task's at a time.
var pool: ?*anyopaque = null;
var pool_lock: exec.SignalSemaphore = .{};

pub fn initPool() bool {
    sys.InitSemaphore(&pool_lock);
    // Puddles of 64 KiB; a block of 16 KiB or more is memory of its own.
    pool = sys.CreatePool(exec.MEMF_ANY, 64 * 1024, 16 * 1024);
    return pool != null;
}

pub fn deletePool() void {
    if (pool) |p| sys.DeletePool(p);
    pool = null;
}

/// `size` bytes from the pool, not cleared.
pub fn alloc(size: usize) ?[*]u8 {
    sys.ObtainSemaphore(&pool_lock);
    defer sys.ReleaseSemaphore(&pool_lock);
    return @ptrCast(sys.AllocPooled(pool, size));
}

/// What `alloc` gave, with its size.
pub fn free(block: [*]u8, size: usize) void {
    sys.ObtainSemaphore(&pool_lock);
    defer sys.ReleaseSemaphore(&pool_lock);
    sys.FreePooled(pool, block, size);
}

/// The calling task.
pub fn me() *exec.Task {
    return sys.FindTask(null).?;
}

/// The system counter, in nanoseconds.
pub fn nowNanos() u64 {
    const t = counter();
    return t.count / t.rate * 1_000_000_000 + (t.count % t.rate) * 1_000_000_000 / t.rate;
}

/// The system counter and its rate (CNTVCT_EL0, CNTFRQ_EL0).
pub fn counter() struct { count: u64, rate: u64 } {
    const count = asm volatile ("isb\n mrs %[c], cntvct_el0"
        : [c] "=r" (-> u64),
    );
    const rate = asm volatile ("mrs %[r], cntfrq_el0"
        : [r] "=r" (-> u64),
    );
    return .{ .count = count, .rate = @max(rate, 1) };
}

/// A line in the system log, for the layer's own debugging.
pub fn log(comptime format: []const u8, args: anytype) void {
    var line: [200]u8 = undefined;
    const text = @import("std").fmt.bufPrintZ(&line, "\x013poweros-c: " ++ format ++ "\n", args) catch return;
    putLine(text);
}

/// A line to the raw port and the system log, whole: RawPutFmt's, which
/// another core's line does not cut into (RawPutChar's does, a character
/// at a time).
pub fn putLine(text: [:0]const u8) void {
    sdk.exec.kprintf(sys, "%s", .{text.ptr});
}
