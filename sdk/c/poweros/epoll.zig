// SPDX-License-Identifier: MIT
//! epoll: a descriptor that is a list of the descriptors a program waits
//! on, and what for - an event loop's way on Linux (Ladybird's IPC
//! transports, mio's, libuv's). It is the layer's poll (syscall.zig's
//! ppoll) over that list: epoll_pwait polls every descriptor of it and
//! hands back those that are ready, with the data the program gave each.
//!
//! - level-triggered, as epoll is without EPOLLET: a descriptor is handed
//!   back for as long as it is ready. EPOLLET is taken and does the same -
//!   one that waits for an edge reads until EAGAIN, which a level hands
//!   back no less;
//! - EPOLLONESHOT: handed back once, then nothing is waited for on it
//!   until EPOLL_CTL_MOD asks again;
//! - a descriptor closed is gone from the list, as Linux takes it away
//!   when its file is closed (poll answers POLLNVAL for it);
//! - EPOLLRDHUP is POLLRDHUP, which AF_UNIX's sockets answer; EPOLLERR
//!   and EPOLLHUP are always waited for.
//!
//! The list is the Open's (`files.Open.epoll`), under its lock; a wait
//! copies it and polls without the lock held. Another thread may change it
//! meanwhile - add the descriptor the wait is for, as an IPC transport's
//! IO thread waits while its main thread adds its socket - so epoll_ctl
//! bumps a counter of the set's own (`wake`, an eventfd's open file the
//! poll looks at with the descriptors), and the wait copies the list anew,
//! as Linux's epoll sees a descriptor added while it waits.

const std = @import("std");
const sdk = @import("sdk");
const rt = @import("poweros.zig");
const files = @import("files.zig");
const events = @import("events.zig");
const errno = @import("errno.zig");
const E = errno.E;

const EPOLL_CLOEXEC = files.O_CLOEXEC;
const EPOLL_CTL_ADD = 1;
const EPOLL_CTL_DEL = 2;
const EPOLL_CTL_MOD = 3;
const EPOLLIN: u32 = 0x001;
const EPOLLPRI: u32 = 0x002;
const EPOLLOUT: u32 = 0x004;
const EPOLLERR: u32 = 0x008;
const EPOLLHUP: u32 = 0x010;
const EPOLLRDHUP: u32 = 0x2000;
const EPOLLEXCLUSIVE: u32 = 1 << 28;
const EPOLLWAKEUP: u32 = 1 << 29;
const EPOLLONESHOT: u32 = 1 << 30;
const EPOLLET: u32 = 1 << 31;
const POLLNVAL: u32 = 0x020;
/// What poll is asked for of a descriptor: poll's bits are epoll's.
const pollable = EPOLLIN | EPOLLPRI | EPOLLOUT | EPOLLRDHUP;

/// epoll_event as AArch64 has it: no packing, the data 8-aligned.
pub const Event = extern struct { events: u32, data: u64 };

const Entry = struct { fd: i32, events: u32, data: u64 };

/// The most descriptors one list holds: as many as a program has. A page
/// that fetches many things at once has a socket pair for each of them
/// in ladybird-net's list (its body pipes), and more than 64 of them.
pub const max_entries = files.max_fds;

/// The most entries a wait copies on its stack: past them, the copy is
/// in memory of its own, which the wait lets go of when it returns.
const stack_entries = 64;

/// A wait's copy of the list, and what it found closed and spent.
fn Scratch(comptime n: usize) type {
    return struct { fds: [n]Pollfd, copy: [n]Entry, gone: [n]i32, spent: [n]i32 };
}

pub const Set = struct {
    lock: sdk.exec.Lock = undefined,
    /// Bumped by epoll_ctl: the waits' cue to look at the list anew.
    wake: ?*files.Open = null,
    entries: [max_entries]Entry = undefined,
    count: usize = 0,

    fn find(s: *Set, fd: i32) ?usize {
        for (s.entries[0..s.count], 0..) |e, i| {
            if (e.fd == fd) return i;
        }
        return null;
    }

    fn remove(s: *Set, i: usize) void {
        s.entries[i] = s.entries[s.count - 1];
        s.count -= 1;
    }
};

