// SPDX-License-Identifier: MIT
//! musl's system calls: `__poweros_syscall(n, a, b, c, d, e, f)`, with
//! Linux's numbers for AArch64 and its arguments, answering what Linux
//! would - a result, or an errno below 0. What PowerOS has no call for
//! answers ENOSYS, and the system log says which (a warning, once each):
//! where a port comes to a call the layer does not have yet.
//!
//! The calls by what they are about:
//!
//! - files and directories: `files.zig`, the names made dos's
//!   (`paths.zig`), a name relative to a directory's descriptor looked
//!   up from it (`inDir`);
//! - memory: `memory.zig`;
//! - signals: `signals.zig`;
//! - time: the system counter (CLOCK_MONOTONIC) and dos's date
//!   (CLOCK_REALTIME, as dos keeps it - local time, taken for UTC);
//!   sleeping is dos's Delay, in fiftieths of a second;
//! - the process: its pid is its task's number, uid and gid 0, the
//!   machine's name `uname`'s.

const std = @import("std");
const sdk = @import("sdk");
const rt = @import("poweros.zig");
const files = @import("files.zig");
const paths = @import("paths.zig");
const memory = @import("memory.zig");
const signals = @import("signals.zig");
const start = @import("start.zig");
const errno = @import("errno.zig");
const futex = @import("futex.zig");
const thread = @import("thread.zig");
const process = @import("process.zig");
const sockets = @import("sockets.zig");
const eventfd = @import("events.zig");
const unix = @import("unix.zig");
const epoll = @import("epoll.zig");
const dos = sdk.dos;
const E = errno.E;
const S = std.os.linux.syscalls.Arm64;

fn nr(comptime s: S) usize {
    return @intFromEnum(s);
}

/// Whether every call is written to the system log, with its arguments
/// and its answer: the variable CTRACE set when the program starts
/// (`Set CTRACE 1`).
var tracing = false;

/// How many cores a program is told it has (sched_getaffinity, which
/// sysconf's counts and Rust's available_parallelism read): the variable
/// CCPUS, set when the program starts, when it is fewer than there are -
/// the pools a program sizes by the count (Ladybird's: style and layout,
/// the garbage collector's, the compositor's, FFmpeg's) start fewer
/// threads, each a stack of RAM. exec still runs them on every core.
var cpus_told: usize = 0;

pub fn initTrace() void {
    var value: [12]u8 = @splat(0);
    tracing = rt.dos.GetVar("CTRACE", &value, value.len, 0) >= 0;
    @memset(&value, 0);
    if (rt.dos.GetVar("CSLOW", &value, value.len, 0) >= 0) {
        const text = std.mem.sliceTo(&value, 0);
        const ms = std.fmt.parseInt(u64, text, 10) catch 500;
        slow_ns = @max(ms, 1) * 1_000_000;
    }
    @memset(&value, 0);
    if (rt.dos.GetVar("CCPUS", &value, value.len, 0) >= 0)
        cpus_told = std.fmt.parseInt(usize, std.mem.sliceTo(&value, 0), 10) catch 0;
    @memset(&value, 0);
    if (rt.dos.GetVar("CMEM", &value, value.len, 0) >= 0) {
        const every = std.fmt.parseInt(u64, std.mem.sliceTo(&value, 0), 10) catch 0;
        report_every_ns = every * 1_000_000_000;
    }
}

/// CMEM's seconds, as nanoseconds: the program's memory report written
/// that often, by whichever thread calls first once the time is up
/// (memory.zig's report). 0: at its end and on Ctrl-E only.
var report_every_ns: u64 = 0;
var report_last_ns: u64 = 0;

fn reportIfDue() void {
    const now = rt.nowNanos();
    const last = @atomicLoad(u64, &report_last_ns, .monotonic);
    if (now -% last < report_every_ns) return;
    if (@cmpxchgStrong(u64, &report_last_ns, last, now, .acq_rel, .monotonic) != null) return;
    if (last != 0) @import("memory.zig").report();
}

/// What the program waits for and what it calls most: the variable CSLOW
/// set when the program starts (`SetEnv CSLOW 500`, in milliseconds). A
/// call that takes that long is written to the system log when it comes
/// back - which thread, the call, its arguments, how long, and for a poll
/// the descriptors it waited on - and every `count_window_ns` the calls
/// made most often in the program since are.
var slow_ns: u64 = 0;
const count_window_ns: u64 = 10_000_000_000;
var call_counts: [512]u32 = @splat(0);
var window_start: u64 = 0;

fn slowCall(n: usize, a: usize, b: usize, c: usize, d: usize, e: usize, f: usize) isize {
    if (n < call_counts.len) _ = @atomicRmw(u32, &call_counts[n], .Add, 1, .monotonic);
    const began = rt.nowNanos();
    const r = dispatch(n, a, b, c, d, e, f);
    const now = rt.nowNanos();
    if (now - began >= slow_ns) saySlow(n, a, b, c, d, r, (now - began) / 1_000_000);
    countWindow(now);
    return r;
}

fn saySlow(n: usize, a: usize, b: usize, c: usize, d: usize, r: isize, ms: u64) void {
    var waited: [120]u8 = undefined;
    var at: usize = 0;
    if (n == nr(.ppoll) and a != 0) {
        const fds: [*]const Pollfd = @ptrFromInt(a);
        for (fds[0..@min(b, 6)]) |p| {
            const kind: []const u8 = if (files.get(p.fd)) |o| (if (files.isPipe(o)) "pipe" else @tagName(o.kind)) else "none";
            const piece = std.fmt.bufPrint(waited[at..], " {d}:{s}:{x}/{x}", .{ p.fd, kind, @as(u16, @bitCast(p.events)), @as(u16, @bitCast(p.revents)) }) catch break;
            at += piece.len;
        }
    } else if (n == nr(.read) or n == nr(.recvfrom) or n == nr(.recvmsg) or n == nr(.accept) or n == nr(.accept4)) {
        const kind: []const u8 = if (files.get(fd(a))) |o| (if (files.isPipe(o)) "pipe" else @tagName(o.kind)) else "none";
        const piece = std.fmt.bufPrint(waited[at..], " {d}:{s}", .{ a, kind }) catch "";
        at += piece.len;
    }
    const task = rt.me();
    var line: [320]u8 = undefined;
    const text = std.fmt.bufPrintZ(&line, "\x013poweros-c: slow: {s} ({d}): {d}({x}, {x}, {x}, {x}) = {d} after {d} ms{s}\n", .{ task.name(), task.id, n, a, b, c, d, r, ms, waited[0..at] }) catch return;
    rt.putLine(text);
}

