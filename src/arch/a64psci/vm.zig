// SPDX-License-Identifier: MPL-2.0
//! The reservations' page tables (exec's ReserveAddress and the rest,
//! rom/libs/exec/vm/_vm.zig): the 48-bit address space past start.S's
//! identity map, which is level-0 entry 0 (the first 512 GiB). The window
//! is the rest of the lower half that Linux gives a program, from 512 GiB
//! to 128 TiB: level-0 entries 1 to 255, empty at boot.
//!
//! **A reservation's tables** are made as it needs them: a level-1 table
//! for each 512 GiB of the window it is in, a level-2 table for each GiB,
//! its entries 2 MiB granules. A GiB whose granules are all alike and
//! have no memory is one level-1 entry, invalid, and has no level-2 table
//! - a page process's reservations are terabytes, 4 KiB of table a GiB -
//! until something in it differs; a granule whose pages are all alike and
//! have no memory is one entry, invalid; a granule with pages of
//! different access, or with memory, has a level-3 table of 4 KiB pages.
//!
//! **An invalid entry says what its pages may be used for** in the bits
//! the MMU leaves to software: bit 2 marks it reserved, bits 3 to 5 are
//! its access (VMA_READ, VMA_WRITE, VMA_EXEC). A page with access and no
//! memory gets a zeroed page of exec's pool when it is first touched: the
//! translation fault it takes comes here (`fault`), which maps the page
//! and has the instruction run again. Any other fault in the window - no
//! access, a write to a page that may only be read - goes on to the task's
//! trap code.
//!
//! **A page MapAddress gave a caller's memory** is valid with SW_FOREIGN
//! set: released, discarded or given VMA_NONE it is let go of like any
//! other, but its memory is not the pool's and does not go there.
//!
//! **One lock** keeps the tables (LOCKF_INTERRUPT: a fault takes it). A
//! table or a page is put where nothing was: no TLB holds an invalid
//! entry, so it needs only to be seen (DSB ISHST). An entry that was valid
//! is made invalid first and the TLBs of every core told (TLBI VAE1IS -
//! the cores are one inner-shareable domain), and only then written anew,
//! as the architecture asks (break-before-make). A call from a task takes
//! the pages it needs before it takes the lock, since exec's memory lock
//! may not be taken under it, and gives back the pages it freed after.

const std = @import("std");
const sdk = @import("sdk");
const exec = @import("../../rom/libs/exec/exec.zig");
const ExecBase = @import("../../rom/libs/exec/exec_base.zig").ExecBase;
const VMA_READ = sdk.exec.VMA_READ;
const VMA_WRITE = sdk.exec.VMA_WRITE;
const VMA_EXEC = sdk.exec.VMA_EXEC;

extern var a64_page_l0: [512]u64;

const gib: usize = 1 << 30;
const granule: usize = 2 << 20;
pub const page: usize = 4096;
const l0_span: usize = 512 * gib;
const window_first = 1;
const window_last = 255;
pub const window_base: usize = window_first * l0_span;
pub const window_size: usize = (window_last + 1 - window_first) * l0_span;

const DESC_VALID: u64 = 1;
const DESC_TABLE: u64 = 3;
const DESC_PAGE: u64 = 3;
const ADDRESS: u64 = 0x0000_FFFF_FFFF_F000;
/// A page: accessed, inner shareable, normal write-back (MAIR index 1).
const ATTR_PAGE: u64 = (1 << 10) | (3 << 8) | (1 << 2) | DESC_PAGE;
/// AP[2]: read-only.
const ATTR_READONLY: u64 = 1 << 7;
/// PXN and UXN: no instruction fetched.
const ATTR_NOEXEC: u64 = (1 << 53) | (1 << 54);
const SW_RESERVED: u64 = 1 << 2;
const SW_ACCESS_SHIFT = 3;
/// A valid page's bit the MMU leaves to software: its memory is a
/// caller's (MapAddress), never the pool's, so letting go of the page
/// gives it to no one.
const SW_FOREIGN: u64 = 1 << 55;

var lock: sdk.exec.Lock = undefined;
var sys_base: *ExecBase = undefined;

fn reservedEntry(access: u32) u64 {
    return SW_RESERVED | (@as(u64, access) << SW_ACCESS_SHIFT);
}

fn accessOfInvalid(e: u64) u32 {
    return @truncate((e >> SW_ACCESS_SHIFT) & 7);
}

