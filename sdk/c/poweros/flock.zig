// SPDX-License-Identifier: MIT
//! flock: whole-file locks between programs, advisory, as BSD's and
//! Linux's are - a browser keeps its profile to itself with one, and
//! finds a browser that has gone by taking it.
//!
//! A lock is held by an open file (files.zig's `Open`, which every
//! descriptor dup'd from it, sent or handed on stands for): shared
//! (LOCK_SH) by any number of them or exclusive (LOCK_EX) by one, on the
//! file by its full dos name ("Work:profile/lock"), told apart regardless
//! of case as dos names are. A second flock of the same open file
//! changes its lock, LOCK_UN lets go of it, and the last close of the
//! open file does too. One that cannot be had waits until it can, or
//! with LOCK_NB answers EWOULDBLOCK.
//!
//! What every program sees is the system's: one table, in the system's
//! memory, found by the name of an exec semaphore as unix.zig's registry
//! is.

const std = @import("std");
const rt = @import("poweros.zig");
const files = @import("files.zig");
const futex = @import("futex.zig");
const errno = @import("errno.zig");
const sdk = @import("sdk");
const exec = sdk.exec;
const E = errno.E;

const LOCK_SH = 1;
const LOCK_EX = 2;
const LOCK_NB = 4;
const LOCK_UN = 8;

const memf = exec.MEMF_SYSTEM | exec.MEMF_CLEAR;

/// The longest name a locked file has.
const name_max = 256;

/// One open file's lock on a file.
const Held = struct {
    next: ?*Held = null,
    open: *files.Open,
    exclusive: bool,
    name: [name_max]u8 = @splat(0),
    name_len: usize = 0,
};

const table_name = "poweros-c flock 1";

const Table = struct {
    sem: exec.SignalSemaphore = .{},
    name: [24]u8 = @splat(0),
    lock: exec.Lock = undefined,
    held: ?*Held = null,
};

var table_found: ?*Table = null;

fn create(comptime T: type) ?*T {
    return @ptrCast(@alignCast(rt.sys.AllocMem(@sizeOf(T), memf) orelse return null));
}

fn destroy(p: anytype) void {
    rt.sys.FreeMem(@ptrCast(p), @sizeOf(@TypeOf(p.*)));
}

/// The table, made if no program has made it yet (as unix.zig's registry).
fn table() ?*Table {
    if (@atomicLoad(?*Table, &table_found, .acquire)) |t| return t;
    if (rt.sys.FindSemaphore(table_name)) |s| {
        const t: *Table = @fieldParentPtr("sem", s);
        @atomicStore(?*Table, &table_found, t, .release);
        return t;
    }
    const t = create(Table) orelse return null;
    t.* = .{};
    @memcpy(t.name[0..table_name.len], table_name);
    t.sem.link.name = @ptrCast(&t.name);
    rt.sys.InitLock(&t.lock, "C flock", exec.LOCKORDER_DRIVER, 0);
    rt.sys.AddSemaphore(&t.sem);
    const first: *Table = @fieldParentPtr("sem", rt.sys.FindSemaphore(table_name).?);
    if (first != t) {
        rt.sys.RemSemaphore(&t.sem);
        destroy(t);
    }
    @atomicStore(?*Table, &table_found, first, .release);
    return first;
}

fn sameName(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

/// The full dos name of what `o` is open on, into `buffer`.
fn nameOf(o: *files.Open, buffer: *[name_max]u8) ?[]const u8 {
    const ok = if (o.fh) |fh| rt.dos.NameFromFH(fh, buffer, name_max) else if (o.lock) |lock| rt.dos.NameFromLock(lock, buffer, name_max) else false;
    if (!ok) return null;
    return std.mem.sliceTo(buffer, 0);
}

pub fn flock(fd: isize, operation: usize) isize {
    const o = files.get(fd) orelse return -E.BADF;
    const op = operation & ~@as(usize, LOCK_NB);
    if (op == LOCK_UN) {
        releaseOpen(o);
        return 0;
    }
    if (op != LOCK_SH and op != LOCK_EX) return -E.INVAL;
    const t = table() orelse return -E.NOLCK;
    var buffer: [name_max]u8 = undefined;
    const name = nameOf(o, &buffer) orelse return -E.NOLCK;
    const exclusive = op == LOCK_EX;
    var nap: u64 = 1000;
    while (true) {
        rt.sys.AcquireLock(&t.lock);
        var mine: ?*Held = null;
        var conflict = false;
        var at = t.held;
        while (at) |h| : (at = h.next) {
            if (!sameName(h.name[0..h.name_len], name)) continue;
            if (h.open == o) {
                mine = h;
            } else if (exclusive or h.exclusive) {
                conflict = true;
            }
        }
        if (!conflict) {
            if (mine) |h| {
                h.exclusive = exclusive;
            } else {
                const h = create(Held) orelse {
                    rt.sys.ReleaseLock(&t.lock);
                    return -E.NOLCK;
                };
                h.* = .{ .open = o, .exclusive = exclusive, .next = t.held };
                @memcpy(h.name[0..name.len], name);
                h.name_len = name.len;
                t.held = h;
                o.flocked = true;
            }
            rt.sys.ReleaseLock(&t.lock);
            return 0;
        }
        rt.sys.ReleaseLock(&t.lock);
        if (operation & LOCK_NB != 0) return -E.AGAIN; // EWOULDBLOCK
        // Looked at again soon, then less often while it is held.
        futex.sleep(nap);
        nap = @min(nap * 2, 50_000);
    }
}

/// Every lock `o` holds let go of: LOCK_UN, and the open file's last close.
pub fn releaseOpen(o: *files.Open) void {
    if (!o.flocked) return;
    const t = table() orelse return;
    rt.sys.AcquireLock(&t.lock);
    var link = &t.held;
    while (link.*) |h| {
        if (h.open == o) {
            link.* = h.next;
            destroy(h);
        } else {
            link = &h.next;
        }
    }
    o.flocked = false;
    rt.sys.ReleaseLock(&t.lock);
}