fn countWindow(now: u64) void {
    const since = @atomicLoad(u64, &window_start, .monotonic);
    if (since == 0) {
        _ = @cmpxchgStrong(u64, &window_start, 0, now, .monotonic, .monotonic);
        return;
    }
    if (now -% since < count_window_ns) return;
    if (@cmpxchgStrong(u64, &window_start, since, now, .monotonic, .monotonic) != null) return;
    var taken: [call_counts.len]u32 = undefined;
    var total: u64 = 0;
    for (&call_counts, &taken) |*count, *into| {
        into.* = @atomicRmw(u32, count, .Xchg, 0, .monotonic);
        total += into.*;
    }
    var most: [160]u8 = undefined;
    var at: usize = 0;
    for (0..6) |_| {
        var best: usize = 0;
        for (taken, 0..) |count, i| if (count > taken[best]) {
            best = i;
        };
        if (taken[best] == 0) break;
        const piece = std.fmt.bufPrint(most[at..], " {d}x{d}", .{ best, taken[best] }) catch break;
        at += piece.len;
        taken[best] = 0;
    }
    const task = rt.me();
    var line: [320]u8 = undefined;
    const text = std.fmt.bufPrintZ(&line, "\x013poweros-c: calls: {s} ({d}): {d} in {d} ms:{s}\n", .{ task.name(), task.id, total, (now -% since) / 1_000_000, most[0..at] }) catch return;
    rt.putLine(text);
}

export fn __poweros_syscall(n: usize, a: usize, b: usize, c: usize, d: usize, e: usize, f: usize) callconv(.c) isize {
    // A thread's exit asked the program to end: the main task leaves.
    thread.leaveIfAsked();
    // A signal another program sent, which has a handler.
    signals.deliverFromElsewhere();
    if (report_every_ns != 0) reportIfDue();
    if (!tracing) return if (slow_ns != 0) slowCall(n, a, b, c, d, e, f) else dispatch(n, a, b, c, d, e, f);
    const r = dispatch(n, a, b, c, d, e, f);
    var line: [320]u8 = undefined;
    const text = std.fmt.bufPrintZ(&line, "\x013poweros-c: {d}: {d}({x}, {x}, {x}, {x}) = {d}{s}{s}\n", .{ rt.me().id, n, a, b, c, d, r, if (tracedPath(n, a, b) != null) " " else "", tracedPath(n, a, b) orelse "" }) catch return r;
    rt.putLine(text);
    return r;
}

/// The name a call is about, for the trace: what it opened, looked at or
/// could not find. The `*at` calls name it second, after the directory.
fn tracedPath(n: usize, a: usize, b: usize) ?[]const u8 {
    const at: usize = switch (n) {
        nr(.openat), nr(.fstatat64), nr(.faccessat), nr(.faccessat2), nr(.readlinkat), nr(.mkdirat), nr(.unlinkat), nr(.statx) => b,
        nr(.chdir) => a,
        else => return null,
    };
    if (at == 0) return null;
    const name: [*:0]const u8 = @ptrFromInt(at);
    const all = std.mem.span(name);
    return all[0..@min(all.len, 160)];
}