fn accessOfPage(e: u64) u32 {
    var a: u32 = VMA_READ;
    if (e & ATTR_READONLY == 0) a |= VMA_WRITE;
    if (e & ATTR_NOEXEC == 0) a |= VMA_EXEC;
    return a;
}

fn pageEntry(address: usize, access: u32) u64 {
    var e: u64 = @as(u64, address) | ATTR_PAGE;
    if (access & VMA_WRITE == 0) e |= ATTR_READONLY;
    if (access & VMA_EXEC == 0) e |= ATTR_NOEXEC;
    return e;
}

fn tableOf(e: u64) *[512]u64 {
    return @ptrFromInt(@as(usize, @intCast(e & ADDRESS)));
}

fn isTable(e: u64) bool {
    return e & 3 == DESC_TABLE;
}

/// The written entries seen by the walks of every core.
fn published() void {
    asm volatile ("dsb ishst\n isb" ::: .{ .memory = true });
}

/// The TLBs of every core told that the entry for `address` is gone - and
/// the walks' caches of the tables above it.
fn forget(address: usize) void {
    asm volatile (
        \\dsb ishst
        \\tlbi vae1is, %[page]
        \\dsb ish
        \\isb
        :
        : [page] "r" (address >> 12),
        : .{ .memory = true });
}

fn l0Index(address: usize) usize {
    return (address >> 39) & 511;
}

fn l1Index(address: usize) usize {
    return (address >> 30) & 511;
}

fn l2Index(address: usize) usize {
    return (address >> 21) & 511;
}

fn l3Index(address: usize) usize {
    return (address >> 12) & 511;
}

/// Exec's hook filled in: at boot, before anything is reserved. The
/// window's level-0 entries are empty from start.S.
pub fn init(base: *ExecBase) void {
    sys_base = base;
    base.iface().InitLock(&lock, "exec VM tables", sdk.exec.LOCKORDER_SYSTEM + 2, sdk.exec.LOCKF_INTERRUPT);
    exec.vm_hardware.* = .{
        .window_base = window_base,
        .window_size = window_size,
        .reserve = &reserve,
        .release = &release,
        .set_access = &setAccess,
        .discard = &discard,
        .map = &map,
    };
}

fn take() usize {
    return exec.vm.takePage(sys_base, false);
}

/// Pages a call takes before the lock and gives back after it.
const Spare = struct {
    pages: [2]usize = .{ 0, 0 },
    freed: [64]usize = undefined,
    n_freed: usize = 0,

    /// From a task: the pool's lock taken, as the tables' is (probeStack).
    fn fill(s: *Spare) bool {
        probeStack();
        for (&s.pages) |*p| if (p.* == 0) {
            p.* = take();
            if (p.* == 0) return false;
        };
        return true;
    }

    fn left(s: *const Spare) usize {
        var n: usize = 0;
        for (s.pages) |p| {
            if (p != 0) n += 1;
        }
        return n;
    }

    fn use(s: *Spare) usize {
        for (&s.pages) |*p| if (p.* != 0) {
            const got = p.*;
            p.* = 0;
            return got;
        };
        unreachable;
    }

    /// A page freed under the lock, given back once it is let go; false
    /// when the list is full and the caller should let go first.
    fn free(s: *Spare, address: usize) void {
        s.freed[s.n_freed] = address;
        s.n_freed += 1;
    }

    fn full(s: *const Spare) bool {
        return s.n_freed + 2 > s.freed.len;
    }

    fn flush(s: *Spare) void {
        probeStack();
        for (s.freed[0..s.n_freed]) |a| exec.vm.givePage(a);
        s.n_freed = 0;
    }

    fn done(s: *Spare) void {
        s.flush();
        for (&s.pages) |*p| if (p.* != 0) {
            exec.vm.givePage(p.*);
            p.* = 0;
        };
    }
};

/// Under the lock: the level-1 table of the 512 GiB `address` is in,
/// made with a spare page when there is none.
fn l1(address: usize, spare: ?*Spare) ?*[512]u64 {
    const e = &a64_page_l0[l0Index(address)];
    if (isTable(e.*)) return tableOf(e.*);
    const s = spare orelse return null;
    const t: *[512]u64 = @ptrFromInt(s.use());
    for (t) |*x| x.* = 0;
    published();
    e.* = @as(u64, @intFromPtr(t)) | DESC_TABLE;
    published();
    return t;
}

