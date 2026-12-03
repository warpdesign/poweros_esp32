// SPDX-License-Identifier: MIT
//! Futexes, which musl's locks, condition variables, joins and once are
//! made of. exec has none of its own, so this is one made of what it has,
//! as Rust's std has it on PowerOS (sdk/rust/std/.../poweros/futex.rs): a
//! table of buckets, each an exec spinlock and a list of the tasks waiting
//! on an address that falls in it; for each waiting task a waitable,
//! which `WaitForAny` waits on with a time limit and the waker signals.
//!
//! **Waiting** takes the address's bucket, looks at the futex there - and
//! does not wait when it no longer holds what the caller saw - puts the
//! waiter on the list, lets go and waits. **Waking** takes the bucket,
//! takes the first waiters of the address off the list, marks them woken
//! and signals them, all under the lock: once the lock is let go a waiter
//! may return, and its node - on its stack - with it. A waiter whose time
//! ran out takes itself off the list. Since a waker changes the futex
//! before it takes the bucket, and a waiter looks at it with the bucket
//! taken, a wake is never missed between the look and the wait.
//!
//! FUTEX_REQUEUE and FUTEX_CMP_REQUEUE wake the waiters they would move,
//! which then look again and wait where they should: what POSIX allows of
//! a condition variable's wake. The main task waits for the program's end
//! too, which an exit on another thread asks for (`exit_waitable`).

const std = @import("std");
const sdk = @import("sdk");
const rt = @import("poweros.zig");
const errno = @import("errno.zig");
const exec = sdk.exec;
const E = errno.E;

const Waiter = struct {
    next: ?*Waiter = null,
    prev: ?*Waiter = null,
    address: usize,
    woken: bool = false,
    waitable: exec.Waitable = .{},
};

const Bucket = struct {
    lock: exec.Lock = undefined,
    head: ?*Waiter = null,
    tail: ?*Waiter = null,
};

var table: [64]Bucket = @splat(.{});

/// Signalled when a thread's exit asks the main task to end the program,
/// and when the program's end asks the threads to leave.
pub var exit_waitable: exec.Waitable = .{};

/// How many of a wait's two waitables - its own, then `exit_waitable` -
/// the calling task watches: the main task and the program's threads the
/// program's end too, any other task of the layer's (a command's waiter)
/// its own alone.
pub fn watched() u32 {
    const me = rt.me();
    return if (me == rt.main_task or @import("thread.zig").isThread(me)) 2 else 1;
}

/// A sleep of `us` microseconds that the program's end cuts short. No
/// request is left at a device - dos's Delay leaves timer.device one on
/// the stack - so a thread asked to leave goes at once, and one ended
/// with KillTask leaves nothing to be answered into its stack.
pub fn sleep(us: u64) void {
    var never: exec.Waitable = .{};
    const waitables = [2]*exec.Waitable{ &never, &exit_waitable };
    if (rt.sys.WaitForAny(&waitables, watched(), @max(us, 1)) == 1) @import("thread.zig").leaveIfAsked();
}

pub fn init() void {
    for (&table) |*b| rt.sys.InitLock(&b.lock, "C futexes", exec.LOCKORDER_DRIVER, 0);
}

fn bucketOf(address: usize) *Bucket {
    const h = (address >> 2) *% 0x9E37_79B9_7F4A_7C15;
    return &table[h >> (64 - 6)];
}

fn unlink(b: *Bucket, w: *Waiter) void {
    if (w.prev) |p| p.next = w.next else b.head = w.next;
    if (w.next) |n| n.prev = w.prev else b.tail = w.prev;
    w.next = null;
    w.prev = null;
}

/// FUTEX_WAIT: while `*futex` is `expected`, until woken or `timeout_ns`
/// is over.
pub fn wait(futex: *const u32, expected: u32, timeout_ns: ?u64) isize {
    const address = @intFromPtr(futex);
    const b = bucketOf(address);
    var w: Waiter = .{ .address = address };
    rt.sys.AcquireLock(&b.lock);
    if (@atomicLoad(u32, futex, .seq_cst) != expected) {
        rt.sys.ReleaseLock(&b.lock);
        return -E.AGAIN;
    }
    w.prev = b.tail;
    if (b.tail) |t| t.next = &w else b.head = &w;
    b.tail = &w;
    rt.sys.ReleaseLock(&b.lock);

    // Every task waits for the program's end as well: the main task to
    // end it, a thread to leave (thread.zig's leaveIfAsked).
    const waitables = [2]*exec.Waitable{ &w.waitable, &exit_waitable };
    const count = watched();
    const deadline: ?u64 = if (timeout_ns) |t| rt.nowNanos() +| t else null;
    while (true) {
        const left_us: u64 = if (deadline) |d| blk: {
            const now = rt.nowNanos();
            break :blk if (now >= d) 0 else (d - now + 999) / 1000;
        } else exec.WAIT_FOREVER;
        const got = if (left_us == 0) exec.WAIT_TIMEOUT else rt.sys.WaitForAny(&waitables, count, left_us);
        rt.sys.AcquireLock(&b.lock);
        if (w.woken) {
            rt.sys.ReleaseLock(&b.lock);
            return 0;
        }
        if (got == exec.WAIT_TIMEOUT or got == 1) {
            unlink(b, &w);
            rt.sys.ReleaseLock(&b.lock);
            if (got == 1) @import("thread.zig").leaveIfAsked();
            return -E.TIMEDOUT;
        }
        // Signalled, and not woken: a wake meant for an earlier wait.
        rt.sys.ResetWaitable(&w.waitable);
        rt.sys.ReleaseLock(&b.lock);
    }
}