fn dispatch(n: usize, a: usize, b: usize, c: usize, d: usize, e: usize, f: usize) isize {
    return switch (n) {
        // Files.
        nr(.read) => files.read(fd(a), @ptrFromInt(b), c),
        nr(.write) => files.write(fd(a), @ptrFromInt(b), c),
        nr(.readv) => files.readv(fd(a), @ptrFromInt(b), c),
        nr(.writev) => files.writev(fd(a), @ptrFromInt(b), c),
        nr(.pread64) => files.pread(fd(a), @ptrFromInt(b), c, @bitCast(d), false),
        nr(.pwrite64) => files.pread(fd(a), @ptrFromInt(b), c, @bitCast(d), true),
        // A 64-bit position is the low word whole (the kernel's pos_from_hilo).
        nr(.preadv), nr(.preadv2) => vectorAt(fd(a), @ptrFromInt(b), c, @bitCast(d), false),
        nr(.pwritev), nr(.pwritev2) => vectorAt(fd(a), @ptrFromInt(b), c, @bitCast(d), true),
        nr(.openat) => openat(fd(a), @ptrFromInt(b), c),
        nr(.close) => files.close(fd(a)),
        nr(.lseek) => files.lseek(fd(a), @bitCast(b), c),
        nr(.fstat) => files.fstat(fd(a), @ptrFromInt(b)),
        nr(.fstatat64) => fstatat(fd(a), @ptrFromInt(b), @ptrFromInt(c), d),
        nr(.getdents64) => files.getdents64(fd(a), @ptrFromInt(b), c),
        nr(.dup) => files.dup(fd(a), 0, false),
        nr(.dup3) => files.dup3(fd(a), fd(b), c),
        nr(.fcntl) => files.fcntl(fd(a), b, c),
        nr(.flock) => @import("flock.zig").flock(fd(a), b),
        nr(.ioctl) => ioctl(fd(a), b, c),
        nr(.ftruncate) => files.ftruncate(fd(a), @bitCast(b)),
        nr(.fsync), nr(.fdatasync) => files.fsync(fd(a)),
        nr(.sync) => 0,
        nr(.getcwd) => getcwd(@ptrFromInt(a), b),
        nr(.chdir) => chdir(@ptrFromInt(a)),
        nr(.fchdir) => fchdir(fd(a)),
        nr(.mkdirat) => mkdirat(fd(a), @ptrFromInt(b)),
        nr(.unlinkat) => unlinkat(fd(a), @ptrFromInt(b), c),
        nr(.renameat) => renameat(fd(a), @ptrFromInt(b), fd(c), @ptrFromInt(d)),
        nr(.renameat2) => if (e != 0) -E.INVAL else renameat(fd(a), @ptrFromInt(b), fd(c), @ptrFromInt(d)),
        nr(.faccessat), nr(.faccessat2) => faccessat(fd(a), @ptrFromInt(b), c),
        nr(.readlinkat) => readlinkat(@ptrFromInt(b), @ptrFromInt(c), d),
        // dos has no hard links: EPERM, as a Linux file system without them answers (fontconfig then locks
        // with mkdir).
        nr(.linkat) => -E.PERM,
        // Advice on how a file will be read: dos has nothing it would tune.
        nr(.fadvise64) => if (files.get(fd(a)) == null) -E.BADF else 0,
        nr(.statfs) => statfs(@ptrFromInt(b)),
        nr(.fstatfs) => if (files.get(fd(a)) == null) -E.BADF else statfs(@ptrFromInt(b)),
        nr(.fchmod), nr(.fchmodat), nr(.fchownat), nr(.fchown), nr(.utimensat) => 0,
        nr(.umask) => umask(a),
        // No descriptors may come with no array (poll(NULL, 0, ms): a sleep).
        nr(.ppoll) => if (a == 0) (if (b == 0) ppoll(@ptrCast(&no_pollfds), 0, @ptrFromInt(c)) else -E.FAULT) else ppoll(@ptrFromInt(a), b, @ptrFromInt(c)),
        nr(.pselect6) => pselect(@intCast(@min(a, files.max_fds)), @ptrFromInt(b), @ptrFromInt(c), @ptrFromInt(d), @ptrFromInt(e)),

        // Sockets.
        nr(.socket) => if (a == unix.AF_UNIX) unix.socket(b) else sockets.socket(a, b, c),
        nr(.socketpair) => if (a == unix.AF_UNIX) unix.socketpair(b, @ptrFromInt(d)) else sockets.socketpair(a, b, @ptrFromInt(d)),
        nr(.bind) => if (unixOf(a)) |_| unix.bind(fd(a), @ptrFromInt(b), c) else sockets.bind(fd(a), @ptrFromInt(b), c),
        nr(.connect) => if (unixOf(a)) |_| unix.connect(fd(a), @ptrFromInt(b), c) else sockets.connect(fd(a), @ptrFromInt(b), c),
        nr(.listen) => if (unixOf(a)) |_| unix.listen(fd(a), b) else sockets.listen(fd(a), b),
        nr(.accept) => if (unixOf(a)) |_| unix.accept(fd(a), @ptrFromInt(b), @ptrFromInt(c), 0) else sockets.accept(fd(a), @ptrFromInt(b), @ptrFromInt(c), 0),
        nr(.accept4) => if (unixOf(a)) |_| unix.accept(fd(a), @ptrFromInt(b), @ptrFromInt(c), d) else sockets.accept(fd(a), @ptrFromInt(b), @ptrFromInt(c), d),
        nr(.sendto) => if (unixOf(a)) |o| unix.sendto(o, @ptrFromInt(b), c, d) else sockets.sendto(fd(a), @ptrFromInt(b), c, d, @ptrFromInt(e), f),
        nr(.recvfrom) => if (unixOf(a)) |o| unix.recvfrom(o, @ptrFromInt(b), c, d, @ptrFromInt(f)) else sockets.recvfrom(fd(a), @ptrFromInt(b), c, d, @ptrFromInt(e), @ptrFromInt(f)),
        nr(.sendmsg) => if (unixOf(a)) |o| unix.sendmsg(o, @ptrFromInt(b), c) else sockets.sendmsg(fd(a), @ptrFromInt(b), c),
        nr(.recvmsg) => if (unixOf(a)) |o| unix.recvmsg(o, @ptrFromInt(b), c) else sockets.recvmsg(fd(a), @ptrFromInt(b), c),
        nr(.shutdown) => if (unixOf(a)) |_| unix.shutdown(fd(a), b) else sockets.shutdown(fd(a), b),
        nr(.getsockname) => if (unixOf(a)) |_| unix.sockName(fd(a), @ptrFromInt(b), @ptrFromInt(c), false) else sockets.sockName(fd(a), @ptrFromInt(b), @ptrFromInt(c), false),
        nr(.getpeername) => if (unixOf(a)) |_| unix.sockName(fd(a), @ptrFromInt(b), @ptrFromInt(c), true) else sockets.sockName(fd(a), @ptrFromInt(b), @ptrFromInt(c), true),
        nr(.setsockopt) => if (unixOf(a)) |o| unix.setsockopt(o, b, c, @ptrFromInt(d), e) else sockets.setsockopt(fd(a), b, c, @ptrFromInt(d), e),
        nr(.getsockopt) => if (unixOf(a)) |o| unix.getsockopt(o, b, c, @ptrFromInt(d), @ptrFromInt(e)) else sockets.getsockopt(fd(a), b, c, @ptrFromInt(d), @ptrFromInt(e)),

        // Memory.
        nr(.brk) => 0,
        nr(.mmap) => memory.mmap(a, b, c, d, fd(e), @bitCast(f)),
        nr(.munmap) => memory.munmap(a, b),
        nr(.mremap) => memory.mremap(a, b, c, d),
        nr(.madvise) => memory.madvise(a, b, c),
        nr(.mprotect) => memory.mprotect(a, b, c),
        nr(.msync), nr(.mlock), nr(.munlock), nr(.membarrier) => 0,

        // The process.
        nr(.exit) => exit(false, @truncate(@as(isize, @bitCast(a)))),
        nr(.exit_group) => exit(true, @truncate(@as(isize, @bitCast(a)))),
        nr(.set_tid_address) => blk: {
            thread.setTidAddress(@ptrFromInt(a));
            break :blk rt.me().id;
        },
        nr(.gettid) => rt.me().id,
        nr(.getpid) => rt.main_task.id,
        nr(.getppid) => 1,
        nr(.getuid), nr(.geteuid), nr(.getgid), nr(.getegid) => 0,
        nr(.setuid), nr(.setgid), nr(.setreuid), nr(.setregid), nr(.setresuid), nr(.setresgid) => if (a == 0) 0 else -E.PERM,
        nr(.getresuid), nr(.getresgid) => blk: {
            inline for (.{ a, b, c }) |p| @as(*u32, @ptrFromInt(p)).* = 0;
            break :blk 0;
        },
        nr(.getpgid), nr(.getsid) => rt.main_task.id,
        nr(.setpgid), nr(.setsid) => -E.PERM,
        nr(.uname) => uname(@ptrFromInt(a)),
        nr(.prlimit64) => prlimit(b, c, @ptrFromInt(d)),
        nr(.getrlimit) => prlimit(a, 0, @ptrFromInt(b)),
        nr(.setrlimit) => 0,
        nr(.getrusage) => blk: {
            @memset(@as([*]u8, @ptrFromInt(b))[0..144], 0);
            break :blk 0;
        },
        nr(.sysinfo) => sysinfo(@ptrFromInt(a)),
        nr(.getpriority) => 20,
        nr(.setpriority), nr(.prctl) => 0,
        nr(.sched_getaffinity) => affinity(b, @ptrFromInt(c)),
        nr(.sched_yield) => 0,
        nr(.getrandom) => getrandom(@ptrFromInt(a), b),
        nr(.wait4) => process.wait4(@as(i32, @truncate(@as(isize, @bitCast(a)))), @ptrFromInt(b), c),
        nr(.waitid) => -E.NOSYS,
        nr(.execve) => process.execve(@ptrFromInt(a), @ptrFromInt(b), @ptrFromInt(c)),
        nr(.pipe2) => files.pipe2(@ptrFromInt(a), b),
        nr(.eventfd2) => eventfd.eventfd2(a, b),
        nr(.epoll_create1) => epoll.create1(a),
        nr(.epoll_ctl) => epoll.ctl(fd(a), b, fd(c), @ptrFromInt(d)),
        nr(.epoll_pwait) => epoll.pwait(fd(a), @ptrFromInt(b), c, @as(i32, @truncate(@as(isize, @bitCast(d)))), pollWith),
        nr(.epoll_pwait2) => epoll.pwait2(fd(a), @ptrFromInt(b), c, @ptrFromInt(d), pollWith),
        nr(.memfd_create) => @import("memfd.zig").create(@ptrFromInt(a), b),
        nr(.clone), nr(.clone3) => -E.NOSYS,

        // Signals.
        nr(.rt_sigaction) => signals.sigaction(a, @ptrFromInt(b), @ptrFromInt(c)),
        nr(.rt_sigprocmask) => signals.sigprocmask(a, b, c),
        nr(.rt_sigpending) => signals.pendingSet(@ptrFromInt(a)),
        nr(.tkill) => if (a == rt.me().id) signals.raise(b) else -E.SRCH,
        nr(.tgkill) => if (b == rt.me().id) signals.raise(c) else -E.SRCH,
        nr(.kill) => kill(@as(i32, @truncate(@as(isize, @bitCast(a)))), b),
        nr(.sigaltstack), nr(.set_robust_list) => 0,
        nr(.rt_sigsuspend) => -E.INTR,
        nr(.rt_sigtimedwait) => -E.AGAIN,

        // Time.
        nr(.clock_gettime) => clockGettime(a, @ptrFromInt(b)),
        nr(.clock_getres) => clockGetres(@ptrFromInt(b)),
        nr(.nanosleep) => sleep(0, 0, @ptrFromInt(a)),
        nr(.clock_nanosleep) => sleep(a, b, @ptrFromInt(c)),

        nr(.futex) => futex.call(a, b, c, d, e, f),

        else => notHad(n),
    };
}

