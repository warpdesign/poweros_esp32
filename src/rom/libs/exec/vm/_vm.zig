// SPDX-License-Identifier: MPL-2.0
//! Address space with no memory behind it: the reservations of
//! ReserveAddress, the access SetAddressAccess gives their pages, and the
//! memory a page gets when it is first touched (SINCE 1.53).
//!
//! **Exec's part** is what no machine changes: which ranges of the
//! machine's window are reserved - a bit for each VM_GRANULE (2 MiB) of
//! it, under `bits_lock` - and the pool of pages the memory comes from.
//! **The machine's part** (`vm_hardware`, which the kernel fills in) is
//! its page tables: what each page may be used for, and the memory mapped
//! at it. A machine without it has an empty window, and ReserveAddress
//! answers null there.
//!
//! **The pool** is pages of 4 KiB carved from blocks exec allocates
//! (VM_GRANULE and a page more, MEMF_SYSTEM), each zeroed before it is in
//! it. A fault - an exception, where exec's memory lock may not be taken -
//! takes its page from what the pool has (`takePage(true)`), under a lock
//! an exception may take; when that runs low a task of exec's ("exec VM
//! refill") is signalled to grow it again. A call from a task grows it
//! itself when it is empty. Pages given back go to the pool, zeroed, and
//! stay there: the pool keeps what it has had.

const std = @import("std");
const builtin = @import("builtin");
const sdk = @import("sdk");
const ExecBase = @import("../exec.zig").ExecBase;
const exec = sdk.exec;
const Sys = sdk.interface.exec.ExecBase;

/// What the machine does for reservations: its page tables. Each is
/// called from a task, but `fault`, which a data or instruction abort
/// calls.
pub const VmHardware = struct {
    /// The window reservations are made in; nothing where size is 0.
    window_base: usize = 0,
    window_size: usize = 0,
    /// The range (on VM_GRANULE) reserved, every page with no access.
    /// False when there was no memory for the tables.
    reserve: *const fn (base: *ExecBase, address: usize, size: usize) bool = noReserve,
    /// The range (on VM_GRANULE) no longer reserved, its pages' memory
    /// back in the pool.
    release: *const fn (base: *ExecBase, address: usize, size: usize) void = noRange,
    /// The pages' access (VMA_*); with `populate` their memory now.
    set_access: *const fn (base: *ExecBase, address: usize, size: usize, access: u32, populate: bool) bool = noAccess,
    /// The pages' memory back in the pool, their access kept.
    discard: *const fn (base: *ExecBase, address: usize, size: usize) void = noRange,
};

fn noReserve(_: *ExecBase, _: usize, _: usize) bool {
    return false;
}
fn noRange(_: *ExecBase, _: usize, _: usize) void {}
fn noAccess(_: *ExecBase, _: usize, _: usize, _: u32, _: bool) bool {
    return false;
}

pub var vm_hardware: VmHardware = .{};

// --- Which granules are reserved ----------------------------------------------

/// The most granules a window has: 256 GiB of 2 MiB.
const max_granules = 128 * 1024;
var reserved: [max_granules / 64]u64 = @splat(0);
var bits_lock: exec.Lock = undefined;
var bits_ready = false;
var init_lock: u32 = 0;

fn granules() usize {
    return @min(vm_hardware.window_size / exec.VM_GRANULE, max_granules);
}

fn isSet(i: usize) bool {
    return reserved[i / 64] & (@as(u64, 1) << @intCast(i % 64)) != 0;
}

fn setRange(first: usize, count: usize, on: bool) void {
    for (first..first + count) |i| {
        const bit = @as(u64, 1) << @intCast(i % 64);
        if (on) reserved[i / 64] |= bit else reserved[i / 64] &= ~bit;
    }
}

/// The first `count` granules free from a multiple of `align_granules`.
fn findFree(count: usize, align_granules: usize) ?usize {
    const n = granules();
    var at: usize = 0;
    while (at + count <= n) {
        var clear = true;
        var i = at;
        while (i < at + count) : (i += 1) {
            if (isSet(i)) {
                clear = false;
                break;
            }
        }
        if (clear) return at;
        // Past what was found set, on the next boundary.
        at = std.mem.alignForward(usize, i + 1, align_granules);
    }
    return null;
}

