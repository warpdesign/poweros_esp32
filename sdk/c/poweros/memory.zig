// SPDX-License-Identifier: MIT
//! mmap and its kin, from the program's memory pool. There is no virtual
//! memory to map: a mapping is a block of RAM, page-aligned as POSIX
//! promises (musl's malloc finds its bookkeeping by rounding an address
//! down to its page), cleared, and kept in a list until munmap gives it
//! back - or the program ends and the pool goes with it all.
//!
//! - an anonymous mapping is that block; a file's, MAP_PRIVATE, is a
//!   block the file's bytes are read into. A file mapped MAP_SHARED to be
//!   written is not had (ENODEV): what was written would not reach the
//!   file;
//! - protections are not had either: mprotect does nothing, and a page
//!   mapped PROT_NONE may be read and written as any;
//! - munmap gives a mapping back when it is given all of it; a part of
//!   one is kept until the rest goes with it;
//! - madvise's MADV_DONTNEED clears the pages, as Linux's next touch of
//!   them would find them; the rest of its advice is taken and ignored.
//!
//! brk is not had: musl's malloc then asks mmap for all it needs.
//!
//! **Reservations** are address space with no memory behind it, exec's
//! (ReserveAddress, SINCE exec 1.50) where the machine has a window for
//! them: an anonymous mmap of 2 MiB or more with MAP_NORESERVE - a
//! garbage collector's heap region, a WebAssembly memory and its guard.
//! Its pages have the access PROT_* gives them, and memory only once each
//! is touched; MAP_FIXED and mprotect inside it set their access,
//! madvise's MADV_DONTNEED and MADV_FREE take their memory back (the next
//! touch finds them zeroed), and munmap gives back the 2 MiB granules it
//! covers - all of a reservation or its head or tail - and takes the
//! rest's access away. A touch where there is no access is a fault. Where
//! the machine has no window, they are the pool's as any mapping.
//!
//! PROT_NONE alone is no reservation, nor is MAP_STACK: musl maps a
//! thread's stack PROT_NONE for its guard page, and a stack has to be
//! RAM - an exception's frame goes on it, and the kernel takes no
//! exception on a stack outside RAM.

const std = @import("std");
const rt = @import("poweros.zig");
const memfd = @import("memfd.zig");
const files = @import("files.zig");
const errno = @import("errno.zig");
const sdk = @import("sdk");
const dos = sdk.dos;
const E = errno.E;

pub const page = 4096;

const MAP_SHARED = 0x01;
const MAP_FIXED = 0x10;
const MAP_ANONYMOUS = 0x20;
const MAP_NORESERVE = 0x4000;
const MAP_STACK = 0x20000;
const PROT_WRITE = 0x2;
const MADV_FREE = 8;
const granule = sdk.exec.VM_GRANULE;
const MREMAP_MAYMOVE = 1;
const MADV_DONTNEED = 4;

const Mapping = struct {
    next: ?*Mapping,
    base: usize,
    len: usize,
    /// The pool's block the mapping is in, and its size.
    raw: [*]u8,
    raw_len: usize,
    /// A memfd's memory mapped with MAP_SHARED: the memfd's, held by the
    /// mapping, and no block of the pool's.
    shm: ?*memfd.Shared = null,
};

var mappings: ?*Mapping = null;
var lock: sdk.exec.SignalSemaphore = .{};

pub fn init() void {
    rt.sys.InitSemaphore(&lock);
}

fn obtain() void {
    rt.sys.ObtainSemaphore(&lock);
}

fn release() void {
    rt.sys.ReleaseSemaphore(&lock);
}

/// A new mapping of `len` bytes, rounded up to pages, cleared.
fn newMapping(len: usize) ?*Mapping {
    const size = std.mem.alignForward(usize, len, page);
    const raw_len = size + page - 1;
    const raw = rt.alloc(raw_len) orelse return null;
    const record: *Mapping = @ptrCast(@alignCast(rt.alloc(@sizeOf(Mapping)) orelse {
        rt.free(raw, raw_len);
        return null;
    }));
    const base = std.mem.alignForward(usize, @intFromPtr(raw), page);
    record.* = .{ .next = null, .base = base, .len = size, .raw = raw, .raw_len = raw_len };
    @memset(@as([*]u8, @ptrFromInt(base))[0..size], 0);
    obtain();
    record.next = mappings;
    mappings = record;
    release();
    return record;
}

fn freeMapping(m: *Mapping) void {
    if (m.shm) |shm| memfd.unmap(shm) else rt.free(m.raw, m.raw_len);
    rt.free(@ptrCast(m), @sizeOf(Mapping));
}

/// A memfd's memory, MAP_SHARED: where it is, in every program, kept on
/// the list for munmap to let go of.
fn mapShared(shm: *memfd.Shared, len: usize, offset: u64) isize {
    const at = memfd.map(shm, len, offset);
    if (at < 0) return at;
    const record: *Mapping = @ptrCast(@alignCast(rt.alloc(@sizeOf(Mapping)) orelse {
        memfd.unmap(shm);
        return -E.NOMEM;
    }));
    record.* = .{ .next = null, .base = @intCast(at), .len = std.mem.alignForward(usize, len, page), .raw = undefined, .raw_len = 0, .shm = shm };
    obtain();
    record.next = mappings;
    mappings = record;
    release();
    return at;
}