pub fn newSet() ?*Set {
    const s: *Set = @ptrCast(@alignCast(rt.sys.AllocMem(@sizeOf(Set), sdk.exec.MEMF_SYSTEM) orelse return null));
    s.* = .{};
    rt.sys.InitLock(&s.lock, "C epoll", sdk.exec.LOCKORDER_DRIVER, 0);
    s.wake = files.newEvent(0, false, files.O_NONBLOCK) orelse {
        rt.sys.FreeMem(@ptrCast(s), @sizeOf(Set));
        return null;
    };
    return s;
}

pub fn freeSet(s: *Set) void {
    if (s.wake) |w| files.release(w);
    rt.sys.FreeMem(@ptrCast(s), @sizeOf(Set));
}

/// The waits told the list changed.
fn bump(s: *Set) void {
    const w = s.wake orelse return;
    var one: u64 = 1;
    _ = events.write(w, @ptrCast(&one), 8);
}

fn setOf(epfd: isize) ?*Set {
    const o = files.get(epfd) orelse return null;
    return o.epoll;
}

pub fn create1(flags: usize) isize {
    if (flags & ~@as(usize, EPOLL_CLOEXEC) != 0) return -E.INVAL;
    const s = newSet() orelse return -E.NOMEM;
    const o = files.newEpoll(s) orelse {
        freeSet(s);
        return -E.NOMEM;
    };
    const fd = files.install(o, 0, flags & EPOLL_CLOEXEC != 0);
    if (fd < 0) files.release(o);
    return fd;
}

pub fn ctl(epfd: isize, op: usize, fd: isize, event: ?*const Event) isize {
    if (files.get(epfd) == null) return -E.BADF;
    const s = setOf(epfd) orelse return -E.INVAL;
    const target = files.get(fd) orelse return -E.BADF;
    if (fd == epfd or target.epoll != null) return -E.INVAL; // no lists of lists
    if (op != EPOLL_CTL_DEL and event == null) return -E.FAULT;
    rt.sys.AcquireLock(&s.lock);
    const r = change(s, op, fd, event);
    rt.sys.ReleaseLock(&s.lock);
    // With the lock let go: the bump wakes waiters, which take locks of
    // their own.
    if (r == 0) bump(s);
    return r;
}

/// Under the set's lock: the change epoll_ctl asks for.
fn change(s: *Set, op: usize, fd: isize, event: ?*const Event) isize {
    const at = s.find(@intCast(fd));
    switch (op) {
        EPOLL_CTL_ADD => {
            if (at != null) return -E.EXIST;
            if (s.count == max_entries) return -E.NOSPC;
            s.entries[s.count] = .{ .fd = @intCast(fd), .events = event.?.events, .data = event.?.data };
            s.count += 1;
        },
        EPOLL_CTL_MOD => {
            const i = at orelse return -E.NOENT;
            if (event.?.events & EPOLLEXCLUSIVE != 0) return -E.INVAL;
            s.entries[i] = .{ .fd = @intCast(fd), .events = event.?.events, .data = event.?.data };
        },
        EPOLL_CTL_DEL => s.remove(at orelse return -E.NOENT),
        else => return -E.INVAL,
    }
    return 0;
}

const Pollfd = extern struct { fd: i32, events: i16, revents: i16 };

/// epoll_pwait(epfd, events, maxevents, timeout in milliseconds, -1 for
/// none). The signal mask is not had, as ppoll's is not.
pub fn pwait(epfd: isize, out: [*]Event, max_events: usize, timeout_ms: isize, poll: anytype) isize {
    const timeout: ?[2]i64 = if (timeout_ms < 0) null else .{ @divTrunc(timeout_ms, 1000), @rem(timeout_ms, 1000) * 1_000_000 };
    return wait(epfd, out, max_events, timeout, poll);
}

/// epoll_pwait2: its timeout a timespec, none when null.
pub fn pwait2(epfd: isize, out: [*]Event, max_events: usize, ts: ?*const [2]i64, poll: anytype) isize {
    return wait(epfd, out, max_events, if (ts) |t| t.* else null, poll);
}