/// A wait on `futex` while it is `expected`, which on the main task also
/// ends when a thread's exit asks for the program's end - without
/// leaving: its caller has something to see to first (`.exit_asked`).
pub fn waitStay(futex: *const u32, expected: u32) enum { woken, exit_asked } {
    const address = @intFromPtr(futex);
    const b = bucketOf(address);
    var w: Waiter = .{ .address = address };
    rt.sys.AcquireLock(&b.lock);
    if (@atomicLoad(u32, futex, .seq_cst) != expected) {
        rt.sys.ReleaseLock(&b.lock);
        return .woken;
    }
    w.prev = b.tail;
    if (b.tail) |t| t.next = &w else b.head = &w;
    b.tail = &w;
    rt.sys.ReleaseLock(&b.lock);
    const waitables = [2]*exec.Waitable{ &w.waitable, &exit_waitable };
    while (true) {
        const got = rt.sys.WaitForAny(&waitables, watched(), exec.WAIT_FOREVER);
        rt.sys.AcquireLock(&b.lock);
        if (w.woken) {
            rt.sys.ReleaseLock(&b.lock);
            return .woken;
        }
        if (got == 1) {
            unlink(b, &w);
            rt.sys.ReleaseLock(&b.lock);
            return .exit_asked;
        }
        rt.sys.ResetWaitable(&w.waitable);
        rt.sys.ReleaseLock(&b.lock);
    }
}

/// FUTEX_WAKE: up to `count` of those waiting on `futex`, the oldest
/// first. How many.
pub fn wake(futex: *const u32, count: usize) isize {
    const address = @intFromPtr(futex);
    const b = bucketOf(address);
    var woken: usize = 0;
    rt.sys.AcquireLock(&b.lock);
    var at = b.head;
    while (at) |w| {
        if (woken >= count) break;
        at = w.next;
        if (w.address != address) continue;
        unlink(b, w);
        w.woken = true;
        rt.sys.SignalWaitable(&w.waitable);
        woken += 1;
    }
    rt.sys.ReleaseLock(&b.lock);
    return @intCast(woken);
}

// The futex call's operations.
const FUTEX_WAIT = 0;
const FUTEX_WAKE = 1;
const FUTEX_REQUEUE = 3;
const FUTEX_CMP_REQUEUE = 4;
const FUTEX_WAIT_BITSET = 9;
const FUTEX_WAKE_BITSET = 10;
const FUTEX_PRIVATE = 128;
const FUTEX_CLOCK_REALTIME = 256;

/// The futex call: futex(uaddr, op, val, timeout or val2, uaddr2, val3).
pub fn call(uaddr: usize, op: usize, val: usize, timeout: usize, uaddr2: usize, val3: usize) isize {
    const futex: *const u32 = @ptrFromInt(uaddr);
    const value: u32 = @truncate(val);
    switch (op & ~@as(usize, FUTEX_PRIVATE | FUTEX_CLOCK_REALTIME)) {
        FUTEX_WAIT => {
            const ns: ?u64 = if (timeout == 0) null else blk: {
                const ts: *const [2]i64 = @ptrFromInt(timeout);
                if (ts[0] < 0 or ts[1] < 0 or ts[1] >= 1_000_000_000) return -E.INVAL;
                break :blk @as(u64, @intCast(ts[0])) * 1_000_000_000 + @as(u64, @intCast(ts[1]));
            };
            return wait(futex, value, ns);
        },
        FUTEX_WAIT_BITSET => {
            // An absolute time, by CLOCK_MONOTONIC unless asked otherwise.
            const ns: ?u64 = if (timeout == 0) null else blk: {
                const ts: *const [2]i64 = @ptrFromInt(timeout);
                const at: i64 = ts[0] * 1_000_000_000 + ts[1];
                const now: i64 = if (op & FUTEX_CLOCK_REALTIME != 0) @import("syscall.zig").realtimeNanos() else @intCast(rt.nowNanos());
                break :blk if (at <= now) 0 else @intCast(at - now);
            };
            if (ns) |n| if (n == 0) return if (@atomicLoad(u32, futex, .seq_cst) != value) -E.AGAIN else -E.TIMEDOUT;
            return wait(futex, value, ns);
        },
        FUTEX_WAKE, FUTEX_WAKE_BITSET => return wake(futex, value),
        FUTEX_REQUEUE => return wake(futex, @as(usize, value) +| timeout),
        FUTEX_CMP_REQUEUE => {
            if (@atomicLoad(u32, futex, .seq_cst) != @as(u32, @truncate(val3))) return -E.AGAIN;
            return wake(futex, @as(usize, value) +| timeout);
        },
        else => {
            _ = uaddr2;
            return -E.NOSYS;
        },
    }
}