/// Under the lock: the level-2 table of the GiB `address` is in, made
/// with a spare page when there is none.
fn l2(address: usize, spare: ?*Spare) ?*[512]u64 {
    const t1 = l1(address, spare) orelse return null;
    const e = &t1[l1Index(address)];
    if (isTable(e.*)) return tableOf(e.*);
    const s = spare orelse return null;
    return l2From(e, s.use());
}

/// A GiB's level-2 table made of the zeroed page `t` - each granule what
/// the GiB's own entry says, where it is a reservation's - and put in
/// its level-1 entry `e`. Under the lock.
fn l2From(e: *u64, t: usize) *[512]u64 {
    const t2: *[512]u64 = @ptrFromInt(t);
    if (e.* & SW_RESERVED != 0) {
        for (t2) |*x| x.* = e.*;
    }
    published();
    e.* = @as(u64, t) | DESC_TABLE;
    published();
    return t2;
}

/// Under the lock: the level-1 entry of the GiB `address` is in, where
/// its 512 GiB has a table.
fn l1Entry(address: usize) ?*u64 {
    const e0 = a64_page_l0[l0Index(address)];
    if (!isTable(e0)) return null;
    return &tableOf(e0)[l1Index(address)];
}

/// Under the lock: the level-3 table of the granule `address` is in, made
/// - its pages what the granule's entry says - with a spare page when
/// there is none.
fn l3(address: usize, spare: ?*Spare) ?*[512]u64 {
    const t2 = l2(address, spare) orelse return null;
    const e = &t2[l2Index(address)];
    if (isTable(e.*)) return tableOf(e.*);
    const s = spare orelse return null;
    const t: *[512]u64 = @ptrFromInt(s.use());
    for (t) |*x| x.* = e.*;
    published();
    e.* = @as(u64, @intFromPtr(t)) | DESC_TABLE;
    published();
    return t;
}

/// Under the lock: the tables `l2(address, ...)` would make.
fn tablesNeeded(address: usize) usize {
    const e0 = a64_page_l0[l0Index(address)];
    if (!isTable(e0)) return 2;
    return if (isTable(tableOf(e0)[l1Index(address)])) 0 else 1;
}

fn reserve(base: *ExecBase, address: usize, size: usize) bool {
    _ = base;
    var at = address;
    const end = address + size;
    while (at < end) {
        var spare: Spare = .{};
        if (!spare.fill()) {
            spare.done();
            return false;
        }
        lock_acquire();
        while (at < end) {
            // A whole GiB: its level-1 entry, no level-2 table - its 512
            // GiB's level-1 table taken from the spares where it has none.
            if (at % gib == 0 and end - at >= gib) {
                if (!isTable(a64_page_l0[l0Index(at)]) and spare.left() == 0) break;
                if (l1(at, &spare)) |t1| {
                    const e1 = &t1[l1Index(at)];
                    if (!isTable(e1.*)) {
                        e1.* = reservedEntry(sdk.exec.VMA_NONE);
                        at += gib;
                        continue;
                    }
                } else break;
            }
            // A GiB with no table yet takes a spare page, and its 512 GiB
            // with none another: too few left, the lock let go and more
            // taken.
            if (tablesNeeded(at) > spare.left()) break;
            const t2 = l2(at, &spare).?;
            t2[l2Index(at)] = reservedEntry(sdk.exec.VMA_NONE);
            at += granule;
        }
        published();
        lock_release();
        spare.done();
    }
    return true;
}

fn lock_acquire() void {
    probeStack();
    sys_base.iface().AcquireLock(&lock);
}

/// Whether `address` is in the window.
pub fn inWindow(address: usize) bool {
    return address >= window_base and address < window_base + window_size;
}

/// The stack below here touched, on a stack in the window, before the
/// lock is taken: a fault on a page of it with the lock held - a call
/// from a C thread's stack going deeper than it had - would wait for
/// the lock its own fault needs. An exception's code has its pages
/// already (start.S); a task's call has them made now, with nothing
/// held.
pub fn probeStack() void {
    const sp = asm volatile ("mov %[sp], sp"
        : [sp] "=r" (-> usize),
    );
    if (!inWindow(sp)) return;
    var k: usize = 1;
    while (k <= probe_pages) : (k += 1) _ = @as(*volatile u8, @ptrFromInt(sp - k * page)).*;
}

