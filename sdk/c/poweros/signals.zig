// SPDX-License-Identifier: MIT
//! Signals, as far as a program sends them to itself: raise, abort, kill
//! of its own pid. The handlers sigaction sets are kept, and a signal is
//! handled as it is sent - or, while it is blocked, as soon as
//! sigprocmask unblocks it, as musl's raise and abort count on.
//!
//! A signal whose action is the default ends the program, as the kernel
//! would - without atexit's functions or stdio's flush, which `exit` would
//! have - and the command returns 128 and the signal's number; the ones
//! whose default is to be ignored (SIGCHLD, SIGCONT, SIGURG, SIGWINCH, and
//! the stops) are.
//!
//! Not yet had: a signal from elsewhere (Ctrl-C, another program's kill),
//! the CPU's exceptions as SIGSEGV, SIGBUS, SIGILL, SIGFPE, and signals
//! to other threads.

const std = @import("std");
const rt = @import("poweros.zig");
const errno = @import("errno.zig");
const start = @import("start.zig");
const E = errno.E;

const nsig = 64;

/// Linux's struct sigaction, as musl hands it (ksigaction.h).
pub const KSigaction = extern struct {
    handler: usize,
    flags: u64,
    restorer: usize,
    mask: u64,
};

const SIG_DFL = 0;
const SIG_IGN = 1;
const SA_SIGINFO = 4;
const SA_NODEFER = 0x40000000;
const SA_RESETHAND = 0x80000000;

const SIGKILL = 9;
const SIGABRT = 6;
const SIGSTOP = 19;

var actions: [nsig + 1]KSigaction = @splat(.{ .handler = SIG_DFL, .flags = 0, .restorer = 0, .mask = 0 });
var blocked: u64 = 0;
var pending: u64 = 0;

fn bit(sig: usize) u64 {
    return @as(u64, 1) << @intCast(sig - 1);
}

pub fn sigaction(sig: usize, act: ?*const KSigaction, old: ?*KSigaction) isize {
    if (sig < 1 or sig > nsig) return -E.INVAL;
    if (old) |o| o.* = actions[sig];
    if (act) |a| {
        if (sig == SIGKILL or sig == SIGSTOP) return -E.INVAL;
        actions[sig] = a.*;
    }
    return 0;
}

pub fn sigprocmask(how: usize, set: ?*const u64, old: ?*u64) isize {
    if (old) |o| o.* = blocked;
    if (set) |s| {
        const never = bit(SIGKILL) | bit(SIGSTOP);
        switch (how) {
            0 => blocked |= s.* & ~never, // SIG_BLOCK
            1 => blocked &= ~s.*, // SIG_UNBLOCK
            2 => blocked = s.* & ~never, // SIG_SETMASK
            else => return -E.INVAL,
        }
        deliverPending();
    }
    return 0;
}

pub fn pendingSet(set: *u64) isize {
    set.* = pending;
    return 0;
}

/// `sig` sent to the program itself.
pub fn raise(sig: usize) isize {
    if (sig == 0) return 0;
    if (sig < 1 or sig > nsig) return -E.INVAL;
    pending |= bit(sig);
    deliverPending();
    return 0;
}

fn deliverPending() void {
    while (pending & ~blocked != 0) {
        const sig: usize = @as(usize, @ctz(pending & ~blocked)) + 1;
        pending &= ~bit(sig);
        deliver(sig);
    }
}

/// Linux's siginfo_t, as much of it as a handler of a signal sent by
/// tkill is told: the number, and SI_TKILL.
const Siginfo = extern struct {
    signo: i32,
    errno: i32 = 0,
    code: i32 = -6,
    pad: [128 - 12]u8 = @splat(0),
};

fn deliver(sig: usize) void {
    const action = actions[sig];
    switch (action.handler) {
        SIG_IGN => return,
        SIG_DFL => return defaultAction(sig),
        else => {},
    }
    if (action.flags & SA_RESETHAND != 0) actions[sig].handler = SIG_DFL;
    const was = blocked;
    blocked |= action.mask;
    if (action.flags & SA_NODEFER == 0) blocked |= bit(sig);
    if (action.flags & SA_SIGINFO != 0) {
        var info: Siginfo = .{ .signo = @intCast(sig) };
        // A ucontext of zeros: nothing interrupted, nothing to see.
        var context: [1024]u8 align(16) = @splat(0);
        const handler: *const fn (c_int, *Siginfo, *anyopaque) callconv(.c) void = @ptrFromInt(action.handler);
        handler(@intCast(sig), &info, &context);
    } else {
        const handler: *const fn (c_int) callconv(.c) void = @ptrFromInt(action.handler);
        handler(@intCast(sig));
    }
    blocked = was;
}

fn defaultAction(sig: usize) void {
    switch (sig) {
        17, 18, 23, 28, 19, 20, 21, 22 => return, // CHLD CONT URG WINCH, the stops
        else => {},
    }
    const name: []const u8 = switch (sig) {
        SIGABRT => "Aborted\n",
        11 => "Segmentation fault\n",
        else => "Killed by a signal\n",
    };
    if (rt.dos.ErrorOutput() orelse rt.dos.Output()) |out| _ = rt.dos.Write(out, name.ptr, @intCast(name.len));
    if (rt.me() != rt.main_task) {
        rt.sys.AlertAt(@import("sdk").exec.alerts.AT_DeadEnd | @import("sdk").exec.alerts.AN_ProgramPanic, @intFromPtr(&defaultAction), "a C program's thread was ended by a signal");
    }
    start.__poweros_exit(@intCast(128 + sig));
}

/// The return from a handler: handlers are called, so return as calls do.
export fn __poweros_sigreturn() callconv(.c) noreturn {
    rt.sys.AlertAt(@import("sdk").exec.alerts.AT_DeadEnd | @import("sdk").exec.alerts.AN_ProgramPanic, @intFromPtr(&__poweros_sigreturn), "a C program's signal handler returned through sigreturn");
    unreachable;
}
