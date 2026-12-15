// SPDX-License-Identifier: MPL-2.0
//! Address space with no memory behind it: the reservations of
//! ReserveAddress, the access SetAddressAccess gives their pages, and the
//! memory a page gets when it is first touched (SINCE 1.53).
//!
//! **Exec's part** is what no machine changes: which ranges of the
//! machine's window are reserved - a list of ranges of whole VM_GRANULEs
//! (2 MiB), under `ranges_lock` - and the pool of pages the memory comes
//! from.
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
//! refill") is signalled to grow it again. A fault that finds it empty has
//! its instruction run again until the task has grown it - unless the
//! task found no memory, when the fault is the task's trap code's
//! (`mayRefill`). A call from a task grows it itself when it is empty. Pages given back go to the pool, zeroed, and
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
    /// The pages (on VM_PAGE) showing the caller's memory from `memory`,
    /// with `access`; their own memory back in the pool. Pages that show
    /// a caller's memory never give it to the pool. False when there was
    /// no memory for the tables, or the machine maps none.
    map: *const fn (base: *ExecBase, address: usize, size: usize, memory: usize, access: u32) bool = noMap,
};

fn noMap(_: *ExecBase, _: usize, _: usize, _: usize, _: u32) bool {
    return false;
}

fn noReserve(_: *ExecBase, _: usize, _: usize) bool {
    return false;
}
fn noRange(_: *ExecBase, _: usize, _: usize) void {}
fn noAccess(_: *ExecBase, _: usize, _: usize, _: u32, _: bool) bool {
    return false;
}

pub var vm_hardware: VmHardware = .{};

// --- Which ranges are reserved ------------------------------------------------

/// A reserved range: whole granules. The list is kept in address order,
/// a range never touching the next - two that would are one.
const Range = struct { start: usize, end: usize };

/// The most ranges the reservations make. A window of the 48-bit space
/// is too wide for a bit a granule; a list of ranges is as wide as what
/// is reserved in it.
const max_ranges = 1024;
var ranges: [max_ranges]Range = undefined;
var n_ranges: usize = 0;
var ranges_lock: exec.Lock = undefined;
var bits_ready = false;
var init_lock: u32 = 0;

fn windowEnd() usize {
    return vm_hardware.window_base + vm_hardware.window_size;
}

/// The first `size` bytes free at a multiple of `alignment`: its address.
fn findFree(size: usize, alignment: usize) ?usize {
    var gap_start = vm_hardware.window_base;
    var i: usize = 0;
    while (i <= n_ranges) : (i += 1) {
        const gap_end = if (i < n_ranges) ranges[i].start else windowEnd();
        const at = std.mem.alignForward(usize, gap_start, alignment);
        if (at <= gap_end and gap_end - at >= size) return at;
        if (i < n_ranges) gap_start = ranges[i].end;
    }
    return null;
}

/// `[start, end)` added to the list, joined to the ranges it touches.
/// False when the list is full.
fn addRange(start: usize, end: usize) bool {
    var i: usize = 0;
    while (i < n_ranges and ranges[i].end < start) i += 1;
    // ranges[i] is the first that ends at `start` or after it: free
    // space never overlaps, so it touches the new one or is past it.
    const joins_before = i < n_ranges and ranges[i].end == start;
    const next = if (joins_before) i + 1 else i;
    const joins_after = next < n_ranges and ranges[next].start == end;
    if (joins_before and joins_after) {
        ranges[i].end = ranges[next].end;
        removeAt(next);
    } else if (joins_before) {
        ranges[i].end = end;
    } else if (joins_after) {
        ranges[next].start = start;
    } else {
        if (n_ranges == max_ranges) return false;
        std.mem.copyBackwards(Range, ranges[i + 1 .. n_ranges + 1], ranges[i..n_ranges]);
        ranges[i] = .{ .start = start, .end = end };
        n_ranges += 1;
    }
    return true;
}

fn removeAt(i: usize) void {
    std.mem.copyForwards(Range, ranges[i .. n_ranges - 1], ranges[i + 1 .. n_ranges]);
    n_ranges -= 1;
}

/// The range that holds all of `[start, end)`: its index.
fn holding(start: usize, end: usize) ?usize {
    for (ranges[0..n_ranges], 0..) |r, i| {
        if (r.start <= start and end <= r.end) return i;
        if (r.start >= end) break;
    }
    return null;
}

/// `[start, end)`, all of it reserved, taken out of the list. False when
/// that would split a range and the list has no room for the second part.
fn cutRange(start: usize, end: usize) bool {
    const i = holding(start, end) orelse return false;
    const r = ranges[i];
    if (r.start == start and r.end == end) {
        removeAt(i);
    } else if (r.start == start) {
        ranges[i].start = end;
    } else if (r.end == end) {
        ranges[i].end = start;
    } else {
        if (n_ranges == max_ranges) return false;
        std.mem.copyBackwards(Range, ranges[i + 2 .. n_ranges + 1], ranges[i + 1 .. n_ranges]);
        ranges[i].end = start;
        ranges[i + 1] = .{ .start = end, .end = r.end };
        n_ranges += 1;
    }
    return true;
}

/// Whether `[address, address + size)` is in the window and all of it
/// reserved.
pub fn isReserved(address: usize, size: usize) bool {
    if (size == 0 or address < vm_hardware.window_base or address >= windowEnd() or windowEnd() - address < size) return false;
    sysLock(&ranges_lock);
    defer sysUnlock(&ranges_lock);
    return holding(address, address + size) != null;
}