/// Whether `[address, address + size)` is in the window and every granule
/// of it reserved.
pub fn isReserved(address: usize, size: usize) bool {
    const base = vm_hardware.window_base;
    if (size == 0 or address < base or address - base + size > vm_hardware.window_size) return false;
    const first = (address - base) / exec.VM_GRANULE;
    const last = (address - base + size - 1) / exec.VM_GRANULE;
    sysLock(&bits_lock);
    defer sysUnlock(&bits_lock);
    for (first..last + 1) |i| if (!isSet(i)) return false;
    return true;
}

// --- The pool of pages ---------------------------------------------------------

const page = exec.VM_PAGE;
/// The pool is grown back to this when the refill task runs, and the task
/// is signalled when a fault leaves less than half of it.
const high_water = 1024;
const low_water = high_water / 2;

const FreePage = struct { next: ?*FreePage };
var free_pages: ?*FreePage = null;
var free_count: usize = 0;
var pool_lock: exec.Lock = undefined;
var refill_task: ?*exec.Task = null;
var refill_mask: u32 = 0;

var sys_base: ?*ExecBase = null;

fn sysLock(lock: *exec.Lock) void {
    sys_base.?.iface().AcquireLock(lock);
}

fn sysUnlock(lock: *exec.Lock) void {
    sys_base.?.iface().ReleaseLock(lock);
}

