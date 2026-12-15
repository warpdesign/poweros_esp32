// SPDX-License-Identifier: MIT
//! A file mapped to be read, shared by every program that maps it: ICU's
//! data (icudt78l.dat, 28 MB, which every Ladybird process maps), fonts.
//! Linux has the pages of the file's cache for them, the same in every
//! process; here there is no cache to map, and a mapping that is not
//! shared is the file read into the program's own memory, once in each.
//!
//! So a mapping of all of a file - from its start, at least as long as it
//! is - with no PROT_WRITE, MAP_SHARED or MAP_PRIVATE, of a file of
//! `least` bytes or more, is the file read once into the system's memory
//! (MEMF_SYSTEM: it outlives the program that read it) and handed to
//! every program that maps it after: one address space, the same address
//! in each. It is the file as it was when it was read - the file by its
//! full dos name, its size, its date and its key, so that a file written
//! since is read again, into a mapping of its own; what was mapped of it
//! before stays as it was, as a MAP_PRIVATE copy would. It goes when the
//! last mapping of it does (munmap, or the program's end).
//!
//! Nothing keeps a program from writing over it: it is not to be, as
//! PROT_READ says, and mprotect refuses it PROT_WRITE (memory.zig).
//!
//! The table is the system's, found by the name of an exec semaphore, as
//! flock.zig's is. A program that finds the file being read by another
//! waits for it rather than reading it too.

const std = @import("std");
const rt = @import("poweros.zig");
const files = @import("files.zig");
const futex = @import("futex.zig");
const sdk = @import("sdk");
const exec = sdk.exec;
const dos = sdk.dos;

const page = 4096;

/// The least a file is to be shared: below it, the program's own copy
/// costs less than a name looked up for every mmap.
const least: usize = 64 * 1024;

/// The longest full name a shared file has; one longer is not shared.
const name_max = 256;

pub const Entry = struct {
    next: ?*Entry = null,
    /// Its mappings, of any program. The table's lock keeps it.
    refs: u32 = 1,
    /// 0 while the program that found it first reads it, 1 once it is
    /// read, 2 if that failed.
    state: u32 = 0,
    size: usize = 0,
    /// The file's bytes, on a page, in the block `raw` of `raw_len`; the
    /// rest of the last page nought.
    data: [*]u8 = undefined,
    raw: ?[*]u8 = null,
    raw_len: usize = 0,
    date: dos.DateStamp = .{},
    key: usize = 0,
    name: [name_max]u8 = @splat(0),
    name_len: usize = 0,
};

const table_name = "poweros-c mapfile 1";

const Table = struct {
    sem: exec.SignalSemaphore = .{},
    name: [24]u8 = @splat(0),
    lock: exec.Lock = undefined,
    entries: ?*Entry = null,
};

const memf = exec.MEMF_SYSTEM | exec.MEMF_CLEAR;
var table_found: ?*Table = null;

fn table() ?*Table {
    if (@atomicLoad(?*Table, &table_found, .acquire)) |t| return t;
    if (rt.sys.FindSemaphore(table_name)) |s| {
        const t: *Table = @fieldParentPtr("sem", s);
        @atomicStore(?*Table, &table_found, t, .release);
        return t;
    }
    const t: *Table = @ptrCast(@alignCast(rt.sys.AllocMem(@sizeOf(Table), memf) orelse return null));
    t.* = .{};
    @memcpy(t.name[0..table_name.len], table_name);
    t.sem.link.name = @ptrCast(&t.name);
    rt.sys.InitLock(&t.lock, "C mapfile", exec.LOCKORDER_DRIVER, 0);
    rt.sys.AddSemaphore(&t.sem);
    const first: *Table = @fieldParentPtr("sem", rt.sys.FindSemaphore(table_name).?);
    if (first != t) {
        rt.sys.RemSemaphore(&t.sem);
        rt.sys.FreeMem(@ptrCast(t), @sizeOf(Table));
    }
    @atomicStore(?*Table, &table_found, first, .release);
    return first;
}

fn same(e: *const Entry, name: []const u8, fib: *const dos.FileInfoBlock) bool {
    return e.size == fib.size and e.key == fib.disk_key and e.date.eql(fib.date) and
        std.ascii.eqlIgnoreCase(e.name[0..e.name_len], name);
}