/// kill: the program itself, or a command it started (process.zig). Of
/// any other program's - a pid is its main task's number - only whether
/// it is there (signal 0, as a process that watches its parent asks); a
/// signal it is not sent (EPERM).
fn kill(pid: isize, sig: usize) isize {
    if (pid == 0 or pid == rt.main_task.id) return signals.raise(sig);
    if (process.kill(pid, sig)) return 0;
    if (pid <= 0 or pid > std.math.maxInt(u32)) return -E.SRCH;
    if (!taskExists(@intCast(pid))) return -E.SRCH;
    return if (sig == 0) 0 else -E.PERM;
}

/// Whether a task has the number `id`. FindTaskById looks at the cores'
/// lists one after another, and may miss a task that moves between them
/// just then: asked again before the task is taken for gone - a watcher
/// that misses its parent once would end.
fn taskExists(id: u32) bool {
    for (0..4) |try_number| {
        if (rt.sys.FindTaskById(id) != null) return true;
        if (try_number < 3) futex.sleep(200);
    }
    return false;
}

/// preadv, pwritev and their 2s (whose flags - RWF_NOAPPEND, RWF_HIPRI
/// and the rest - change nothing here): each buffer in turn at the
/// position, or at the file's own for -1, until one comes short.
fn vectorAt(f: isize, iov: [*]const files.Iovec, count: usize, offset: i64, writing: bool) isize {
    var done: isize = 0;
    for (iov[0..count]) |v| {
        if (v.len == 0) continue;
        const r = if (offset == -1)
            (if (writing) files.write(f, v.base, v.len) else files.read(f, v.base, v.len))
        else
            files.pread(f, v.base, v.len, offset + done, writing);
        if (r < 0) return if (done > 0) done else r;
        done += r;
        if (@as(usize, @intCast(r)) < v.len) break;
    }
    return done;
}

/// `x`'s open file when it is an AF_UNIX socket's.
fn unixOf(x: usize) ?*files.Open {
    const o = files.get(fd(x)) orelse return null;
    return if (o.kind == .unix) o else null;
}

fn fd(x: usize) isize {
    // An int in a register: its upper half is no one's.
    return @as(i32, @truncate(@as(isize, @bitCast(x))));
}

var warned: [512 / 8]u8 = @splat(0);

fn notHad(n: usize) isize {
    if (n < 512 and warned[n / 8] & (@as(u8, 1) << @intCast(n % 8)) == 0) {
        warned[n / 8] |= @as(u8, 1) << @intCast(n % 8);
        var line: [64]u8 = undefined;
        const text = std.fmt.bufPrint(&line, "\x012poweros-c: system call {d} is not had\n", .{n}) catch return -E.NOSYS;
        for (text) |ch| rt.sys.RawPutChar(ch);
    }
    return -E.NOSYS;
}

/// SYS_exit ends the calling thread, SYS_exit_group the program; on the
/// main task both end the program (musl ends a program by exit_group, and
/// the main thread only by it).
fn exit(group: bool, code: i32) isize {
    if (rt.me() == rt.main_task) start.__poweros_exit(code);
    if (group) thread.exitElsewhere(code) else thread.exitThread();
    rt.sys.AlertAt(sdk.exec.alerts.AT_DeadEnd | sdk.exec.alerts.AN_ProgramPanic, @intFromPtr(&exit), "a C program's exit was called from a task the layer did not start");
    unreachable;
}

/// `f(name)` for a name relative to `dirfd`'s directory: dos's current
/// directory made that one's while it runs.
fn inDir(dirfd: isize, path: [*:0]const u8, comptime f: anytype, args: anytype) isize {
    var buf: paths.Buffer = undefined;
    const name = paths.toDos(path, &buf) orelse return -E.NAMETOOLONG;
    const relative = path[0] != '/' and std.mem.indexOfScalar(u8, std.mem.span(path), ':') == null;
    switch (files.dirLock(if (relative) dirfd else files.AT_FDCWD)) {
        .cwd => return @call(.auto, f, .{name} ++ args),
        .lock => |lock| {
            const was = rt.dos.CurrentDir(lock);
            defer _ = rt.dos.CurrentDir(was);
            return @call(.auto, f, .{name} ++ args);
        },
        .err => |e| return e,
    }
}

fn openat(dirfd: isize, path: [*:0]const u8, flags: usize) isize {
    // The devices of /dev that are the layer's own, or the process's
    // streams; the rest of /dev's names are dos's (paths.zig).
    const name = std.mem.span(path);
    if (std.mem.eql(u8, name, "/dev/urandom") or std.mem.eql(u8, name, "/dev/random")) return files.openDevice(.random, flags);
    if (std.mem.eql(u8, name, "/dev/zero")) return files.openDevice(.zero, flags);
    if (std.mem.eql(u8, name, "/dev/stdin")) return files.dup(0, 0, flags & files.O_CLOEXEC != 0);
    if (std.mem.eql(u8, name, "/dev/stdout")) return files.dup(1, 0, flags & files.O_CLOEXEC != 0);
    if (std.mem.eql(u8, name, "/dev/stderr")) return files.dup(2, 0, flags & files.O_CLOEXEC != 0);
    if (std.mem.eql(u8, name, "/proc/self/status")) return procStatus(flags);
    return inDir(dirfd, path, files.openName, .{flags});
}

