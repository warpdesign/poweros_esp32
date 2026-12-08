// SPDX-License-Identifier: MPL-2.0
//! Programs whose code every running copy shares: LoadSeg's way with a
//! file whose one segment starts with pages that are never written nor
//! relocated (the segment header's `shared_pages`), on a machine whose
//! reservations can show a block of memory at a second address (exec's
//! MapAddress).
//!
//! **What is kept**, once for each such file while a copy of it runs (a
//! `Program`, on `DosBase.programs`): the shared pages, read once into a
//! block of their own; the rest of the file's bytes as the file has them,
//! not relocated; and the relocations' offsets. The file is known again
//! by its handler, its key on the volume, its size and its date, so a
//! file written over since is read anew.
//!
//! **A copy** is a reservation of exec's: the shared pages shown at its
//! start (MapAddress, read and run), the rest pages of its own - the
//! bytes copied in from what is kept and relocated by the copy's base,
//! and the bss after them cleared pages as each is first touched. The
//! code finds its data at the distance it was linked at (an AArch64 ADRP
//! reaches it by pages), and every copy keeps that distance at its own
//! address. A second copy of a program of a hundred megabytes is then
//! its data copied and relocated, not the file read again.
//!
//! **Two loads at once** of a file not yet kept: the first reads it with
//! the Program's `ready` semaphore held, the second waits on it and takes
//! what the first read; one that failed to read leaves the second to load
//! the file the ordinary way.
//!
//! The Program goes when its last copy is unloaded: a program run once
//! and quit holds no memory after it.

const std = @import("std");
const sdk = @import("sdk");
const dos = sdk.dos;
const exec = sdk.exec;
const loadfile = dos.loadfile;
const SegList = dos.SegList;
const DosBase = @import("../dos_base.zig").DosBase;

const page = loadfile.SHARED_PAGE;
/// An address word, as wide as the loader checked the header says.
const Word = if (loadfile.native_word_size == 8) u64 else u32;

/// A file whose shared pages are in memory, and how many use it.
pub const Program = struct {
    next: ?*Program = null,
    /// Which file: its handler, its key there, its size and its date.
    handler: ?*exec.MsgPort,
    disk_key: usize,
    file_bytes: u64,
    date: dos.DateStamp,
    /// The copies running and the loads waiting for it to be read, under
    /// `programs_lock`.
    users: u32 = 1,
    /// Held by the load reading the file until it is read.
    ready: exec.SignalSemaphore = undefined,
    /// The read failed: nothing below is there.
    failed: bool = false,
    /// The block the shared pages are in, and where they start in it.
    shared_block: ?*anyopaque = null,
    shared_block_size: usize = 0,
    shared: [*]u8 = undefined,
    shared_len: usize = 0,
    /// The file's bytes after them, not relocated.
    rest: ?[*]u8 = null,
    rest_len: usize = 0,
    /// The relocations' offsets, each past the shared pages.
    relocs: ?[*]u32 = null,
    relocs_size: usize = 0,
    reloc_count: usize = 0,
    /// The segment's size in memory and the entry's offset in it.
    mem_size: u32 = 0,
    entry_offset: u32 = 0,
};

/// A running copy: its SegList first, the name the list of loaded files
/// calls it after it.
pub const Copy = struct {
    seg: SegList,
    next: ?*Copy = null,
    program: *Program,
    reservation: usize,
    reservation_size: usize,
    block_size: usize,
};

/// What `load` came to.
pub const Loaded = union(enum) {
    /// The copy, ready to run, on the list of loaded files.
    copy: *SegList,
    /// Not shared, and nothing read past the segment's header: the file
    /// is to be loaded the ordinary way.
    unshared,
    /// It could not be loaded; IoErr says why.
    failed,
};

/// The lists empty and their lock ready, for dos's init.
pub fn init(db: *DosBase) void {
    db.programs = null;
    db.copies = null;
    db.sys_base.InitSemaphore(&db.programs_lock);
}