/// How many pages below the stack pointer probeStack touches: more than
/// any of this file's code under the lock takes.
const probe_pages = 4;

fn lock_release() void {
    sys_base.iface().ReleaseLock(&lock);
}

fn release(base: *ExecBase, address: usize, size: usize) void {
    _ = base;
    var at = address;
    while (at < address + size) : (at += granule) {
        var spare: Spare = .{};
        // A GiB that is one entry: gone whole, or made a table to be cut.
        if (!spare.fill()) {
            spare.done();
            return;
        }
        lock_acquire();
        if (l1Entry(at)) |e1| if (!isTable(e1.*) and e1.* != 0) {
            if (at % gib == 0 and address + size - at >= gib) {
                e1.* = 0;
                lock_release();
                spare.done();
                at += gib - granule;
                continue;
            }
            _ = l2From(e1, spare.use());
        };
        if (l2(at, null)) |t2| {
            const e = &t2[l2Index(at)];
            if (isTable(e.*)) {
                const t3 = tableOf(e.*);
                // The granule's entry first: a walk finds nothing below it.
                e.* = 0;
                forget(at);
                for (t3, 0..) |*x, i| {
                    if (x.* & DESC_VALID != 0) {
                        forget(at + i * page);
                        const pa: usize = @intCast(x.* & ADDRESS);
                        const foreign = x.* & SW_FOREIGN != 0;
                        x.* = 0;
                        if (foreign) continue;
                        if (spare.full()) {
                            lock_release();
                            spare.flush();
                            lock_acquire();
                        }
                        spare.free(pa);
                    } else x.* = 0;
                }
                spare.free(@intFromPtr(t3));
            } else {
                e.* = 0;
            }
        }
        lock_release();
        spare.done();
    }
    freeEmptyTables(address, address + size);
}

/// The level-2 tables of `[start, end)`'s GiBs that a release left with no
/// entry given back, and a level-1 table with none: a page process's
/// terabytes of reservations would leave thousands of them, 4 KiB each,
/// after it ended. Every core's TLB forgets the walks through them.
fn freeEmptyTables(start: usize, end: usize) void {
    var at = std.mem.alignBackward(usize, start, gib);
    while (at < end) {
        var spare: Spare = .{};
        var freed = false;
        lock_acquire();
        // A 512 GiB's GiBs, as far as the range goes, under one hold.
        const l0_end = @min(std.mem.alignForward(usize, at + 1, l0_span), end);
        if (l1(at, null)) |t1| {
            while (at < l0_end) : (at += gib) {
                const e1 = &t1[l1Index(at)];
                if (!isTable(e1.*) or !allZero(tableOf(e1.*))) continue;
                const t2 = tableOf(e1.*);
                e1.* = 0;
                spare.free(@intFromPtr(t2));
                freed = true;
                if (spare.full()) break;
            }
            if (at >= l0_end and allZero(t1)) {
                a64_page_l0[l0Index(at - 1)] = 0;
                spare.free(@intFromPtr(t1));
                freed = true;
            }
        } else at = l0_end;
        if (freed) forgetAll();
        lock_release();
        spare.done();
    }
}

fn allZero(t: *const [512]u64) bool {
    for (t) |x| {
        if (x != 0) return false;
    }
    return true;
}

/// Every core's TLB emptied, walks and all: after a table is let go of.
fn forgetAll() void {
    asm volatile (
        \\dsb ishst
        \\tlbi vmalle1is
        \\dsb ish
        \\isb
        ::: .{ .memory = true });
}

