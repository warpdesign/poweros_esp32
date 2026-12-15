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
//!   file. One of all of a file, to be read, is the system's copy of it,
//!   read once and shared by every program that maps it (mapfile.zig);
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
//! covers - anywhere in a reservation, the last one with it when it
//! reaches where the mmap ended - and takes the rest's access away. A
//! touch where there is no access is a fault. Where
//! the machine has no window, they are the pool's as any mapping.
//!
//! **A thread's stack is one too**: an anonymous mmap of `stack_min` or
//! more with PROT_NONE, as musl maps a thread's stack before mprotect
//! lets its pages past the guard be written. Its memory is what the
//! thread touched - not the 8 MiB Ladybird asks of each - since the
//! kernel gives a window stack's pages memory as an exception's frame
//! needs them (a64psci's start.S), and its guard page is one: a thread
//! that runs into it faults rather than writing over what is below.
//! Where the machine has no window it is the pool's, RAM, as before.

const std = @import("std");
const rt = @import("poweros.zig");
const memfd = @import("memfd.zig");
const mapfile = @import("mapfile.zig");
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
    /// A file mapped to be read, shared with every program that maps it
    /// (mapfile.zig): its memory, held by the mapping.
    file: ?*mapfile.Entry = null,

    fn shared(m: *const Mapping) bool {
        return m.shm != null or m.file != null;
    }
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
    if (m.shm) |shm| memfd.unmap(shm) else if (m.file) |e| mapfile.unmap(e) else rt.free(m.raw, m.raw_len);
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

/// A file's mapping shared with every program's (mapfile.zig), kept on
/// the list for munmap to let go of.
fn mapFile(e: *mapfile.Entry, len: usize) isize {
    const record: *Mapping = @ptrCast(@alignCast(rt.alloc(@sizeOf(Mapping)) orelse {
        mapfile.unmap(e);
        return -E.NOMEM;
    }));
    record.* = .{ .next = null, .base = @intFromPtr(e.data), .len = std.mem.alignForward(usize, len, page), .raw = undefined, .raw_len = 0, .file = e };
    obtain();
    record.next = mappings;
    mappings = record;
    release();
    return @intCast(record.base);
}

/// With the variable CMEM set, what the program's memory was as it ends,
/// to the system log: of its reservations, how much has memory and how
/// much is address space only; its other mappings in its pool, and the
/// memfds it maps. A reservation's pages are counted from the page
/// tables, which a program can read: it runs at the kernel's level.
pub fn report() void {
    var value: [4]u8 = @splat(0);
    if (rt.dos.GetVar("CMEM", &value, value.len, 0) < 0) return;
    var reserved: usize = 0;
    var backed: usize = 0;
    var largest: usize = 0;
    obtain();
    var r = reservations;
    while (r) |x| : (r = x.next) {
        reserved += x.mapped_end - x.base;
        const here = memoryIn(x.base, x.mapped_end);
        backed += here;
        largest = @max(largest, here);
    }
    var pooled: usize = 0;
    var shared: usize = 0;
    var filed: usize = 0;
    var m = mappings;
    while (m) |x| : (m = x.next) {
        if (x.shm != null) shared += x.len else if (x.file != null) filed += x.len else pooled += x.len;
    }
    release();
    var program: [64]u8 = @splat(0);
    const name = if (rt.dos.GetProgramName(&program, program.len)) std.mem.span(rt.dos.FilePart(@ptrCast(&program))) else "?";
    rt.log("{s}: reserved {d}K, {d}K of it used (most {d}K), mapped {d}K, memfds {d}K, shared files {d}K", .{ name, reserved >> 10, backed >> 10, largest >> 10, pooled >> 10, shared >> 10, filed >> 10 });
}