/// /proc/self/status, Linux's account of the process, as a file of its
/// own to read (a memfd written once): what a program reads in it - its
/// name, pid, user, whether it is traced (TracerPid, which LibCore's
/// is_being_debugged reads), how many threads it runs - as Linux would
/// write it. No one traces a program here, and every one is root's.
fn procStatus(flags: usize) isize {
    var program: [256]u8 = undefined;
    const name = if (rt.dos.GetProgramName(&program, program.len)) std.mem.span(rt.dos.FilePart(@ptrCast(&program))) else "";
    var text: [512]u8 = undefined;
    const pid = rt.main_task.id;
    const status = std.fmt.bufPrint(&text, "Name:\t{s}\nUmask:\t0022\nState:\tR (running)\nTgid:\t{d}\nPid:\t{d}\nPPid:\t1\nTracerPid:\t0\nUid:\t0\t0\t0\t0\nGid:\t0\t0\t0\t0\nThreads:\t{d}\n", .{ name, pid, pid, thread.threadCount() }) catch return -E.NOMEM;
    const memfd = @import("memfd.zig");
    const desc = memfd.create(null, if (flags & files.O_CLOEXEC != 0) memfd.MFD_CLOEXEC else 0);
    if (desc < 0) return desc;
    const written = memfd.pwrite(files.get(desc).?.shm.?, status.ptr, status.len, 0);
    if (written < 0) {
        _ = files.close(desc);
        return written;
    }
    return desc;
}

const AT_EMPTY_PATH = 0x1000;

fn fstatat(dirfd: isize, path: [*:0]const u8, st: *files.Kstat, flags: usize) isize {
    if (path[0] == 0) {
        if (flags & AT_EMPTY_PATH != 0) return files.fstat(dirfd, st);
        return -E.NOENT;
    }
    return inDir(dirfd, path, files.statName, .{st});
}

const TIOCGWINSZ = 0x5413;
const TCGETS = 0x5401;
const TCSETS = 0x5402;
const TCSETSW = 0x5403;
const TCSETSF = 0x5404;
const FIONREAD = 0x541B;
const FIONBIO = 0x5421;

fn ioctl(desc: isize, request: usize, arg: usize) isize {
    const o = files.get(desc) orelse return -E.BADF;
    const tty = o.kind == .stream and o.fh != null and rt.dos.IsInteractive(o.fh);
    switch (request) {
        TIOCGWINSZ => {
            if (!tty) return -E.NOTTY;
            const ws: *[4]u16 = @ptrFromInt(arg);
            ws.* = .{ 24, 80, 0, 0 };
            return 0;
        },
        TCGETS => {
            if (!tty) return -E.NOTTY;
            // A termios of a line-edited console: ICANON and ECHO, ICRNL
            // and OPOST|ONLCR, 8 bits.
            const t: [*]u8 = @ptrFromInt(arg);
            @memset(t[0..60], 0);
            const flags: *[4]u32 = @ptrCast(@alignCast(t));
            flags.* = .{ 0o400, 0o5, 0o60 | 0o200, 0o2 | 0o10 | 0o20 | 0o40 | 0o1000 | 0o100000 };
            return 0;
        },
        TCSETS, TCSETSW, TCSETSF => return if (tty) 0 else -E.NOTTY,
        FIONREAD => {
            if (o.kind == .socket) return sockets.pending(o, @ptrFromInt(arg));
            if (o.kind == .unix) {
                @as(*c_int, @ptrFromInt(arg)).* = @intCast(@min(unix.pending(o), std.math.maxInt(c_int)));
                return 0;
            }
            @as(*c_int, @ptrFromInt(arg)).* = 0;
            return 0;
        },
        FIONBIO => {
            if (@as(*const c_int, @ptrFromInt(arg)).* != 0) o.flags |= files.O_NONBLOCK else o.flags &= ~@as(u32, files.O_NONBLOCK);
            return 0;
        },
        else => return -E.NOTTY,
    }
}

fn getcwd(buf: [*]u8, size: usize) isize {
    var name: [paths.max + 1]u8 = undefined;
    if (!rt.dos.GetCurrentDirName(&name, name.len)) return -errno.fromDos(rt.dos.IoErr());
    const dos_name = std.mem.sliceTo(&name, 0);
    if (size == 0) return -E.RANGE;
    const len = paths.toPosix(dos_name, buf[0 .. size - 1]) orelse return -E.RANGE;
    buf[len] = 0;
    return @intCast(len + 1);
}

/// readlink: dos has no symbolic links, so every name is none (EINVAL) -
/// but /proc/self/exe, Linux's link to the program's own file, which a
/// program reads to find what was installed beside it: where it was
/// loaded from, as POSIX writes it (`/Work/c/ladybird/bin/ladybird-hub`).
fn readlinkat(path: [*:0]const u8, buf: [*]u8, size: usize) isize {
    if (!std.mem.eql(u8, std.mem.span(path), "/proc/self/exe")) return -E.INVAL;
    var name: [paths.max + 1]u8 = undefined;
    var program: [256]u8 = undefined;
    const dir = rt.dos.GetProgramDir() orelse return -E.NOENT;
    if (!rt.dos.NameFromLock(dir, &name, name.len) or !rt.dos.GetProgramName(&program, program.len)) return -E.NOENT;
    if (!rt.dos.AddPart(@ptrCast(&name), rt.dos.FilePart(@ptrCast(&program)), name.len)) return -E.NAMETOOLONG;
    var posix: [paths.max + 1]u8 = undefined;
    const len = paths.toPosix(std.mem.sliceTo(&name, 0), &posix) orelse return -E.NAMETOOLONG;
    const n = @min(len, size);
    @memcpy(buf[0..n], posix[0..n]);
    return @intCast(n);
}

/// struct statfs as AArch64's Linux has it.
const Statfs = extern struct {
    type: u64,
    bsize: u64,
    blocks: u64 = 0,
    bfree: u64 = 0,
    bavail: u64 = 0,
    files: u64 = 0,
    ffree: u64 = 0,
    fsid: u64 = 0,
    namelen: u64,
    frsize: u64,
    flags: u64 = 0,
    spare: [4]u64 = @splat(0),
};

/// statfs and fstatfs: a local file system of its own type ("POSF"),
/// blocks of 4 KiB, names of up to 107 bytes - what a program asks it
/// for (fontconfig: whether its cache is on a remote one). How much room
/// is left is not told.
fn statfs(out: *Statfs) isize {
    out.* = .{ .type = 0x504F_5346, .bsize = 4096, .namelen = 107, .frsize = 4096 };
    return 0;
}

fn chdirName(name: [*:0]const u8) isize {
    const lock = rt.dos.Lock(name, dos.SHARED_LOCK) orelse return -errno.fromDos(rt.dos.IoErr());
    var fib: dos.FileInfoBlock = .{};
    if (!rt.dos.Examine(lock, &fib) or !dos.isDirectory(fib.dir_entry_type)) {
        rt.dos.UnLock(lock);
        return -E.NOTDIR;
    }
    paths.setCurrentDir(lock);
    return 0;
}