/// `access` for the pages of `[address, address + size)`, all in one
/// granule; with `populate` their memory now.
fn setInGranule(address: usize, size: usize, access: u32, populate: bool) bool {
    const whole = address % granule == 0 and size == granule;
    var at = address;
    while (at < address + size) {
        var spare: Spare = .{};
        if (!spare.fill()) {
            spare.done();
            return false;
        }
        lock_acquire();
        const t2 = l2(at, &spare).?;
        const e2 = &t2[l2Index(at)];
        if (whole and !populate and !isTable(e2.*)) {
            // All of a granule with no memory: its one entry.
            e2.* = reservedEntry(access);
            lock_release();
            spare.done();
            return true;
        }
        const t3 = l3(at, &spare).?;
        while (at < address + size) : (at += page) {
            const x = &t3[l3Index(at)];
            if (x.* & DESC_VALID != 0) {
                if (access == sdk.exec.VMA_NONE) {
                    if (spare.full()) break;
                    const pa: usize = @intCast(x.* & ADDRESS);
                    const foreign = x.* & SW_FOREIGN != 0;
                    x.* = 0;
                    forget(at);
                    x.* = reservedEntry(access);
                    if (!foreign) spare.free(pa);
                } else if (accessOfPage(x.*) != access) {
                    const pa: usize = @intCast(x.* & ADDRESS);
                    const foreign = x.* & SW_FOREIGN;
                    x.* = 0;
                    forget(at);
                    x.* = pageEntry(pa, access) | foreign;
                }
            } else if (populate) {
                if (spare.pages[0] == 0 and spare.pages[1] == 0) break;
                x.* = pageEntry(spare.use(), access);
            } else {
                x.* = reservedEntry(access);
            }
        }
        published();
        lock_release();
        spare.done();
    }
    return true;
}

fn setAccess(base: *ExecBase, address: usize, size: usize, access: u32, populate: bool) bool {
    _ = base;
    var at = address;
    const end = address + size;
    while (at < end) {
        // A whole GiB that is one entry: its entry's access.
        if (at % gib == 0 and end - at >= gib and !populate) {
            lock_acquire();
            if (l1Entry(at)) |e1| if (!isTable(e1.*) and e1.* & SW_RESERVED != 0) {
                e1.* = reservedEntry(access);
                published();
                lock_release();
                at += gib;
                continue;
            };
            lock_release();
        }
        const next = @min(std.mem.alignForward(usize, at + 1, granule), end);
        if (!setInGranule(at, next - at, access, populate)) return false;
        at = next;
    }
    return true;
}

fn discard(base: *ExecBase, address: usize, size: usize) void {
    _ = base;
    var at = address;
    const end = address + size;
    while (at < end) {
        var spare: Spare = .{};
        lock_acquire();
        const t2 = l2(at, null) orelse {
            // A GiB that is one entry: no memory in it.
            lock_release();
            at = std.mem.alignForward(usize, at + 1, gib);
            continue;
        };
        const e2 = t2[l2Index(at)];
        if (!isTable(e2)) {
            // No memory in it to give back.
            lock_release();
            at = std.mem.alignForward(usize, at + 1, granule);
            continue;
        }
        const t3 = tableOf(e2);
        const next = @min(std.mem.alignForward(usize, at + 1, granule), end);
        while (at < next) : (at += page) {
            const x = &t3[l3Index(at)];
            if (x.* & DESC_VALID == 0) continue;
            if (spare.full()) break;
            const access = accessOfPage(x.*);
            const pa: usize = @intCast(x.* & ADDRESS);
            const foreign = x.* & SW_FOREIGN != 0;
            x.* = 0;
            forget(at);
            x.* = reservedEntry(access);
            if (!foreign) spare.free(pa);
        }
        lock_release();
        spare.done();
    }
}

/// The pages of `[address, address + size)` showing the caller's memory
/// from `memory`, with `access`: each entry made anew, what memory of the
/// pool's a page had given back.
fn map(base: *ExecBase, address: usize, size: usize, memory: usize, access: u32) bool {
    _ = base;
    var at = address;
    const end = address + size;
    while (at < end) {
        var spare: Spare = .{};
        if (!spare.fill()) {
            spare.done();
            return false;
        }
        lock_acquire();
        const t3 = l3(at, &spare).?;
        const next = @min(std.mem.alignForward(usize, at + 1, granule), end);
        while (at < next) : (at += page) {
            const x = &t3[l3Index(at)];
            if (x.* & DESC_VALID != 0) {
                if (x.* & SW_FOREIGN == 0) {
                    if (spare.full()) break;
                    spare.free(@intCast(x.* & ADDRESS));
                }
                x.* = 0;
                forget(at);
            }
            x.* = pageEntry(memory + (at - address), access) | SW_FOREIGN;
        }
        published();
        lock_release();
        spare.done();
    }
    return true;
}