/// A copy of the program whose file is `fh`, read to just past its one
/// segment's header `head`.
///
/// INPUTS:
/// - `db` - the library's base.
/// - `fh` - the load file, after the segment's header.
/// - `name` - the file's name, for the list of loaded files.
/// - `header` - the file's header.
/// - `head` - its one segment's header, with `shared_pages`.
pub fn load(db: *DosBase, fh: *dos.FileHandle, name: [*:0]const u8, header: *const loadfile.Header, head: loadfile.SegmentHeader) Loaded {
    const sys = db.sys_base;
    const dos_lib = db.iface();
    const shared_len = @as(usize, head.shared_pages) * page;
    if (head.kind != .code or shared_len == 0 or shared_len > head.file_size or head.file_size > head.mem_size) return .unshared;
    if (header.entry_offset >= head.mem_size) return .unshared;

    // Which file it is; a handler that can't say is one whose files are
    // not shared.
    const fib: *dos.FileInfoBlock = @ptrCast(@alignCast(sys.AllocMem(@sizeOf(dos.FileInfoBlock), exec.MEMF_CLEAR) orelse return .unshared));
    defer sys.FreeMem(fib, @sizeOf(dos.FileInfoBlock));
    if (!dos_lib.ExamineFH(fh, fib)) return .unshared;

    // The copy's address space first: a machine with none shares nothing.
    const total = std.mem.alignForward(usize, head.mem_size, page);
    const reservation_size = std.mem.alignForward(usize, total, exec.VM_GRANULE);
    const reservation: usize = @intFromPtr(sys.ReserveAddress(reservation_size, 0) orelse return .unshared);

    const program = find(db, fh.task, fib) orelse {
        _ = sys.ReleaseAddress(@ptrFromInt(reservation), reservation_size);
        return .unshared;
    };
    if (program.reading) {
        // This load reads it, the semaphore held.
        if (!read(db, fh, program.program, head, fib.size)) {
            program.program.failed = true;
            sys.ReleaseSemaphore(&program.program.ready);
            drop(db, program.program);
            _ = sys.ReleaseAddress(@ptrFromInt(reservation), reservation_size);
            return .failed;
        }
        program.program.entry_offset = header.entry_offset;
        sys.ReleaseSemaphore(&program.program.ready);
    } else {
        // Another load reads it: what it read, once it has.
        sys.ObtainSemaphoreShared(&program.program.ready);
        sys.ReleaseSemaphore(&program.program.ready);
        if (program.program.failed or program.program.mem_size != head.mem_size or program.program.shared_len != shared_len) {
            drop(db, program.program);
            _ = sys.ReleaseAddress(@ptrFromInt(reservation), reservation_size);
            return .unshared;
        }
    }
    const seg = start(db, program.program, reservation, reservation_size, total, name) orelse {
        drop(db, program.program);
        _ = sys.ReleaseAddress(@ptrFromInt(reservation), reservation_size);
        _ = dos_lib.SetIoErr(dos.ERROR_NO_FREE_STORE);
        return .failed;
    };
    return .{ .copy = seg };
}

const Found = struct { program: *Program, reading: bool };

/// The Program kept for the file, one more user of it; or a new one, its
/// `ready` held for the caller to read it into. Null when there is no
/// memory for one.
fn find(db: *DosBase, handler: ?*exec.MsgPort, fib: *const dos.FileInfoBlock) ?Found {
    const sys = db.sys_base;
    sys.ObtainSemaphore(&db.programs_lock);
    defer sys.ReleaseSemaphore(&db.programs_lock);
    var at = db.programs;
    while (at) |p| : (at = p.next) {
        if (p.handler == handler and p.disk_key == fib.disk_key and p.file_bytes == fib.size and p.date.eql(fib.date) and !p.failed) {
            p.users += 1;
            return .{ .program = p, .reading = false };
        }
    }
    const p: *Program = @ptrCast(@alignCast(sys.AllocMem(@sizeOf(Program), exec.MEMF_CLEAR) orelse return null));
    p.* = .{ .handler = handler, .disk_key = fib.disk_key, .file_bytes = fib.size, .date = fib.date };
    sys.InitSemaphore(&p.ready);
    sys.ObtainSemaphore(&p.ready);
    p.next = db.programs;
    db.programs = p;
    return .{ .program = p, .reading = true };
}