fn chdir(path: [*:0]const u8) isize {
    var buf: paths.Buffer = undefined;
    const name = paths.toDos(path, &buf) orelse return -E.NAMETOOLONG;
    return chdirName(name);
}

fn fchdir(desc: isize) isize {
    switch (files.dirLock(desc)) {
        .lock => |lock| {
            paths.setCurrentDir(rt.dos.DupLock(lock) orelse return -errno.fromDos(rt.dos.IoErr()));
            return 0;
        },
        .cwd => return -E.BADF,
        .err => |e| return e,
    }
}

/// mkdir: EEXIST for what is there already, as POSIX has it - dos's
/// CreateDir says otherwise of a volume or an assign (`/tmp` is `T:`,
/// which has no name of its own to make), and a program making the
/// directories of a path takes EEXIST for what it finds made.
fn mkdirName(name: [*:0]const u8) isize {
    const lock = rt.dos.CreateDir(name) orelse {
        const err = rt.dos.IoErr();
        if (rt.dos.Lock(name, dos.SHARED_LOCK)) |there| {
            rt.dos.UnLock(there);
            return -E.EXIST;
        }
        return -errno.fromDos(err);
    };
    rt.dos.UnLock(lock);
    return 0;
}

fn mkdirat(dirfd: isize, path: [*:0]const u8) isize {
    return inDir(dirfd, path, mkdirName, .{});
}

/// What `name` is: a directory or not, or an errno.
fn isDir(name: [*:0]const u8) union(enum) { yes, no, err: isize } {
    const lock = rt.dos.Lock(name, dos.SHARED_LOCK) orelse return .{ .err = -errno.fromDos(rt.dos.IoErr()) };
    defer rt.dos.UnLock(lock);
    var fib: dos.FileInfoBlock = .{};
    if (!rt.dos.Examine(lock, &fib)) return .{ .err = -errno.fromDos(rt.dos.IoErr()) };
    return if (dos.isDirectory(fib.dir_entry_type)) .yes else .no;
}

const AT_REMOVEDIR = 0x200;

fn unlinkName(name: [*:0]const u8, flags: usize) isize {
    switch (isDir(name)) {
        .yes => if (flags & AT_REMOVEDIR == 0) return -E.ISDIR,
        .no => if (flags & AT_REMOVEDIR != 0) return -E.NOTDIR,
        .err => |e| return e,
    }
    if (!rt.dos.DeleteFile(name)) return -errno.fromDos(rt.dos.IoErr());
    return 0;
}

fn unlinkat(dirfd: isize, path: [*:0]const u8, flags: usize) isize {
    return inDir(dirfd, path, unlinkName, .{flags});
}

fn renameat(old_dir: isize, old: [*:0]const u8, new_dir: isize, new: [*:0]const u8) isize {
    if (old_dir != new_dir and old_dir != files.AT_FDCWD and new_dir != files.AT_FDCWD) return -E.XDEV;
    var buf: paths.Buffer = undefined;
    const to = paths.toDos(new, &buf) orelse return -E.NAMETOOLONG;
    return inDir(if (old_dir != files.AT_FDCWD) old_dir else new_dir, old, renameName, .{to});
}

/// rename, as POSIX has it: a file already at the new name is replaced.
fn renameName(from: [*:0]const u8, to: [*:0]const u8) isize {
    if (rt.dos.Rename(from, to)) return 0;
    const code = rt.dos.IoErr();
    if (code != dos.ERROR_OBJECT_EXISTS) return -errno.fromDos(code);
    switch (isDir(to)) {
        .yes => return -E.ISDIR,
        .no => {},
        .err => |e| return e,
    }
    if (!rt.dos.DeleteFile(to)) return -errno.fromDos(rt.dos.IoErr());
    if (!rt.dos.Rename(from, to)) return -errno.fromDos(rt.dos.IoErr());
    return 0;
}

fn accessName(name: [*:0]const u8, mode: usize) isize {
    const lock = rt.dos.Lock(name, dos.SHARED_LOCK) orelse return -errno.fromDos(rt.dos.IoErr());
    defer rt.dos.UnLock(lock);
    var fib: dos.FileInfoBlock = .{};
    if (!rt.dos.Examine(lock, &fib)) return -errno.fromDos(rt.dos.IoErr());
    const p = fib.protection;
    if (mode & 4 != 0 and p & dos.FIBF_READ != 0) return -E.ACCES;
    if (mode & 2 != 0 and p & dos.FIBF_WRITE != 0) return -E.ACCES;
    if (mode & 1 != 0 and p & dos.FIBF_EXECUTE != 0 and !dos.isDirectory(fib.dir_entry_type)) return -E.ACCES;
    return 0;
}

fn faccessat(dirfd: isize, path: [*:0]const u8, mode: usize) isize {
    return inDir(dirfd, path, accessName, .{mode});
}

var mask: usize = 0o022;

fn umask(new: usize) isize {
    const old = mask;
    mask = new & 0o777;
    return @intCast(old);
}

const Pollfd = extern struct { fd: i32, events: i16, revents: i16 };
var no_pollfds: [1]Pollfd = undefined;
const POLLIN = 0x001;
const POLLPRI = 0x002;
const POLLOUT = 0x004;
const POLLNVAL = 0x020;

/// poll: files are always ready; a console's input when a key waits
/// (WaitForChar); a pipe's reading end when its channel holds bytes or
/// its writer is gone (WaitForChar too, which PIPE: answers at once);
/// sockets as the net task finds them (sockets.zig). With sockets and
/// nothing else, the net task waits for the whole timeout; with a console
/// not ready as well, they are looked at in turn, a fiftieth of a second
/// at a time. A pipe not ready wakes the poll as soon as a C program
/// writes to it or closes an end (files.zig's pipeChanged), and is looked
/// at a fiftieth of a second at a time for any other writer.
fn ppoll(fds: [*]Pollfd, count: usize, timeout: ?*const [2]i64) isize {
    return pollWith(fds, count, timeout, null);
}