/// The locks made, and the refill task started: the first time a task asks.
fn ready(base: *ExecBase) bool {
    if (@atomicLoad(bool, &bits_ready, .acquire)) return true;
    if (vm_hardware.window_size == 0) return false;
    while (@cmpxchgWeak(u32, &init_lock, 0, 1, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
    defer @atomicStore(u32, &init_lock, 0, .release);
    if (bits_ready) return true;
    sys_base = base;
    const sys = base.iface();
    sys.InitLock(&bits_lock, "exec VM reservations", exec.LOCKORDER_SYSTEM, 0);
    // After the machine's tables' lock (LOCKORDER_SYSTEM + 2), which a
    // fault holds while it takes a page.
    sys.InitLock(&pool_lock, "exec VM pages", exec.LOCKORDER_SYSTEM + 3, exec.LOCKF_INTERRUPT);
    sys.BeginSystemMemory();
    refill_task = sys.CreateTask("exec VM refill", 20, &refillEntry, 0);
    sys.EndSystemMemory();
    @atomicStore(bool, &bits_ready, true, .release);
    return true;
}

fn refillEntry(sys: *Sys) callconv(.c) void {
    const sig = sys.AllocSignal(-1);
    if (sig < 0) return;
    @atomicStore(u32, &refill_mask, @as(u32, 1) << @intCast(sig), .release);
    while (true) {
        _ = sys.Wait(@atomicLoad(u32, &refill_mask, .acquire));
        while (@atomicLoad(usize, &free_count, .acquire) < high_water) {
            if (!grow(sys)) break;
        }
    }
}

/// Another block of pages in the pool, zeroed: from a task only.
fn grow(sys: *Sys) bool {
    const block_size = exec.VM_GRANULE + page;
    const block: [*]u8 = @ptrCast(sys.AllocMem(block_size, exec.MEMF_SYSTEM) orelse return false);
    const first = std.mem.alignForward(usize, @intFromPtr(block), page);
    const count = exec.VM_GRANULE / page;
    @memset(@as([*]u8, @ptrFromInt(first))[0 .. count * page], 0);
    var head: ?*FreePage = null;
    var tail: *FreePage = undefined;
    var i: usize = count;
    while (i > 0) {
        i -= 1;
        const p: *FreePage = @ptrFromInt(first + i * page);
        p.next = head;
        if (head == null) tail = p;
        head = p;
    }
    sysLock(&pool_lock);
    tail.next = free_pages;
    free_pages = head;
    free_count += count;
    sysUnlock(&pool_lock);
    return true;
}

/// A zeroed page: its address (physical and virtual are one where the
/// pool's memory is). From a fault (`in_exception`) only what the pool has;
/// from a task the pool grown when it is empty. 0 when there is none.
pub fn takePage(base: *ExecBase, in_exception: bool) usize {
    while (true) {
        sysLock(&pool_lock);
        if (free_pages) |p| {
            free_pages = p.next;
            free_count -= 1;
            sysUnlock(&pool_lock);
            p.next = null; // the page zeroed whole again
            return @intFromPtr(p);
        }
        sysUnlock(&pool_lock);
        if (in_exception or !grow(base.iface())) return 0;
    }
}

/// The refill task told when the pool runs low: after a fault took its
/// pages, with no lock held.
pub fn poke(base: *ExecBase) void {
    if (@atomicLoad(usize, &free_count, .acquire) >= low_water) return;
    const mask = @atomicLoad(u32, &refill_mask, .acquire);
    if (mask != 0) if (refill_task) |t| base.iface().Signal(t, mask);
}

/// A page back in the pool, zeroed here: from a task only.
pub fn givePage(address: usize) void {
    @memset(@as([*]u8, @ptrFromInt(address))[0..page], 0);
    const p: *FreePage = @ptrFromInt(address);
    sysLock(&pool_lock);
    p.next = free_pages;
    free_pages = p;
    free_count += 1;
    sysUnlock(&pool_lock);
}

// --- The calls -------------------------------------------------------------------

fn isPowerOfTwo(n: usize) bool {
    return n != 0 and n & (n - 1) == 0;
}

pub fn reserve(base: *ExecBase, size: usize, flags: u32) ?*anyopaque {
    _ = flags;
    if (!ready(base) or size == 0 or size % exec.VM_GRANULE != 0) return null;
    const count = size / exec.VM_GRANULE;
    if (count > granules()) return null;
    // A size that is a power of two on a boundary of itself: a heap region
    // that finds its cells by their offset in it needs no more.
    const align_granules: usize = if (isPowerOfTwo(count)) count else 1;
    sysLock(&bits_lock);
    const first = findFree(count, align_granules) orelse {
        sysUnlock(&bits_lock);
        return null;
    };
    setRange(first, count, true);
    sysUnlock(&bits_lock);
    const address = vm_hardware.window_base + first * exec.VM_GRANULE;
    if (!vm_hardware.reserve(base, address, size)) {
        vm_hardware.release(base, address, size);
        sysLock(&bits_lock);
        setRange(first, count, false);
        sysUnlock(&bits_lock);
        return null;
    }
    return @ptrFromInt(address);
}

pub fn release(base: *ExecBase, address: usize, size: usize) bool {
    if (!ready(base) or address % exec.VM_GRANULE != 0 or size % exec.VM_GRANULE != 0) return false;
    if (!isReserved(address, size)) return false;
    vm_hardware.release(base, address, size);
    const first = (address - vm_hardware.window_base) / exec.VM_GRANULE;
    sysLock(&bits_lock);
    setRange(first, size / exec.VM_GRANULE, false);
    sysUnlock(&bits_lock);
    return true;
}

pub fn setAccess(base: *ExecBase, address: usize, size: usize, access: u32) bool {
    if (!ready(base) or address % page != 0 or size % page != 0) return false;
    if (access & ~@as(u32, exec.VMA_READ | exec.VMA_WRITE | exec.VMA_EXEC | exec.VMF_POPULATE) != 0) return false;
    if (!isReserved(address, size)) return false;
    var a = access & (exec.VMA_READ | exec.VMA_WRITE | exec.VMA_EXEC);
    if (a & (exec.VMA_WRITE | exec.VMA_EXEC) != 0) a |= exec.VMA_READ;
    return vm_hardware.set_access(base, address, size, a, access & exec.VMF_POPULATE != 0 and a != exec.VMA_NONE);
}

pub fn discard(base: *ExecBase, address: usize, size: usize) bool {
    if (!ready(base) or address % page != 0 or size % page != 0) return false;
    if (!isReserved(address, size)) return false;
    vm_hardware.discard(base, address, size);
    return true;
}

test "free granules are found on a boundary of the size" {
    vm_hardware = .{ .window_base = 256 << 30, .window_size = 256 << 30 };
    defer vm_hardware = .{};
    reserved = @splat(0);
    setRange(0, 3, true);
    try std.testing.expectEqual(@as(?usize, 3), findFree(5, 1));
    try std.testing.expectEqual(@as(?usize, 4), findFree(4, 4));
    try std.testing.expectEqual(@as(?usize, 16384), findFree(16384, 16384));
    setRange(0, granules(), true);
    try std.testing.expectEqual(@as(?usize, null), findFree(1, 1));
    reserved = @splat(0);
}