/// How many bytes of `[start, end)` have memory: the page tables walked
/// (TTBR0_EL1's, the window's as a64psci's vm.zig makes them), past every
/// 512 GiB, GiB and 2 MiB with no table under it - a page process's
/// reservations are terabytes. Read as they are, unlocked: a count.
fn memoryIn(start: usize, end: usize) usize {
    const ttbr = asm volatile ("mrs %[t], ttbr0_el1"
        : [t] "=r" (-> u64),
    );
    const mask: u64 = 0x0000_FFFF_FFFF_F000;
    const l0: [*]const volatile u64 = @ptrFromInt(@as(usize, @intCast(ttbr & mask)));
    var total: usize = 0;
    var at = start;
    while (at < end) {
        const e0 = l0[(at >> 39) & 511];
        if (e0 & 3 != 3) {
            at = std.mem.alignForward(usize, at + 1, 1 << 39);
            continue;
        }
        const l1: [*]const volatile u64 = @ptrFromInt(@as(usize, @intCast(e0 & mask)));
        const e1 = l1[(at >> 30) & 511];
        if (e1 & 3 != 3) {
            at = std.mem.alignForward(usize, at + 1, 1 << 30);
            continue;
        }
        const l2: [*]const volatile u64 = @ptrFromInt(@as(usize, @intCast(e1 & mask)));
        const e2 = l2[(at >> 21) & 511];
        const next = @min(std.mem.alignForward(usize, at + 1, 1 << 21), end);
        if (e2 & 3 != 3) {
            at = next;
            continue;
        }
        const l3: [*]const volatile u64 = @ptrFromInt(@as(usize, @intCast(e2 & mask)));
        while (at < next) : (at += page) {
            if (l3[(at >> 12) & 511] & 1 != 0) total += page;
        }
    }
    return total;
}