/// A data or instruction abort at `address`: its page given memory when
/// it has the access the abort asked for and none yet. True when the
/// instruction is to run again; false for a fault the task's trap code
/// is to see. Called from the exception, on the core it was taken on.
pub fn fault(address: usize, esr: u64) bool {
    if (address < window_base or address >= window_base + window_size) return false;
    const class = (esr >> 26) & 0x3f;
    const status = esr & 0x3f;
    // A translation fault, at any level: an entry that is not there.
    if (status & 0x3c != 0x04) return false;
    const want: u32 = if (class == 0x20 or class == 0x21) VMA_EXEC else if (esr & (1 << 6) != 0) VMA_WRITE else VMA_READ;
    const handled = faultLocked(address, want);
    exec.vm.poke(sys_base);
    return switch (handled) {
        .mapped => true,
        .refused => false,
        // The pool empty for now: the instruction runs again, and faults
        // again until the refill task (signalled by `poke`) has grown it.
        .no_page => exec.vm.mayRefill(),
    };
}

/// What the window's tables hold, for C:memowners: the tables of each
/// level, and the pages with memory - the pool's, and callers' own
/// (MapAddress). Every table and every pool page is a page of exec's pool.
pub const Census = struct { l1: usize = 0, l2: usize = 0, l3: usize = 0, pages: usize = 0, foreign: usize = 0 };

pub fn census() Census {
    var c: Census = .{};
    lock_acquire();
    defer lock_release();
    for (a64_page_l0[window_first .. window_last + 1]) |e0| {
        if (!isTable(e0)) continue;
        c.l1 += 1;
        for (tableOf(e0)) |e1| {
            if (!isTable(e1)) continue;
            c.l2 += 1;
            for (tableOf(e1)) |e2| {
                if (!isTable(e2)) continue;
                c.l3 += 1;
                for (tableOf(e2)) |x| {
                    if (x & DESC_VALID == 0) continue;
                    if (x & SW_FOREIGN != 0) c.foreign += 1 else c.pages += 1;
                }
            }
        }
    }
    return c;
}

const Faulted = enum { mapped, refused, no_page };

/// The pages of `[low, high)` of a stack in the window given memory
/// where they have none, from the highest down: 0 when they all have it,
/// 1 when exec's pool ran out on the way (some may have it), 2 when one
/// may not be written - a guard, or no reservation's - and those below
/// it are left. From an exception (trap.zig).
pub fn backStack(low: usize, high: usize) u64 {
    if (high <= low or !inWindow(low) or !inWindow(high - 1)) return 2;
    var at = std.mem.alignBackward(usize, high - 1, page);
    const last = std.mem.alignBackward(usize, low, page);
    defer exec.vm.poke(sys_base);
    while (true) : (at -= page) {
        switch (faultLocked(at, VMA_WRITE)) {
            .mapped => {},
            .refused => return 2,
            .no_page => return if (exec.vm.mayRefill()) 1 else 2,
        }
        if (at == last) return 0;
    }
}

fn faultLocked(address: usize, want: u32) Faulted {
    lock_acquire();
    defer lock_release();
    const e0 = a64_page_l0[l0Index(address)];
    if (!isTable(e0)) return .refused;
    const e1 = &tableOf(e0)[l1Index(address)];
    if (!isTable(e1.*)) {
        // A GiB that is one entry: its level-2 table first.
        if (e1.* & SW_RESERVED == 0 or accessOfInvalid(e1.*) & want != want) return .refused;
        const t = exec.vm.takePage(sys_base, true);
        if (t == 0) return .no_page;
        _ = l2From(e1, t);
    }
    const e2 = &tableOf(e1.*)[l2Index(address)];
    var t3: *[512]u64 = undefined;
    if (isTable(e2.*)) {
        t3 = tableOf(e2.*);
    } else {
        if (e2.* & SW_RESERVED == 0 or accessOfInvalid(e2.*) & want != want) return .refused;
        const t = exec.vm.takePage(sys_base, true);
        if (t == 0) return .no_page;
        t3 = @ptrFromInt(t);
        for (t3) |*x| x.* = e2.*;
        published();
        e2.* = @as(u64, t) | DESC_TABLE;
    }
    const x = &t3[l3Index(address)];
    // Another core's fault on the same page mapped it meanwhile.
    if (x.* & DESC_VALID != 0) return if (accessOfPage(x.*) & want == want) .mapped else .refused;
    if (x.* & SW_RESERVED == 0) return .refused;
    const access = accessOfInvalid(x.*);
    if (access & want != want) return .refused;
    const p = exec.vm.takePage(sys_base, true);
    if (p == 0) return .no_page;
    x.* = pageEntry(p, access);
    published();
    return .mapped;
}