fn wait(epfd: isize, out: [*]Event, max_events: usize, timeout: ?[2]i64, poll: anytype) isize {
    if (files.get(epfd) == null) return -E.BADF;
    const s = setOf(epfd) orelse return -E.INVAL;
    if (max_events == 0 or max_events > std.math.maxInt(i32)) return -E.INVAL;
    const deadline: ?u64 = if (timeout) |t| rt.nowNanos() + @as(u64, @intCast(t[0])) * 1_000_000_000 + @as(u64, @intCast(t[1])) else null;
    while (true) {
        // The cue taken before the list is copied: a change after it is seen.
        if (s.wake) |w| @atomicStore(u64, &w.count, 0, .release);
        const left: ?[2]i64 = if (deadline) |d| blk: {
            const now = rt.nowNanos();
            const ns: u64 = if (d > now) d - now else 0;
            break :blk .{ @intCast(ns / 1_000_000_000), @intCast(ns % 1_000_000_000) };
        } else null;
        const got = waitOnce(s, out, max_events, left, poll);
        // The list changed while it was polled: polled again, as it is now.
        if (got == -E.INTR) if (s.wake) |w| if (@atomicLoad(u64, &w.count, .acquire) != 0) continue;
        return got;
    }
}

fn waitOnce(s: *Set, out: [*]Event, max_events: usize, timeout: ?[2]i64, poll: anytype) isize {
    // Read without the lock: a list grown past the stack's copy since is
    // polled as it was, and epoll_ctl's bump has the wait look again.
    if (@atomicLoad(usize, &s.count, .monotonic) <= stack_entries) {
        var small: Scratch(stack_entries) = undefined;
        return waitWith(s, &small, out, max_events, timeout, poll);
    }
    const Big = Scratch(max_entries);
    const big: *Big = @ptrCast(@alignCast(rt.sys.AllocMem(@sizeOf(Big), sdk.exec.MEMF_SYSTEM) orelse return -E.NOMEM));
    defer rt.sys.FreeMem(@ptrCast(big), @sizeOf(Big));
    return waitWith(s, big, out, max_events, timeout, poll);
}

fn waitWith(s: *Set, scratch: anytype, out: [*]Event, max_events: usize, timeout: ?[2]i64, poll: anytype) isize {
    const fds = &scratch.fds;
    const copy = &scratch.copy;
    rt.sys.AcquireLock(&s.lock);
    var n: usize = 0;
    for (s.entries[0..@min(s.count, fds.len)]) |e| {
        // ONESHOT's, handed back already: nothing waited for.
        if (e.events & pollable == 0 and e.events & EPOLLONESHOT != 0) continue;
        copy[n] = e;
        fds[n] = .{ .fd = e.fd, .events = @truncate(@as(i32, @bitCast(e.events & pollable))), .revents = 0 };
        n += 1;
    }
    rt.sys.ReleaseLock(&s.lock);
    // The same struct as syscall.zig's, which ppoll takes.
    const got = poll(@ptrCast(fds), n, if (timeout) |*t| t else null, s.wake);
    if (got <= 0) return got;
    var handed: usize = 0;
    const gone = &scratch.gone;
    var n_gone: usize = 0;
    const spent = &scratch.spent;
    var n_spent: usize = 0;
    for (fds[0..n], copy[0..n]) |p, e| {
        const revents: u32 = @as(u16, @bitCast(p.revents));
        if (revents == 0) continue;
        if (revents & POLLNVAL != 0) {
            gone[n_gone] = e.fd;
            n_gone += 1;
            continue;
        }
        if (handed == max_events) continue;
        out[handed] = .{ .events = revents & (e.events | EPOLLERR | EPOLLHUP), .data = e.data };
        if (out[handed].events == 0) continue;
        handed += 1;
        if (e.events & EPOLLONESHOT != 0) {
            spent[n_spent] = e.fd;
            n_spent += 1;
        }
    }
    if (n_gone > 0 or n_spent > 0) {
        rt.sys.AcquireLock(&s.lock);
        for (gone[0..n_gone]) |fd| if (s.find(fd)) |i| s.remove(i);
        for (spent[0..n_spent]) |fd| if (s.find(fd)) |i| {
            s.entries[i].events &= ~pollable;
        };
        rt.sys.ReleaseLock(&s.lock);
    }
    // Only descriptors that were closed answered: wait again, for what is
    // left of the time (taken whole here: the next poll waits it anew).
    if (handed == 0) return waitWith(s, scratch, out, max_events, timeout, poll);
    return @intCast(handed);
}