/// The file open as `fd`, shared, if a mapping of `len` bytes at
/// `offset` is to be: the entry it is, held until `unmap`. Null for a
/// mapping that is the program's own (too small, a part of the file, a
/// file that is not one, or one that could not be read).
pub fn map(fd: isize, len: usize, offset: i64) ?*Entry {
    if (offset != 0) return null;
    const o = files.get(fd) orelse return null;
    if (o.kind != .file) return null;
    const fh = o.fh orelse return null;
    var fib: dos.FileInfoBlock = .{};
    if (!rt.dos.ExamineFH(fh, &fib)) return null;
    if (fib.size < least or len < fib.size or len > std.mem.alignForward(usize, @intCast(fib.size), page)) return null;
    var buffer: [name_max]u8 = @splat(0);
    if (!rt.dos.NameFromFH(fh, &buffer, name_max)) return null;
    const name = std.mem.sliceTo(&buffer, 0);
    if (name.len >= name_max) return null;
    const t = table() orelse return null;

    rt.sys.AcquireLock(&t.lock);
    var at = t.entries;
    const found: ?*Entry = while (at) |e| : (at = e.next) {
        if (@atomicLoad(u32, &e.state, .acquire) != 2 and same(e, name, &fib)) break e;
    } else null;
    if (found) |e| {
        e.refs += 1;
        rt.sys.ReleaseLock(&t.lock);
        // Read by the program that found it first: waited for.
        var nap: u64 = 1000;
        while (true) {
            switch (@atomicLoad(u32, &e.state, .acquire)) {
                1 => return e,
                2 => {
                    unmap(e);
                    return null;
                },
                else => {},
            }
            futex.sleep(nap);
            nap = @min(nap * 2, 20_000);
        }
    }
    const e: *Entry = @ptrCast(@alignCast(rt.sys.AllocMem(@sizeOf(Entry), memf) orelse {
        rt.sys.ReleaseLock(&t.lock);
        return null;
    }));
    e.* = .{ .size = @intCast(fib.size), .date = fib.date, .key = fib.disk_key, .name_len = name.len };
    @memcpy(e.name[0..name.len], name);
    e.next = t.entries;
    t.entries = e;
    rt.sys.ReleaseLock(&t.lock);

    const ok = load(e, fd);
    @atomicStore(u32, &e.state, if (ok) 1 else 2, .release);
    if (ok) return e;
    unmap(e);
    return null;
}

/// The file's bytes into the system's memory.
fn load(e: *Entry, fd: isize) bool {
    const size = std.mem.alignForward(usize, e.size, page);
    const raw_len = size + page - 1;
    const raw: [*]u8 = @ptrCast(rt.sys.AllocMem(raw_len, exec.MEMF_SYSTEM) orelse return false);
    e.raw = raw;
    e.raw_len = raw_len;
    e.data = @ptrFromInt(std.mem.alignForward(usize, @intFromPtr(raw), page));
    var done: usize = 0;
    while (done < e.size) {
        const got = files.pread(fd, e.data + done, e.size - done, @intCast(done), false);
        if (got <= 0) {
            rt.log("mapfile: {s} could not be read at {d} ({d})", .{ e.name[0..e.name_len], done, got });
            return false;
        }
        done += @intCast(got);
    }
    @memset(e.data[e.size..size], 0);
    return true;
}

/// A mapping of `e` let go of: the last frees it.
pub fn unmap(e: *Entry) void {
    const t = table() orelse return;
    rt.sys.AcquireLock(&t.lock);
    e.refs -= 1;
    if (e.refs != 0) {
        rt.sys.ReleaseLock(&t.lock);
        return;
    }
    var link = &t.entries;
    while (link.*) |x| : (link = &x.next) {
        if (x == e) {
            link.* = e.next;
            break;
        }
    }
    rt.sys.ReleaseLock(&t.lock);
    if (e.raw) |raw| rt.sys.FreeMem(@ptrCast(raw), e.raw_len);
    rt.sys.FreeMem(@ptrCast(e), @sizeOf(Entry));
}