/// The program's end: the memfds it has mapped let go of. (The pool its
/// other mappings are in goes as a whole.)
pub fn endAll() void {
    report();
    releaseReservations();
    obtain();
    var at = mappings;
    mappings = null;
    release();
    while (at) |m| {
        at = m.next;
        if (m.shm) |shm| memfd.unmap(shm);
        if (m.file) |e| mapfile.unmap(e);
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

/// Where the stack `addr` is in starts, its guard left out: a mapping's
/// base, or the reservation's first page past its guard.
pub fn stackBase(addr: usize) ?usize {
    if (mappingBase(addr)) |b| return b;
    const r = findReservation(addr, 1) orelse return null;
    return r.usable;
}

// --- Reservations ------------------------------------------------------------------

/// The granules of a reservation the program holds, `[base, base + len)`.
/// munmap of a part of one gives its granules back, and the record is cut
/// to what is left - two records when the middle went: a granule given
/// back is exec's again, another program's next, and the program's end
/// gives back only what its records still hold.
const Reservation = struct {
    next: ?*Reservation,
    base: usize,
    len: usize,
    /// Where what mmap was asked for ends: the rest of the last granule
    /// was never the program's, and goes with a munmap that reaches here.
    mapped_end: usize,
    /// Where its pages up to mapped_end were last let be used, past a
    /// guard below (a thread's stack): the stack's bottom (stackBase).
    usable: usize,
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
    record.* = .{ .next = null, .base = @intFromPtr(at), .len = size, .mapped_end = @intFromPtr(at) + std.mem.alignForward(usize, len, page), .usable = @intFromPtr(at) };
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
    const r_end = r.base + r.len;
    const first = std.mem.alignForward(usize, addr, granule);
    // Up to where mmap's length ended: the granule's rest goes with it.
    const last = if (end >= r.mapped_end) r_end else std.mem.alignBackward(usize, end, granule);
    if (last <= first) {
        _ = rt.sys.SetAddressAccess(@ptrFromInt(addr), end - addr, sdk.exec.VMA_NONE);
        return 0;
    }
    // A middle cut leaves two parts: the second's record made first, so
    // nothing is given back that the records would still claim.
    const tail: ?*Reservation = if (first > r.base and last < r_end) @ptrCast(@alignCast(rt.alloc(@sizeOf(Reservation)) orelse return -E.NOMEM)) else null;
    obtain();
    defer release();
    if (!rt.sys.ReleaseAddress(@ptrFromInt(first), last - first)) {
        if (tail) |t| rt.free(@ptrCast(t), @sizeOf(Reservation));
        return -E.INVAL;
    }
    if (first > addr) _ = rt.sys.SetAddressAccess(@ptrFromInt(addr), first - addr, sdk.exec.VMA_NONE);
    if (end > last and last < r_end) _ = rt.sys.SetAddressAccess(@ptrFromInt(last), end - last, sdk.exec.VMA_NONE);
    if (first == r.base and last == r_end) {
        // All of it: the record goes.
        var link = &reservations;
        while (link.*) |x| : (link = &x.next) {
            if (x == r) {
                link.* = r.next;
                break;
            }
        }
        rt.free(@ptrCast(r), @sizeOf(Reservation));
    } else if (first == r.base) {
        r.len = r_end - last;
        r.base = last;
        r.usable = @max(r.usable, last);
    } else if (last == r_end) {
        r.len = first - r.base;
        r.mapped_end = @min(r.mapped_end, first);
    } else {
        const t = tail.?;
        t.* = .{ .next = r.next, .base = last, .len = r_end - last, .mapped_end = r.mapped_end, .usable = @max(r.usable, last) };
        r.next = t;
        r.len = first - r.base;
        r.mapped_end = first;
    }
    return 0;
}

/// Whether `[addr, addr + len)` can be read: below the reservations'
/// window, memory the machine maps as it is; in it, a reservation of the
/// program's (whose pages may still be without access - not told apart).
pub fn readable(addr: usize, len: usize) bool {
    if (addr == 0 or addr +% len < addr) return false;
    if (addr + len <= window_base) return true;
    if (main_stack.len != 0 and addr >= main_stack.base and addr + len <= main_stack.base + main_stack.len) return true;
    return findReservation(addr, len) != null;
}

/// The main thread's stack, where the machine has a window (start.zig):
/// a reservation as a thread's stack is, its memory what `main` touched -
/// not the 8 MiB a program asks for. Its last `len` bytes, rounded to
/// pages, are the stack, and the page below them a guard. It is not on
/// the list: the program's end runs on it, and gives the reservations
/// back; the entry gives this one back once `main` is off it
/// (`releaseMainStack`).
pub const MainStack = struct { base: usize = 0, len: usize = 0, lower: usize = 0 };
var main_stack: MainStack = .{};

pub fn reserveMainStack(len: usize) ?usize {
    const usable = std.mem.alignForward(usize, len, page);
    const size = std.mem.alignForward(usize, usable + page, granule);
    const at = rt.sys.ReserveAddress(size, 0) orelse return null;
    const lower = @intFromPtr(at) + size - usable;
    if (!rt.sys.SetAddressAccess(@ptrFromInt(lower), usable, sdk.exec.VMA_READ | sdk.exec.VMA_WRITE)) {
        _ = rt.sys.ReleaseAddress(at, size);
        return null;
    }
    main_stack = .{ .base = @intFromPtr(at), .len = size, .lower = lower };
    return lower;
}

pub fn releaseMainStack() void {
    if (main_stack.len == 0) return;
    _ = rt.sys.ReleaseAddress(@ptrFromInt(main_stack.base), main_stack.len);
    main_stack = .{};
}

/// Where exec's reservations are made (a64psci's vm.zig): from 512 GiB.
const window_base: usize = 512 << 30;

pub fn mprotect(addr: usize, len: usize, prot: usize) isize {
    if (addr % page != 0) return -E.INVAL;
    const l = std.mem.alignForward(usize, len, page);
    if (l == 0) return 0;
    const r = findReservation(addr, l) orelse {
        // A file shared with other programs is theirs too.
        if (prot & PROT_WRITE != 0) if (find(addr, false)) |m| if (m.file != null) return -E.ACCES;
        return 0;
    };
    if (!rt.sys.SetAddressAccess(@ptrFromInt(addr), l, vmAccess(prot))) return -E.NOMEM;
    // Its pages let be used from here to the top: a stack above its guard.
    if (prot != 0 and addr + l >= r.mapped_end) r.usable = addr;
    return 0;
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

/// The least a PROT_NONE mmap is to be a reservation: musl's own threads'
/// stacks of 128 KiB are too small to be worth a granule of the window.
const stack_min: usize = 256 * 1024;

pub fn mmap(addr: usize, len: usize, prot: usize, flags: usize, fd: isize, offset: i64) isize {
    if (len == 0 or offset < 0 or @as(u64, @bitCast(offset)) % page != 0) return -E.INVAL;
    const anonymous = flags & MAP_ANONYMOUS != 0;
    const reservable = (len >= granule and flags & MAP_NORESERVE != 0) or (prot == 0 and len >= stack_min);
    if (anonymous and flags & (MAP_FIXED | MAP_STACK) == 0 and reservable) {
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
    if (!anonymous and prot & PROT_WRITE == 0 and flags & MAP_FIXED == 0) {
        if (mapfile.map(fd, len, offset)) |e| return mapFile(e, len);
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
        if (m.base == addr and (m.shared() or std.mem.alignForward(usize, len, page) >= m.len)) {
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
        const m = find(addr, false) orelse return -E.NOMEM;
        // Shared memory is as it was: Linux takes back only a process's
        // own pages, and a shared mapping's are the file's or the memfd's.
        if (m.shared()) return 0;
        @memset(@as([*]u8, @ptrFromInt(addr))[0..len], 0);
    }
    return 0;
}
