// SPDX-License-Identifier: MIT
//! memfd_create: a file that is memory, which programs share by sending
//! its descriptor (unix.zig) - Ladybird's AnonymousBuffer, the bitmaps
//! and backing stores its processes hand each other.
//!
//! The memory is the system's (MEMF_SYSTEM), page-aligned, so that
//! another program can hold it after this one has ended. There is one
//! address space: mapping it with MAP_SHARED is its address, in every
//! program that maps it, and a mapping holds it as its open files do -
//! it goes when the last of them goes. MAP_PRIVATE is a copy.
//!
//! Its size is ftruncate's. Once it is mapped it is not moved, so it
//! grows only within what it was given (EBUSY past that). Its seals are
//! Linux's (F_ADD_SEALS, F_GET_SEALS): F_SEAL_SHRINK and F_SEAL_GROW are
//! kept to, F_SEAL_WRITE refuses writes through a descriptor.

const std = @import("std");
const sdk = @import("sdk");
const rt = @import("poweros.zig");
const files = @import("files.zig");
const errno = @import("errno.zig");
const E = errno.E;

const page = 4096;
pub const MFD_CLOEXEC = 1;
const MFD_ALLOW_SEALING = 2;

pub const F_ADD_SEALS = 1033;
pub const F_GET_SEALS = 1034;
const F_SEAL_SEAL = 1;
const F_SEAL_SHRINK = 2;
const F_SEAL_GROW = 4;
const F_SEAL_WRITE = 8;
const F_SEAL_FUTURE_WRITE = 16;
const EPERM = 1;
const EBUSY = 16;

pub const Shared = struct {
    /// Its holders: open files and mappings, of any program.
    refs: u32 = 1,
    /// Its mappings, of any program: while there are any it is not moved.
    maps: u32 = 0,
    size: usize = 0,
    /// The bytes it may have without moving, and where they are: `data`,
    /// on a page, in the block `raw` of `raw_len`.
    cap: usize = 0,
    data: ?[*]u8 = null,
    raw: ?[*]u8 = null,
    raw_len: usize = 0,
    seals: u32 = 0,
    lock: sdk.exec.Lock = undefined,
};

/// The size from which a memfd's memory is asked of what the machine's
/// devices reach first (MEMF_DMA): a picture's size - a backing store
/// that rtg.library may hand a display plane to read where it is (on the
/// Raspberry Pi 4, only the first GiB) - and other memory where there is
/// none of that left.
const picture_size = 1 << 20;

fn alloc(size: usize) ?struct { raw: [*]u8, raw_len: usize, data: [*]u8 } {
    const raw_len = size + page - 1;
    const flags = sdk.exec.MEMF_SYSTEM | sdk.exec.MEMF_CLEAR;
    const near = if (size >= picture_size) rt.sys.AllocMem(raw_len, flags | sdk.exec.MEMF_DMA) else null;
    const raw: [*]u8 = @ptrCast(near orelse rt.sys.AllocMem(raw_len, flags) orelse return null);
    const data: [*]u8 = @ptrFromInt(std.mem.alignForward(usize, @intFromPtr(raw), page));
    return .{ .raw = raw, .raw_len = raw_len, .data = data };
}

pub fn create(name: ?[*:0]const u8, flags: usize) isize {
    _ = name;
    if (flags & ~@as(usize, MFD_CLOEXEC | MFD_ALLOW_SEALING) != 0) return -E.INVAL;
    const block = rt.sys.AllocMem(@sizeOf(Shared), sdk.exec.MEMF_SYSTEM | sdk.exec.MEMF_CLEAR) orelse return -E.NOMEM;
    const s: *Shared = @ptrCast(@alignCast(block));
    s.* = .{ .seals = if (flags & MFD_ALLOW_SEALING != 0) 0 else F_SEAL_SEAL };
    rt.sys.InitLock(&s.lock, "C memfd", sdk.exec.LOCKORDER_DRIVER, 0);
    const o = files.newMemfd(s) orelse {
        rt.sys.FreeMem(block, @sizeOf(Shared));
        return -E.NOMEM;
    };
    const fd = files.install(o, 0, flags & MFD_CLOEXEC != 0);
    if (fd < 0) files.release(o);
    return fd;
}

pub fn retain(s: *Shared) void {
    _ = @atomicRmw(u32, &s.refs, .Add, 1, .monotonic);
}

