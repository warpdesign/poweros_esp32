// SPDX-License-Identifier: MIT
//! eventfd: a descriptor that is a counter, which a write adds to and a
//! read takes - all of it, or one in EFD_SEMAPHORE's way - and which poll
//! sees readable while it is above nought. Event loops wake themselves
//! with one from another thread (curl's multi handle, Ladybird's).
//!
//! The counter is the Open's (`files.Open.count`), changed by
//! compare-and-swap. A change of any counter is told by `gen`, a number
//! counted up after it: a read or write that has to wait waits on `gen`
//! as a futex, and poll does - or, when it waits on sockets too, the net
//! task answers its poll as soon as `gen` is no longer the one it was
//! handed, and poll looks again (`sockets.kick`).

const std = @import("std");
const files = @import("files.zig");
const futex = @import("futex.zig");
const sockets = @import("sockets.zig");
const errno = @import("errno.zig");
const E = errno.E;

/// Counted up after every change of a counter.
pub var gen: u32 = 0;

const EFD_SEMAPHORE = 1;
const most: u64 = std.math.maxInt(u64) - 1;

/// eventfd2(initval, flags).
pub fn eventfd2(initval: usize, flags: usize) isize {
    if (flags & ~@as(usize, EFD_SEMAPHORE | files.O_NONBLOCK | files.O_CLOEXEC) != 0) return -E.INVAL;
    const o = files.newEvent(@intCast(initval & 0xffff_ffff), flags & EFD_SEMAPHORE != 0, @truncate(flags & files.O_NONBLOCK)) orelse return -E.NOMEM;
    const fd = files.install(o, 0, flags & files.O_CLOEXEC != 0);
    if (fd < 0) files.release(o);
    return fd;
}

/// That the counters changed: the waiters woken, the polls looking again.
/// A pipe's write and its end tell it too (files.zig), so that a poll of
/// this program's that waits on eventfds or sockets beside the pipe looks
/// again at once.
pub fn changed() void {
    _ = @atomicRmw(u32, &gen, .Add, 1, .release);
    _ = futex.wake(&gen, std.math.maxInt(u32));
    sockets.kick();
}

/// Until `gen` is no longer `seen`.
fn waitChange(seen: u32) isize {
    const r = futex.wait(&gen, seen, null);
    if (r == -E.AGAIN or r == 0) return 0;
    return r;
}

pub fn read(o: *files.Open, buf: [*]u8, len: usize) isize {
    if (len < 8) return -E.INVAL;
    while (true) {
        const seen = @atomicLoad(u32, &gen, .acquire);
        const now = @atomicLoad(u64, &o.count, .acquire);
        if (now == 0) {
            if (o.flags & files.O_NONBLOCK != 0) return -E.AGAIN;
            const r = waitChange(seen);
            if (r < 0) return r;
            continue;
        }
        const taken: u64 = if (o.semaphore) 1 else now;
        if (@cmpxchgWeak(u64, &o.count, now, now - taken, .acq_rel, .acquire) != null) continue;
        std.mem.writeInt(u64, buf[0..8], taken, .little);
        changed();
        return 8;
    }
}

pub fn write(o: *files.Open, buf: [*]const u8, len: usize) isize {
    if (len < 8) return -E.INVAL;
    const add = std.mem.readInt(u64, buf[0..8], .little);
    if (add > most) return -E.INVAL;
    while (true) {
        const seen = @atomicLoad(u32, &gen, .acquire);
        const now = @atomicLoad(u64, &o.count, .acquire);
        if (add > most - now) {
            if (o.flags & files.O_NONBLOCK != 0) return -E.AGAIN;
            const r = waitChange(seen);
            if (r < 0) return r;
            continue;
        }
        if (@cmpxchgWeak(u64, &o.count, now, now + add, .acq_rel, .acquire) != null) continue;
        if (add != 0) changed();
        return 8;
    }
}

/// What poll sees of it: POLLIN while above nought, POLLOUT while one
/// more may be added.
pub fn ready(o: *files.Open, events: i16) i16 {
    const POLLIN = 1;
    const POLLOUT = 4;
    const now = @atomicLoad(u64, &o.count, .acquire);
    var got: i16 = 0;
    if (events & POLLIN != 0 and now > 0) got |= POLLIN;
    if (events & POLLOUT != 0 and now < most) got |= POLLOUT;
    return got;
}