// --- The pool of pages ---------------------------------------------------------

const page = exec.VM_PAGE;
/// The pool is grown back to this when the refill task runs, and the task
/// is signalled when a fault leaves less than half of it.
const high_water = 1024;
const low_water = high_water / 2;

const FreePage = struct { next: ?*FreePage };

/// How many of the pool's pages are free, for C:memowners: what the
/// pool holds and nothing is using - the pages it was grown with and
/// those given back, which it keeps.
pub fn freePages() usize {
    return @atomicLoad(usize, &free_count, .acquire);
}
var free_pages: ?*FreePage = null;
var free_count: usize = 0;
var pool_lock: exec.Lock = undefined;
var refill_task: ?*exec.Task = null;
var refill_mask: u32 = 0;
/// Set when the refill task found no memory to grow the pool with, cleared
/// when it grew it again: a fault that found the pool empty has its
/// instruction run again while this is clear (`mayRefill`).
var refill_failed = false;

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
    sys.InitLock(&ranges_lock, "exec VM reservations", exec.LOCKORDER_SYSTEM, 0);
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
            if (!grow(sys)) {
                @atomicStore(bool, &refill_failed, true, .release);
                break;
            }
            @atomicStore(bool, &refill_failed, false, .release);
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

/// Whether a fault that found the pool empty may wait for the refill task:
/// it has not run out of memory to grow the pool with. The fault then has
/// its instruction run again, and finds the pool grown.
pub fn mayRefill() bool {
    return refill_task != null and !@atomicLoad(bool, &refill_failed, .acquire);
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
    if (!ready(base) or size == 0 or size % exec.VM_GRANULE != 0 or size > vm_hardware.window_size) return null;
    // A size that is a power of two on a boundary of itself: a heap region
    // that finds its cells by their offset in it needs no more.
    const alignment: usize = if (isPowerOfTwo(size)) size else exec.VM_GRANULE;
    sysLock(&ranges_lock);
    const address = findFree(size, alignment) orelse {
        sysUnlock(&ranges_lock);
        return null;
    };
    const added = addRange(address, address + size);
    sysUnlock(&ranges_lock);
    if (!added) return null;
    if (!vm_hardware.reserve(base, address, size)) {
        vm_hardware.release(base, address, size);
        sysLock(&ranges_lock);
        _ = cutRange(address, address + size);
        sysUnlock(&ranges_lock);
        return null;
    }
    return @ptrFromInt(address);
}

pub fn release(base: *ExecBase, address: usize, size: usize) bool {
    if (!ready(base) or address % exec.VM_GRANULE != 0 or size % exec.VM_GRANULE != 0) return false;
    if (address < vm_hardware.window_base or address >= windowEnd() or windowEnd() - address < size) return false;
    // The tables emptied with the list's lock held (the tables' lock comes
    // after it): nothing is given the range before its pages are gone. A
    // middle given back with the list full stays reserved; its holder may
    // give it back with what is around it.
    sysLock(&ranges_lock);
    defer sysUnlock(&ranges_lock);
    if (!cutRange(address, address + size)) return false;
    vm_hardware.release(base, address, size);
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

pub fn map(base: *ExecBase, address: usize, size: usize, memory: usize, access: u32) bool {
    if (!ready(base) or address % page != 0 or size % page != 0 or memory % page != 0) return false;
    if (access & ~@as(u32, exec.VMA_READ | exec.VMA_WRITE | exec.VMA_EXEC) != 0 or access == exec.VMA_NONE) return false;
    // The block is memory of exec's lists: nothing in the window, where it
    // would be pages of a reservation.
    if (memory +% size < memory or (memory + size > vm_hardware.window_base and memory < windowEnd())) return false;
    if (!isReserved(address, size)) return false;
    return vm_hardware.map(base, address, size, memory, access | exec.VMA_READ);
}

pub fn discard(base: *ExecBase, address: usize, size: usize) bool {
    if (!ready(base) or address % page != 0 or size % page != 0) return false;
    if (!isReserved(address, size)) return false;
    vm_hardware.discard(base, address, size);
    return true;
}

test "free ranges are found on a boundary of their size, and joined" {
    const g = exec.VM_GRANULE;
    const w = 512 << 30;
    vm_hardware = .{ .window_base = w, .window_size = 255 << 39 };
    defer vm_hardware = .{};
    n_ranges = 0;
    try std.testing.expect(addRange(w, w + 3 * g));
    try std.testing.expectEqual(@as(?usize, w + 3 * g), findFree(5 * g, g));
    try std.testing.expectEqual(@as(?usize, w + 4 * g), findFree(4 * g, 4 * g));
    try std.testing.expectEqual(@as(?usize, w + (32 << 30)), findFree(32 << 30, 32 << 30));
    try std.testing.expect(addRange(w + 3 * g, w + 5 * g));
    try std.testing.expectEqual(@as(usize, 1), n_ranges);
    try std.testing.expect(cutRange(w + g, w + 2 * g));
    try std.testing.expectEqual(@as(usize, 2), n_ranges);
    try std.testing.expect(holding(w + g, w + 2 * g) == null);
    try std.testing.expect(holding(w + 2 * g, w + 5 * g) != null);
    try std.testing.expect(addRange(w + g, w + 2 * g));
    try std.testing.expectEqual(@as(usize, 1), n_ranges);
    n_ranges = 0;
    try std.testing.expect(addRange(w, w + vm_hardware.window_size));
    try std.testing.expectEqual(@as(?usize, null), findFree(g, g));
    n_ranges = 0;
}