/// The file's segment read into `p`: the shared pages, the rest of its
/// bytes, and its relocations - every one past the shared pages, or the
/// file is damaged. False with IoErr set.
fn read(db: *DosBase, fh: *dos.FileHandle, p: *Program, head: loadfile.SegmentHeader, file_bytes: u64) bool {
    const sys = db.sys_base;
    const dos_lib = db.iface();
    const program = @import("_program.zig");
    const shared_len = @as(usize, head.shared_pages) * page;
    p.mem_size = head.mem_size;
    p.shared_len = shared_len;
    p.shared_block_size = shared_len + page;
    const block = sys.AllocMem(@intCast(p.shared_block_size), exec.MEMF_ANY) orelse return failed(db, dos.ERROR_NO_FREE_STORE);
    p.shared_block = block;
    p.shared = @ptrFromInt(std.mem.alignForward(usize, @intFromPtr(block), page));
    if (!program.readPieces(db, fh, p.shared[0..shared_len])) return failed(db, dos.ERROR_BAD_HUNK);
    p.rest_len = head.file_size - shared_len;
    if (p.rest_len != 0) {
        const rest: [*]u8 = @ptrCast(sys.AllocMem(@intCast(p.rest_len), exec.MEMF_ANY) orelse return failed(db, dos.ERROR_NO_FREE_STORE));
        p.rest = rest;
        if (!program.readPieces(db, fh, rest[0..p.rest_len])) return failed(db, dos.ERROR_BAD_HUNK);
    }
    const pad = loadfile.alignUp(head.file_size) - head.file_size;
    var skip: [loadfile.ALIGN]u8 = undefined;
    if (pad != 0 and !program.readAll(db, fh, skip[0..pad])) return failed(db, dos.ERROR_BAD_HUNK);

    // The relocations: no more offsets than the bytes left in the file.
    const header_bytes = @sizeOf(loadfile.Header) + @sizeOf(loadfile.SegmentHeader) + loadfile.alignUp(head.file_size);
    if (file_bytes < header_bytes) return failed(db, dos.ERROR_BAD_HUNK);
    const left: usize = @intCast(file_bytes - header_bytes);
    if (left / @sizeOf(u32) != 0) {
        p.relocs_size = left / @sizeOf(u32) * @sizeOf(u32);
        p.relocs = @ptrCast(@alignCast(sys.AllocMem(@intCast(p.relocs_size), exec.MEMF_ANY) orelse return failed(db, dos.ERROR_NO_FREE_STORE)));
    }
    const max = p.relocs_size / @sizeOf(u32);
    var g: u32 = 0;
    while (g < head.reloc_groups) : (g += 1) {
        const group = program.readValue(db, fh, loadfile.RelocGroup) orelse return failed(db, dos.ERROR_BAD_HUNK);
        if (group.target_segment != 0 or group.count > max - p.reloc_count) return failed(db, dos.ERROR_BAD_HUNK);
        const offsets = p.relocs.?[p.reloc_count..][0..group.count];
        if (!program.readPieces(db, fh, std.mem.sliceAsBytes(offsets))) return failed(db, dos.ERROR_BAD_HUNK);
        for (offsets) |offset| {
            if (offset < shared_len or head.mem_size < @sizeOf(Word) or offset > head.mem_size - @sizeOf(Word)) return failed(db, dos.ERROR_BAD_HUNK);
        }
        p.reloc_count += group.count;
    }
    // The shared pages were written through the data cache; each copy
    // runs them at an address of its own.
    sys.CacheClearE(@ptrCast(p.shared), @intCast(shared_len), exec.CACRF_ClearD | exec.CACRF_ClearI);
    _ = dos_lib.SetIoErr(0);
    return true;
}

fn failed(db: *DosBase, code: i32) bool {
    _ = db.iface().SetIoErr(code);
    return false;
}