/// The program's end: the memfds it has mapped let go of. (The pool its
/// other mappings are in goes as a whole.)
pub fn endAll() void {
    releaseReservations();
    obtain();
    var at = mappings;
    mappings = null;
    release();
    while (at) |m| {
        at = m.next;
        if (m.shm) |shm| memfd.unmap(shm);
    }
}

/// The mapping `addr` is in, taken off the list when `unlink`.
fn find(addr: usize, unlink: bool) ?*Mapping {
    obtain();
    defer release();
    var link = &mappings;
    while (link.*) |m| : (link = &m.next) {
        if (addr >= m.base and addr < m.base + m.len) {
            if (unlink) link.* = m.next;
            return m;
        }
    }
    return null;
}

/// Where the mapping `addr` is in starts.
pub fn mappingBase(addr: usize) ?usize {
    const m = find(addr, false) orelse return null;
    return m.base;
}

// --- Reservations ------------------------------------------------------------------

const Reservation = struct {
    next: ?*Reservation,
    base: usize,
    len: usize,
};

var reservations: ?*Reservation = null;

/// The reservation all of `[addr, addr + len)` is in.
fn findReservation(addr: usize, len: usize) ?*Reservation {
    obtain();
    defer release();
    var at = reservations;
    while (at) |r| : (at = r.next) {
        if (addr >= r.base and addr + len <= r.base + r.len) return r;
    }
    return null;
}

fn vmAccess(prot: usize) u32 {
    return @truncate(prot & 7); // PROT_READ, PROT_WRITE, PROT_EXEC are VMA_*'s
}

/// A reservation of `len`, its pages `prot`: its address, or null where
/// exec has none to give (and the pool's mapping does instead).
fn reserve(len: usize, prot: usize) ?usize {
    const size = std.mem.alignForward(usize, len, granule);
    const at = rt.sys.ReserveAddress(size, 0) orelse return null;
    if (prot != 0 and !rt.sys.SetAddressAccess(at, std.mem.alignForward(usize, len, page), vmAccess(prot))) {
        _ = rt.sys.ReleaseAddress(at, size);
        return null;
    }
    const record: *Reservation = @ptrCast(@alignCast(rt.alloc(@sizeOf(Reservation)) orelse {
        _ = rt.sys.ReleaseAddress(at, size);
        return null;
    }));
    record.* = .{ .next = null, .base = @intFromPtr(at), .len = size };
    obtain();
    record.next = reservations;
    reservations = record;
    release();
    return record.base;
}

/// munmap inside a reservation: the granules it covers given back, the
/// rest of its pages' access taken away.
fn unmapReserved(r: *Reservation, addr: usize, len: usize) isize {
    const end = addr + std.mem.alignForward(usize, len, page);
    const first = std.mem.alignForward(usize, addr, granule);
    const last = std.mem.alignBackward(usize, end, granule);
    if (last > first) {
        if (!rt.sys.ReleaseAddress(@ptrFromInt(first), last - first)) return -E.INVAL;
        if (first > addr) _ = rt.sys.SetAddressAccess(@ptrFromInt(addr), first - addr, sdk.exec.VMA_NONE);
        if (end > last) _ = rt.sys.SetAddressAccess(@ptrFromInt(last), end - last, sdk.exec.VMA_NONE);
    } else {
        _ = rt.sys.SetAddressAccess(@ptrFromInt(addr), end - addr, sdk.exec.VMA_NONE);
    }
    obtain();
    defer release();
    if (last > first and first == r.base and last == r.base + r.len) {
        // All of it: the record goes.
        var link = &reservations;
        while (link.*) |x| : (link = &x.next) {
            if (x == r) {
                link.* = r.next;
                break;
            }
        }
        rt.free(@ptrCast(r), @sizeOf(Reservation));
    } else if (last > first and first == r.base) {
        r.len -= last - r.base;
        r.base = last;
    } else if (last > first and last == r.base + r.len) {
        r.len = first - r.base;
    }
    return 0;
}

pub fn mprotect(addr: usize, len: usize, prot: usize) isize {
    if (addr % page != 0) return -E.INVAL;
    const l = std.mem.alignForward(usize, len, page);
    if (l == 0) return 0;
    _ = findReservation(addr, l) orelse return 0;
    return if (rt.sys.SetAddressAccess(@ptrFromInt(addr), l, vmAccess(prot))) 0 else -E.NOMEM;
}

/// The program's end: its reservations given back.
fn releaseReservations() void {
    obtain();
    var at = reservations;
    reservations = null;
    release();
    while (at) |r| {
        at = r.next;
        _ = rt.sys.ReleaseAddress(@ptrFromInt(r.base), r.len);
        rt.free(@ptrCast(r), @sizeOf(Reservation));
    }
}