pub fn release(s: *Shared) void {
    if (@atomicRmw(u32, &s.refs, .Sub, 1, .acq_rel) != 1) return;
    if (s.raw) |raw| rt.sys.FreeMem(@ptrCast(raw), s.raw_len);
    rt.sys.FreeMem(@ptrCast(s), @sizeOf(Shared));
}

pub fn truncate(s: *Shared, size: usize) isize {
    rt.sys.AcquireLock(&s.lock);
    defer rt.sys.ReleaseLock(&s.lock);
    if (size < s.size and s.seals & F_SEAL_SHRINK != 0) return -EPERM;
    if (size > s.size and s.seals & F_SEAL_GROW != 0) return -EPERM;
    if (size <= s.cap) {
        // Within what it has: the bytes past the end are nought again.
        if (size < s.size) @memset(s.data.?[size..s.size], 0);
        s.size = size;
        return 0;
    }
    if (@atomicLoad(u32, &s.maps, .acquire) != 0) {
        rt.log("a memfd mapped at {d} bytes cannot grow to {d}", .{ s.cap, size });
        return -EBUSY;
    }
    const cap = std.mem.alignForward(usize, size, page);
    const got = alloc(cap) orelse return -E.NOMEM;
    if (s.data) |old| @memcpy(got.data[0..s.size], old[0..s.size]);
    if (s.raw) |raw| rt.sys.FreeMem(@ptrCast(raw), s.raw_len);
    s.size = size;
    s.cap = cap;
    s.data = got.data;
    s.raw = got.raw;
    s.raw_len = got.raw_len;
    return 0;
}

pub fn sizeOf(s: *Shared) usize {
    return @atomicLoad(usize, &s.size, .acquire);
}

/// `len` bytes at `offset` into `buf`: how many, 0 at the end.
pub fn pread(s: *Shared, buf: [*]u8, len: usize, offset: u64) isize {
    rt.sys.AcquireLock(&s.lock);
    defer rt.sys.ReleaseLock(&s.lock);
    if (offset >= s.size) return 0;
    const n = @min(len, s.size - offset);
    @memcpy(buf[0..n], s.data.?[@intCast(offset)..][0..n]);
    return @intCast(n);
}

/// `len` bytes of `buf` at `offset`, growing it as a file grows.
pub fn pwrite(s: *Shared, buf: [*]const u8, len: usize, offset: u64) isize {
    if (len == 0) return 0;
    {
        rt.sys.AcquireLock(&s.lock);
        defer rt.sys.ReleaseLock(&s.lock);
        if (s.seals & (F_SEAL_WRITE | F_SEAL_FUTURE_WRITE) != 0) return -EPERM;
        if (offset + len <= s.size) {
            @memcpy(s.data.?[@intCast(offset)..][0..len], buf[0..len]);
            return @intCast(len);
        }
    }
    const t = truncate(s, @intCast(offset + len));
    if (t < 0) return t;
    rt.sys.AcquireLock(&s.lock);
    defer rt.sys.ReleaseLock(&s.lock);
    @memcpy(s.data.?[@intCast(offset)..][0..len], buf[0..len]);
    return @intCast(len);
}

pub fn addSeals(s: *Shared, seals: usize) isize {
    rt.sys.AcquireLock(&s.lock);
    defer rt.sys.ReleaseLock(&s.lock);
    if (s.seals & F_SEAL_SEAL != 0) return -EPERM;
    if (seals & ~@as(usize, 0x1f) != 0) return -E.INVAL;
    s.seals |= @intCast(seals);
    return 0;
}

pub fn getSeals(s: *Shared) isize {
    return @intCast(@atomicLoad(u32, &s.seals, .acquire));
}

/// A MAP_SHARED mapping of `len` bytes at `offset`: its address, held
/// until `unmap`.
pub fn map(s: *Shared, len: usize, offset: u64) isize {
    rt.sys.AcquireLock(&s.lock);
    defer rt.sys.ReleaseLock(&s.lock);
    if (offset + len > s.cap) {
        // Linux maps past the end, to fault where it is touched; here it
        // is all of it or nothing.
        rt.log("a memfd of {d} bytes mapped at {d} for {d}", .{ s.cap, offset, len });
        return -E.NXIO;
    }
    _ = @atomicRmw(u32, &s.maps, .Add, 1, .acq_rel);
    retain(s);
    return @intCast(@intFromPtr(s.data.?) + offset);
}

pub fn unmap(s: *Shared) void {
    _ = @atomicRmw(u32, &s.maps, .Sub, 1, .acq_rel);
    release(s);
}