/// A copy of `p` in the reservation: the shared pages shown at its start,
/// the rest copied in and relocated, its bss cleared pages; on the lists.
/// Null when there was no memory for it, with nothing of it left.
fn start(db: *DosBase, p: *Program, reservation: usize, reservation_size: usize, total: usize, name: [*:0]const u8) ?*SegList {
    const sys = db.sys_base;
    const dos_lib = db.iface();
    const base: [*]u8 = @ptrFromInt(reservation);
    if (!sys.MapAddress(base, p.shared_len, p.shared, exec.VMA_READ | exec.VMA_EXEC)) return null;
    // The pages the file's bytes reach, at once; the bss after them as
    // each is touched. Read, written and run, as a segment loaded into a
    // block is.
    const access = exec.VMA_READ | exec.VMA_WRITE | exec.VMA_EXEC;
    const file_end = std.mem.alignForward(usize, p.shared_len + p.rest_len, page);
    if (file_end > p.shared_len and !sys.SetAddressAccess(base + p.shared_len, file_end - p.shared_len, access | exec.VMF_POPULATE)) return null;
    if (total > file_end and !sys.SetAddressAccess(base + file_end, total - file_end, access)) return null;
    if (p.rest) |rest| @memcpy(base[p.shared_len..][0..p.rest_len], rest[0..p.rest_len]);
    if (p.relocs) |relocs| for (relocs[0..p.reloc_count]) |offset| {
        const word: *align(1) Word = @ptrCast(base + offset);
        word.* +%= @truncate(reservation);
    };

    const part = dos_lib.FilePart(name);
    var name_size: usize = 0;
    while (part[name_size] != 0) name_size += 1;
    name_size += 1;
    const block_size = @sizeOf(Copy) + name_size;
    const copy: *Copy = @ptrCast(@alignCast(sys.AllocMem(@intCast(block_size), exec.MEMF_CLEAR) orelse return null));
    const kept: [*]u8 = @as([*]u8, @ptrCast(copy)) + @sizeOf(Copy);
    @memcpy(kept[0..name_size], part[0..name_size]);
    copy.* = .{
        .seg = .{ .mem_size = p.mem_size, .kind = .code, .data = base, .run_address = base, .entry = @ptrCast(base + p.entry_offset) },
        .program = p,
        .reservation = reservation,
        .reservation_size = reservation_size,
        .block_size = block_size,
    };
    copy.seg.file.name = @ptrCast(kept);
    sys.CacheClearU();
    sys.CacheClearE(@ptrCast(base), @intCast(total), exec.CACRF_ClearI);

    sys.ObtainSemaphore(&db.programs_lock);
    copy.next = db.copies;
    db.copies = copy;
    sys.ReleaseSemaphore(&db.programs_lock);
    sys.AcquireLock(&db.code_lock);
    sys.AddTail(&db.loaded, &copy.seg.file);
    sys.ReleaseLock(&db.code_lock);
    _ = dos_lib.SetIoErr(0);
    return &copy.seg;
}

/// One user fewer of `p`; the last one frees it.
fn drop(db: *DosBase, p: *Program) void {
    const sys = db.sys_base;
    sys.ObtainSemaphore(&db.programs_lock);
    p.users -= 1;
    const last = p.users == 0;
    if (last) {
        var link = &db.programs;
        while (link.*) |at| : (link = &at.next) {
            if (at == p) {
                link.* = p.next;
                break;
            }
        }
    }
    sys.ReleaseSemaphore(&db.programs_lock);
    if (!last) return;
    if (p.shared_block) |b| sys.FreeMem(b, @intCast(p.shared_block_size));
    if (p.rest) |r| sys.FreeMem(r, @intCast(p.rest_len));
    if (p.relocs) |r| sys.FreeMem(r, @intCast(p.relocs_size));
    sys.FreeMem(p, @sizeOf(Program));
}

/// UnLoadSeg's part for a shared copy: true when `seg` was one, which is
/// then gone - its reservation given back and its Program let go of - and
/// off the list of loaded files already.
pub fn unload(db: *DosBase, seg: *SegList) bool {
    const sys = db.sys_base;
    sys.ObtainSemaphore(&db.programs_lock);
    var link = &db.copies;
    const copy = while (link.*) |at| : (link = &at.next) {
        if (&at.seg == seg) {
            link.* = at.next;
            break at;
        }
    } else null;
    sys.ReleaseSemaphore(&db.programs_lock);
    const c = copy orelse return false;
    _ = sys.ReleaseAddress(@ptrFromInt(c.reservation), c.reservation_size);
    drop(db, c.program);
    sys.FreeMem(c, @intCast(c.block_size));
    return true;
}