pub fn mmap(addr: usize, len: usize, prot: usize, flags: usize, fd: isize, offset: i64) isize {
    if (len == 0 or offset < 0 or @as(u64, @bitCast(offset)) % page != 0) return -E.INVAL;
    const anonymous = flags & MAP_ANONYMOUS != 0;
    if (anonymous and flags & (MAP_FIXED | MAP_STACK) == 0 and len >= granule and flags & MAP_NORESERVE != 0) {
        if (reserve(len, prot)) |at| return @intCast(at);
    }
    if (flags & MAP_FIXED != 0) if (findReservation(addr, len)) |_| {
        // New pages where the reservation's were: zeroed, with `prot`.
        if (addr % page != 0) return -E.INVAL;
        const l = std.mem.alignForward(usize, len, page);
        _ = rt.sys.DiscardAddress(@ptrFromInt(addr), l);
        if (anonymous) return if (rt.sys.SetAddressAccess(@ptrFromInt(addr), l, vmAccess(prot))) @intCast(addr) else -E.NOMEM;
        if (!rt.sys.SetAddressAccess(@ptrFromInt(addr), l, sdk.exec.VMA_WRITE)) return -E.NOMEM;
        const got = readInto(fd, @ptrFromInt(addr), len, offset);
        if (got < 0) return got;
        _ = rt.sys.SetAddressAccess(@ptrFromInt(addr), l, vmAccess(prot));
        return @intCast(addr);
    };
    if (!anonymous and flags & MAP_SHARED != 0) {
        const o = files.get(fd) orelse return -E.BADF;
        if (o.kind == .memfd) {
            if (flags & MAP_FIXED != 0) return -E.INVAL;
            return mapShared(o.shm.?, len, @bitCast(offset));
        }
        if (prot & PROT_WRITE != 0) return -E.NODEV;
    }
    if (flags & MAP_FIXED != 0) {
        // Only inside a mapping already made: anywhere else is no one's.
        const m = find(addr, false) orelse return -E.NOMEM;
        if (addr % page != 0 or addr + len > m.base + m.len) return -E.NOMEM;
        const at: [*]u8 = @ptrFromInt(addr);
        @memset(at[0..len], 0);
        if (!anonymous) {
            const got = readInto(fd, at, len, offset);
            if (got < 0) return got;
        }
        return @intCast(addr);
    }
    const m = newMapping(len) orelse return -E.NOMEM;
    if (!anonymous) {
        const got = readInto(fd, @ptrFromInt(m.base), len, offset);
        if (got < 0) {
            _ = find(m.base, true);
            freeMapping(m);
            return got;
        }
    }
    return @intCast(m.base);
}

/// A file's bytes from `offset`, as many as there are up to `len`.
fn readInto(fd: isize, at: [*]u8, len: usize, offset: i64) isize {
    const o = files.get(fd) orelse return -E.BADF;
    if (o.kind != .file and o.kind != .memfd) return -E.NODEV;
    var done: usize = 0;
    while (done < len) {
        const got = files.pread(fd, at + done, len - done, offset + @as(i64, @intCast(done)), false);
        if (got < 0) return got;
        if (got == 0) break;
        done += @intCast(got);
    }
    return @intCast(done);
}

pub fn munmap(addr: usize, len: usize) isize {
    if (addr % page != 0 or len == 0) return -E.INVAL;
    if (findReservation(addr, std.mem.alignForward(usize, len, page))) |r| return unmapReserved(r, addr, len);
    obtain();
    var link = &mappings;
    while (link.*) |m| : (link = &m.next) {
        if (m.base == addr and (m.shm != null or std.mem.alignForward(usize, len, page) >= m.len)) {
            link.* = m.next;
            release();
            freeMapping(m);
            return 0;
        }
    }
    release();
    return 0;
}

pub fn mremap(old: usize, old_len: usize, new_len: usize, flags: usize) isize {
    const m = find(old, false) orelse return -E.FAULT;
    if (m.base != old) return -E.INVAL;
    _ = old_len;
    if (std.mem.alignForward(usize, new_len, page) <= m.len) return @intCast(old);
    if (flags & MREMAP_MAYMOVE == 0) return -E.NOMEM;
    const n = newMapping(new_len) orelse return -E.NOMEM;
    @memcpy(@as([*]u8, @ptrFromInt(n.base))[0..m.len], @as([*]const u8, @ptrFromInt(m.base))[0..m.len]);
    _ = find(old, true);
    freeMapping(m);
    return @intCast(n.base);
}

pub fn madvise(addr: usize, len: usize, advice: usize) isize {
    if (findReservation(addr, std.mem.alignForward(usize, len, page))) |_| {
        // The pages' memory back to exec; the next touch finds them zeroed.
        if (advice == MADV_DONTNEED or advice == MADV_FREE) {
            if (addr % page != 0) return -E.INVAL;
            _ = rt.sys.DiscardAddress(@ptrFromInt(addr), std.mem.alignForward(usize, len, page));
        }
        return 0;
    }
    if (advice == MADV_DONTNEED) {
        if (find(addr, false) == null) return -E.NOMEM;
        @memset(@as([*]u8, @ptrFromInt(addr))[0..len], 0);
    }
    return 0;
}