/// ppoll, with `wake` an eventfd's open file of the layer's own besides
/// the descriptors: EINTR as soon as it is above nought - epoll's, which
/// epoll_ctl bumps, so that a wait looks at its list anew.
pub fn pollWith(fds: [*]Pollfd, count: usize, timeout: ?*const [2]i64, wake: ?*files.Open) isize {
    const deadline: ?u64 = if (timeout) |t| nowNanos() + @as(u64, @intCast(t[0])) * 1_000_000_000 + @as(u64, @intCast(t[1])) else null;
    // Every socket the net task may hold (sockets.zig sets its table to
    // a select's size).
    const max_sockets = sdk.bsdsocket.FD_SETSIZE;
    var items: [max_sockets]sockets.PollItem = undefined;
    var where: [max_sockets]usize = undefined;
    while (true) {
        @import("thread.zig").leaveIfAsked();
        // Before the counters are looked at: a change after it is seen.
        const gen = @atomicLoad(u32, &eventfd.gen, .acquire);
        const ugen = unix.gen();
        var ready: isize = 0;
        var waiter: ?*dos.FileHandle = null;
        // A pipe's reading end with nothing to read: looked at again.
        var pipe_waiting = false;
        var n_sockets: usize = 0;
        var n_events: usize = 0;
        var n_unix: usize = 0;
        for (fds[0..count], 0..) |*p, i| {
            p.revents = 0;
            if (p.fd < 0) continue;
            const o = files.get(p.fd) orelse {
                p.revents = POLLNVAL;
                ready += 1;
                continue;
            };
            if (o.kind == .socket) {
                if (n_sockets == max_sockets) return -E.INVAL;
                items[n_sockets] = .{ .sock = o.sock, .events = p.events & (POLLIN | POLLOUT | POLLPRI) };
                where[n_sockets] = i;
                n_sockets += 1;
                continue;
            }
            if (o.kind == .event) {
                p.revents = eventfd.ready(o, p.events);
                if (p.revents != 0) ready += 1;
                n_events += 1;
                continue;
            }
            if (o.kind == .unix) {
                p.revents = unix.ready(o, p.events);
                if (p.revents != 0) ready += 1;
                n_unix += 1;
                continue;
            }
            if (p.events & POLLOUT != 0) p.revents |= POLLOUT;
            if (p.events & POLLIN != 0) {
                if (o.kind == .stream and o.fh != null and rt.dos.IsInteractive(o.fh)) {
                    if (rt.dos.WaitForChar(o.fh, 0)) p.revents |= POLLIN else waiter = o.fh;
                } else if (files.isPipe(o)) {
                    if (rt.dos.WaitForChar(o.fh, 0)) p.revents |= POLLIN else pipe_waiting = true;
                } else {
                    p.revents |= POLLIN;
                }
            }
            if (p.revents != 0) ready += 1;
        }
        if (wake) |w| {
            if (eventfd.ready(w, POLLIN) != 0) return -E.INTR;
            n_events += 1;
        }
        const now = nowNanos();
        const left: ?u64 = if (deadline) |dl| (if (dl > now) dl - now else 0) else null;
        if (n_sockets > 0) {
            const slice: ?u64 = if (ready > 0) 0 else if (waiter != null or pipe_waiting) @min(left orelse 20_000_000, 20_000_000) else left;
            // A pipe waited on is told through the AF_UNIX registry, as
            // the sockets there are (files.zig's pipeChanged).
            const got = sockets.poll(items[0..n_sockets], slice, gen, if (n_unix > 0 or pipe_waiting) ugen else null);
            if (got < 0) return got;
            for (items[0..n_sockets], where[0..n_sockets]) |it, i| {
                fds[i].revents = it.revents;
                if (it.revents != 0) ready += 1;
            }
        }
        if (ready > 0) return ready;
        if (left) |l| if (l == 0) return 0;
        if (n_sockets > 0 and waiter == null) {
            if (left == null) continue;
            if (nowNanos() >= deadline.?) return 0;
            continue;
        }
        // AF_UNIX sockets, the eventfds beside them looked at again every
        // fiftieth of a second: until a socket of any program changes. A
        // pipe waits here too - its writer tells the registry - with the
        // fiftieth of a second kept for a writer that is no C program's.
        // Beside eventfds it waits below, on theirs: a write of this
        // program's tells both.
        if ((n_unix > 0 or (pipe_waiting and n_events == 0)) and waiter == null) {
            var wa: sdk.exec.Waitable = .{};
            var node: unix.Waiter = .{ .waitable = &wa };
            if (unix.arm(&node, ugen)) {
                const slice: ?u64 = if (n_events > 0 or pipe_waiting) @min(left orelse 20_000_000, 20_000_000) else left;
                const waitables = [2]*sdk.exec.Waitable{ &wa, &futex.exit_waitable };
                const us: u64 = if (slice) |sl| @max(sl / 1000, 1) else sdk.exec.WAIT_FOREVER;
                const got = rt.sys.WaitForAny(&waitables, futex.watched(), us);
                unix.disarm(&node);
                if (got == 1) {
                    @import("thread.zig").leaveIfAsked();
                    return -E.INTR;
                }
            }
            continue;
        }
        // eventfds alone: until a counter changes, or the time is up.
        if (n_events > 0 and waiter == null) {
            const r = futex.wait(&eventfd.gen, gen, if (pipe_waiting) @min(left orelse 20_000_000, 20_000_000) else left);
            if (r == -E.TIMEDOUT) {
                if (pipe_waiting) continue;
                return 0;
            }
            if (r < 0 and r != -E.AGAIN) return r;
            continue;
        }
        // A key or a pipe looked at again in a fiftieth of a second. Not
        // WaitForChar with a time nor Delay: the console would hold a
        // WAIT_CHAR, timer.device a request, on the stack until then.
        if (waiter == null or n_sockets == 0) {
            const left_us: u64 = if (left) |l| l / 1000 else 20_000;
            futex.sleep(@min(left_us, 20_000));
        }
    }
}

/// pselect6: select's descriptor sets made a poll, and the answer made
/// sets again.
fn pselect(n: usize, read: ?*[16]u64, write: ?*[16]u64, except: ?*[16]u64, timeout: ?*const [2]i64) isize {
    var fds: [files.max_fds]Pollfd = undefined;
    var count: usize = 0;
    const has = struct {
        fn bit(set: ?*[16]u64, i: usize) bool {
            const s = set orelse return false;
            return s[i / 64] & (@as(u64, 1) << @intCast(i % 64)) != 0;
        }
    }.bit;
    for (0..n) |i| {
        var events: i16 = 0;
        if (has(read, i)) events |= POLLIN;
        if (has(write, i)) events |= POLLOUT;
        if (has(except, i)) events |= POLLPRI;
        if (events == 0) continue;
        fds[count] = .{ .fd = @intCast(i), .events = events, .revents = 0 };
        count += 1;
    }
    const r = ppoll(&fds, count, timeout);
    if (r < 0) return r;
    for ([_]?*[16]u64{ read, write, except }) |set| if (set) |s| {
        for (0..(n + 63) / 64) |w| s[w] = 0;
    };
    var bits: isize = 0;
    for (fds[0..count]) |p| {
        if (p.revents & POLLNVAL != 0) return -E.BADF;
        const i: usize = @intCast(p.fd);
        const one = @as(u64, 1) << @intCast(i % 64);
        if (p.revents & POLLIN != 0) if (read) |s| {
            s[i / 64] |= one;
            bits += 1;
        };
        if (p.revents & POLLOUT != 0) if (write) |s| {
            s[i / 64] |= one;
            bits += 1;
        };
        if (p.revents & POLLPRI != 0) if (except) |s| {
            s[i / 64] |= one;
            bits += 1;
        };
    }
    return bits;
}

const Utsname = extern struct {
    sysname: [65]u8,
    nodename: [65]u8,
    release: [65]u8,
    version: [65]u8,
    machine: [65]u8,
    domainname: [65]u8,
};

fn uname(u: *Utsname) isize {
    u.* = std.mem.zeroes(Utsname);
    const put = struct {
        fn put(field: *[65]u8, text: []const u8) void {
            const len = @min(text.len, 64);
            @memcpy(field[0..len], text[0..len]);
        }
    }.put;
    put(&u.sysname, sdk.release.NAME);
    var host: [64]u8 = @splat(0);
    put(&u.nodename, if (sockets.hostname(&host)) std.mem.sliceTo(&host, 0) else "poweros");
    put(&u.release, sdk.release.SDK_VERSION_STRING);
    put(&u.version, sdk.release.SDK_VERSION_STRING);
    put(&u.machine, "aarch64");
    put(&u.domainname, "(none)");
    return 0;
}

fn prlimit(resource: usize, new: usize, old: ?*[2]u64) isize {
    _ = new;
    const infinity = std.math.maxInt(u64);
    if (old) |o| o.* = switch (resource) {
        3 => .{ rt.main_task.sp_upper - rt.main_task.sp_lower, infinity }, // RLIMIT_STACK
        7 => .{ files.max_fds, files.max_fds }, // RLIMIT_NOFILE
        else => .{ infinity, infinity },
    };
    return 0;
}

/// Every core - a thread runs on whichever exec gives it - or CCPUS's
/// fewer.
fn affinity(size: usize, set: [*]u8) isize {
    if (size < 8) return -E.INVAL;
    @memset(set[0..size], 0);
    const all: usize = @max(rt.sys.CoreCount(), 1);
    const cores = @min(if (cpus_told > 0) @min(cpus_told, all) else all, 64);
    for (0..cores) |i| set[i / 8] |= @as(u8, 1) << @intCast(i % 8);
    return 8;
}

var crypto: ?*sdk.interface.crypto.CryptoBase = null;

pub fn getrandom(buf: [*]u8, len: usize) isize {
    if (crypto == null) {
        crypto = @ptrCast(rt.sys.OpenLibrary(sdk.interface.crypto.NAME, 0) orelse return -E.NOSYS);
    }
    var done: usize = 0;
    while (done < len) {
        const take: u32 = @intCast(@min(len - done, 1 << 30));
        crypto.?.RandomBytes(buf + done, take);
        done += take;
    }
    return @intCast(len);
}

/// The libraries the calls opened, closed as the program ends.
pub fn closeLibraries() void {
    if (crypto) |c| rt.sys.CloseLibrary(@ptrCast(@alignCast(c)));
    crypto = null;
}

// Time.

const CLOCK_REALTIME = 0;
const CLOCK_REALTIME_COARSE = 5;
const CLOCK_REALTIME_ALARM = 8;
const CLOCK_TAI = 11;
const TIMER_ABSTIME = 1;

/// When the program started, by the counter (`noteStart`).
var start_nanos: u64 = 0;

pub fn noteStart() void {
    start_nanos = nowNanos();
}

const nowNanos = rt.nowNanos;

/// The realtime clock less the counter: dos's date is in fiftieths of a
/// second, the counter finer, so the time is the counter's plus this -
/// set again whenever the date has moved away from it by more than a
/// tick (the date was set, or the clock drifted).
var realtime_offset: i64 = 0;
var offset_set = false;

pub fn realtimeNanos() i64 {
    var ds: dos.DateStamp = .{};
    _ = rt.dos.DateStamp(&ds);
    const t = files.unixTime(ds);
    const date_ns = t[0] * 1_000_000_000 + t[1];
    const mono: i64 = @intCast(nowNanos());
    const guess = mono + realtime_offset;
    if (!offset_set or @abs(guess - date_ns) > 40_000_000) {
        realtime_offset = date_ns - mono;
        offset_set = true;
        return date_ns;
    }
    return guess;
}

fn clockGettime(clock: usize, ts: *[2]i64) isize {
    const ns: i64 = switch (clock) {
        CLOCK_REALTIME, CLOCK_REALTIME_COARSE, CLOCK_REALTIME_ALARM, CLOCK_TAI => realtimeNanos(),
        // MONOTONIC, MONOTONIC_RAW, MONOTONIC_COARSE, BOOTTIME: the
        // counter.
        1, 4, 6, 7, 9 => @intCast(nowNanos()),
        // The process's and the thread's CPU time: the time since the
        // program started, as if it had the CPU all along.
        2, 3 => @intCast(nowNanos() -| start_nanos),
        else => return -E.INVAL,
    };
    ts.* = .{ @divFloor(ns, 1_000_000_000), @mod(ns, 1_000_000_000) };
    return 0;
}

/// Linux's struct sysinfo on a 64-bit machine.
const Sysinfo = extern struct {
    uptime: i64,
    loads: [3]u64,
    totalram: u64,
    freeram: u64,
    sharedram: u64,
    bufferram: u64,
    totalswap: u64,
    freeswap: u64,
    procs: u16,
    pad: u16,
    totalhigh: u64 align(8),
    freehigh: u64,
    mem_unit: u32,
};

comptime {
    std.debug.assert(@sizeOf(Sysinfo) == 112);
}

/// sysinfo - musl's sysconf(_SC_PHYS_PAGES) and _SC_AVPHYS_PAGES too:
/// exec's memory, all of it and what is free, the time since the boot by
/// the counter. No swap, no loads.
fn sysinfo(info: *Sysinfo) isize {
    info.* = std.mem.zeroes(Sysinfo);
    info.uptime = @intCast(nowNanos() / 1_000_000_000);
    info.totalram = rt.sys.AvailMem(sdk.exec.MEMF_TOTAL);
    info.freeram = rt.sys.AvailMem(sdk.exec.MEMF_ANY);
    info.procs = 1;
    info.mem_unit = 1;
    return 0;
}

fn clockGetres(ts: ?*[2]i64) isize {
    if (ts) |t| t.* = .{ 0, @intCast(@max(1, 1_000_000_000 / rt.counter().rate)) };
    return 0;
}

/// nanosleep and clock_nanosleep: a wait with nothing to wake it but the
/// program's end, to the microsecond above.
fn sleep(clock: usize, flags: usize, req: *const [2]i64) isize {
    if (req[1] < 0 or req[1] >= 1_000_000_000 or req[0] < 0) return -E.INVAL;
    var ns: i64 = req[0] * 1_000_000_000 + req[1];
    if (flags & TIMER_ABSTIME != 0) {
        const now: i64 = if (clock == CLOCK_REALTIME) realtimeNanos() else @intCast(nowNanos());
        ns -= now;
        if (ns <= 0) return 0;
    }
    if (ns > 0) futex.sleep(@intCast(@divFloor(ns + 999, 1000)));
    return 0;
}
