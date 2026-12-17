// SPDX-License-Identifier: MIT
//! File descriptors: a table of the program's open files, each a dos
//! handle - or a lock, for a directory - with what POSIX keeps of an
//! open file besides (its access mode, O_APPEND).
//!
//! 0, 1 and 2 are the process's input, output and error output (`Input`,
//! `Output`, `ErrorOutput`; the output, for a process without an error
//! output), which are the shell's and are never closed here. A program
//! without an input reads nothing from 0; one without an output writes
//! to 1 and 2 into nothing, and is told it all went.
//!
//! As POSIX has it, `dup` makes a second descriptor for the same open
//! file: one `Open`, counted, closed with its last descriptor. The table
//! has `max_fds`; whatever is open when the program ends is closed then.

const std = @import("std");
const sdk = @import("sdk");
const rt = @import("poweros.zig");
const paths = @import("paths.zig");
const errno = @import("errno.zig");
const futex = @import("futex.zig");
const dos = sdk.dos;
const E = errno.E;
const randomBytes = @import("syscall.zig").getrandom;
const sockets = @import("sockets.zig");
const events = @import("events.zig");
const unix = @import("unix.zig");
const memfd = @import("memfd.zig");
const epoll = @import("epoll.zig");

/// Linux's own soft limit: a browser's network process holds a socket and
/// a pipe or two for every request in flight, and a busy page has hundreds.
pub const max_fds = 1024;

// open's flags, as musl's AArch64 has them.
pub const O_ACCMODE = 0o3;
pub const O_RDONLY = 0;
pub const O_WRONLY = 1;
pub const O_RDWR = 2;
pub const O_CREAT = 0o100;
pub const O_EXCL = 0o200;
pub const O_TRUNC = 0o1000;
pub const O_APPEND = 0o2000;
pub const O_NONBLOCK = 0o4000;
pub const O_DIRECTORY = 0o40000;
pub const O_CLOEXEC = 0o2000000;
pub const O_PATH = 0o10000000;

pub const AT_FDCWD: isize = -100;

/// A dos handle that is a console, a pipe or NIL: (`stream`) or a file; a
/// directory's lock; or one of /dev's devices the layer is itself.
pub const Kind = enum { stream, file, dir, random, zero, socket, event, unix, memfd, epoll };

/// An open file, which one descriptor or more stand for.
pub const Open = struct {
    kind: Kind,
    fh: ?*dos.FileHandle = null,
    /// A directory's lock.
    lock: ?*dos.FileLock = null,
    /// O_ACCMODE, O_APPEND, O_NONBLOCK.
    flags: u32 = 0,
    refs: u32 = 1,
    /// A directory's walk (getdents64): its FileInfoBlock, whether
    /// Examine has started it, whether ExNext is through, and whether
    /// the block holds an entry not yet handed out.
    fib: ?*dos.FileInfoBlock = null,
    started: bool = false,
    done: bool = false,
    pending: bool = false,
    /// How many entries the walk has handed out: a d_off.
    entries: i64 = 0,
    /// A file's position when a seek put it past the end (`lseek`).
    beyond: ?i64 = null,
    /// A pipe's dos name (`pipe2`).
    name: ?[*:0]u8 = null,
    /// A socket's: bsdsocket.library's descriptor on the net task
    /// (sockets.zig), its family and type as the program gave them, and
    /// SO_RCVTIMEO and SO_SNDTIMEO in nanoseconds (0: none).
    sock: i32 = -1,
    domain: i32 = 0,
    sock_type: i32 = 0,
    rcvtimeo: u64 = 0,
    sndtimeo: u64 = 0,
    listening: bool = false,
    /// An eventfd's counter, and whether a read takes one of it
    /// (EFD_SEMAPHORE) rather than all (events.zig).
    count: u64 = 0,
    semaphore: bool = false,
    /// An AF_UNIX socket's endpoint (unix.zig).
    ep: ?*unix.Endpoint = null,
    /// A memfd's memory (memfd.zig), and the position in it.
    shm: ?*memfd.Shared = null,
    pos: u64 = 0,
    /// An epoll's list of descriptors (epoll.zig).
    epoll: ?*epoll.Set = null,
    /// Whether it holds a lock of flock's (flock.zig).
    flocked: bool = false,
};

// An open file, and what it keeps beside it, is the system's memory, not
// the program's pool: a descriptor sent to another program, or handed to a
// command, is held there after this program has ended.
fn sysAlloc(size: usize) ?[*]u8 {
    return @ptrCast(rt.sys.AllocMem(size, sdk.exec.MEMF_SYSTEM));
}

fn sysFree(block: [*]u8, size: usize) void {
    rt.sys.FreeMem(@ptrCast(block), size);
}

/// A memfd's open file (memfd.zig).
pub fn newMemfd(shm: *memfd.Shared) ?*Open {
    return newOpen(.{ .kind = .memfd, .shm = shm, .flags = O_RDWR });
}

/// An epoll's open file (epoll.zig).
pub fn newEpoll(set: *epoll.Set) ?*Open {
    return newOpen(.{ .kind = .epoll, .epoll = set, .flags = O_RDWR });
}

/// An AF_UNIX socket's open file (unix.zig).
pub fn newUnix(ep: *unix.Endpoint, flags: u32) ?*Open {
    return newOpen(.{ .kind = .unix, .ep = ep, .flags = O_RDWR | flags });
}

/// Whether `open` may be held by another program - sent in a message,
/// handed to a command: what it is is the system's, or dos's. A socket of
/// the net task's, an eventfd (a program's own futexes wake its readers)
/// and 0, 1 and 2 as the program was started with them are not.
pub fn transferable(open: *Open) bool {
    for (&streams) |*s| if (open == s) return false;
    return switch (open.kind) {
        .stream, .file, .dir, .random, .zero, .unix, .memfd => true,
        .socket, .event, .epoll => false,
    };
}

/// An eventfd's open file (events.zig).
pub fn newEvent(count: u64, semaphore: bool, flags: u32) ?*Open {
    return newOpen(.{ .kind = .event, .count = count, .semaphore = semaphore, .flags = O_RDWR | flags });
}

/// An open file for library socket `s`.
pub fn newSocket(s: i32, domain: i32, sock_type: i32, flags: u32) ?*Open {
    return newOpen(.{ .kind = .socket, .sock = s, .domain = domain, .sock_type = sock_type, .flags = flags });
}

// NB: In the data, not the bss: a shared program's bss gets each page as
//     it is first touched, and the table's are first touched under the
//     table's lock - every slot, by closeAll at the end. Out of memory, the
//     touch faults with the lock held, and the fault's handler then waits
//     holding it, which is a dead end for the machine, not the program's.
var table: [max_fds]?*Open linksection(".data") = @splat(null);
var cloexec: [max_fds]bool linksection(".data") = @splat(false);
var streams: [3]Open = undefined;
/// The table's lock: threads share it. A spinlock, held only while a
/// slot changes - closing a handle, which may wait, is done after.
var table_lock: sdk.exec.Lock = undefined;

pub fn init() void {
    rt.sys.InitLock(&table_lock, "C descriptors", sdk.exec.LOCKORDER_DRIVER, 0);
    const input = rt.dos.Input();
    const output = rt.dos.Output();
    const errors = rt.dos.ErrorOutput() orelse output;
    streams = .{
        .{ .kind = .stream, .fh = input, .flags = O_RDONLY },
        .{ .kind = .stream, .fh = output, .flags = O_WRONLY },
        .{ .kind = .stream, .fh = errors, .flags = O_WRONLY },
    };
    // Never closed: a count no close brings to nothing.
    for (&streams, 0..) |*s, i| {
        s.refs = 1 << 30;
        table[i] = s;
    }
    claimHandoff();
}

/// A pipe written to or an end of it closed: the polls that wait on it
/// told, in every program (unix.zig's registry) and in this one beside
/// its eventfds and sockets (events.zig).
fn pipeChanged() void {
    unix.pipeChanged();
    events.changed();
}

/// The name of the variable a command's descriptors beside 0, 1 and 2
/// are named by: the number of what the program that started it handed
/// it (unix.handOff, process.zig).
pub const handoff_var = "__POWEROS_FDS";

/// Whether `open` is an end of a pipe of pipe2's (a PIPE: channel, which
/// WaitForChar asks whether a READ would wait).
pub fn isPipe(open: *const Open) bool {
    return open.kind == .stream and open.fh != null and open.name != null;
}

/// The descriptors the program that started this one handed it, each on
/// its number; the variable taken away, so that neither the environment
/// nor a command this one starts sees it.
fn claimHandoff() void {
    var buf: [16]u8 = undefined;
    const got = rt.dos.GetVar(handoff_var, &buf, buf.len, dos.GVF_LOCAL_ONLY);
    if (got <= 0) return;
    _ = rt.dos.DeleteVar(handoff_var, dos.GVF_LOCAL_ONLY);
    const id = std.fmt.parseInt(u32, std.mem.sliceTo(buf[0..@intCast(got)], 0), 10) catch return;
    const h = unix.claim(id) orelse return;
    for (h.fds[0..h.count], h.opens[0..h.count]) |fd, o| {
        if (fd < 3 or fd >= max_fds or table[@intCast(fd)] != null) {
            release(o);
            continue;
        }
        table[@intCast(fd)] = o;
        cloexec[@intCast(fd)] = false;
    }
    unix.freeHandoff(h);
}

/// Whether `fd` is open and kept across an exec.
pub fn inheritable(fd: isize) bool {
    if (fd < 0 or fd >= max_fds) return false;
    rt.sys.AcquireLock(&table_lock);
    defer rt.sys.ReleaseLock(&table_lock);
    return table[@intCast(fd)] != null and !cloexec[@intCast(fd)];
}

/// The open file `fd` stands for.
pub fn get(fd: isize) ?*Open {
    if (fd < 0 or fd >= max_fds) return null;
    return @atomicLoad(?*Open, &table[@intCast(fd)], .acquire);
}

/// The lowest free descriptor from `from` on, standing for `open`.
pub fn install(open: *Open, from: usize, close_on_exec: bool) isize {
    rt.sys.AcquireLock(&table_lock);
    defer rt.sys.ReleaseLock(&table_lock);
    var fd = from;
    while (fd < max_fds) : (fd += 1) {
        if (table[fd] == null) {
            @atomicStore(?*Open, &table[fd], open, .release);
            cloexec[fd] = close_on_exec;
            return @intCast(fd);
        }
    }
    return -E.MFILE;
}

fn newOpen(o: Open) ?*Open {
    const block = sysAlloc(@sizeOf(Open)) orelse return null;
    const open: *Open = @ptrCast(@alignCast(block));
    open.* = o;
    return open;
}

/// One more holder of `open`: a descriptor, or a command it is lent to.
pub fn retain(open: *Open) void {
    _ = @atomicRmw(u32, &open.refs, .Add, 1, .monotonic);
}

/// A holder gone: the last closes the file.
pub fn release(open: *Open) void {
    if (@atomicRmw(u32, &open.refs, .Sub, 1, .acq_rel) != 1) return;
    @import("flock.zig").releaseOpen(open);
    const was_pipe = isPipe(open);
    if (open.fh) |fh| _ = rt.dos.Close(fh);
    // A pipe's end gone: the other end's poll sees it (its writer gone is
    // its end of file) at once.
    if (was_pipe) pipeChanged();
    if (open.kind == .socket) sockets.closeSocket(open.sock);
    if (open.ep) |ep| unix.closeEndpoint(ep);
    if (open.shm) |shm| memfd.release(shm);
    if (open.epoll) |set| epoll.freeSet(set);
    if (open.lock) |lock| rt.dos.UnLock(lock);
    if (open.fib) |fib| sysFree(@ptrCast(fib), @sizeOf(dos.FileInfoBlock));
    if (open.name) |name| sysFree(@ptrCast(name), std.mem.len(name) + 1);
    sysFree(@ptrCast(open), @sizeOf(Open));
}

/// The slot of `fd` emptied: what it held, or null.
fn takeSlot(fd: isize) ?*Open {
    if (fd < 0 or fd >= max_fds) return null;
    rt.sys.AcquireLock(&table_lock);
    defer rt.sys.ReleaseLock(&table_lock);
    const open = table[@intCast(fd)];
    @atomicStore(?*Open, &table[@intCast(fd)], null, .release);
    return open;
}

pub fn close(fd: isize) isize {
    const open = takeSlot(fd) orelse return -E.BADF;
    release(open);
    return 0;
}

pub fn closeAll() void {
    for (0..max_fds) |fd| _ = close(@intCast(fd));
}

pub fn dup(fd: isize, from: usize, close_on_exec: bool) isize {
    const open = get(fd) orelse return -E.BADF;
    retain(open);
    const new = install(open, from, close_on_exec);
    if (new < 0) release(open);
    return new;
}

pub fn dup3(fd: isize, to: isize, flags: usize) isize {
    const open = get(fd) orelse return -E.BADF;
    if (fd == to or to < 0 or to >= max_fds) return -E.INVAL;
    retain(open);
    rt.sys.AcquireLock(&table_lock);
    const old = table[@intCast(to)];
    @atomicStore(?*Open, &table[@intCast(to)], open, .release);
    cloexec[@intCast(to)] = flags & O_CLOEXEC != 0;
    rt.sys.ReleaseLock(&table_lock);
    if (old) |o| release(o);
    return to;
}

var pipe_count: u32 = 0;

/// pipe2: a channel of dos's PIPE: handler of its own, by a name no other
/// has (`PIPE:c-<pid>-<n>`), its writing end opened first, then its
/// reading end. A read waits while the writer holds its end and finds
/// the end once it has closed it. The name is kept, for a command's
/// errors sent there (`*>`, process.zig).
pub fn pipe2(fds: *[2]i32, flags: usize) isize {
    var name_buf: [48]u8 = undefined;
    const n = @atomicRmw(u32, &pipe_count, .Add, 1, .monotonic);
    const name = std.fmt.bufPrintZ(&name_buf, "PIPE:c-{d}-{d}", .{ rt.main_task.id, n }) catch return -E.NAMETOOLONG;
    const writer = rt.dos.Open(name, dos.MODE_NEWFILE) orelse return -errno.fromDos(rt.dos.IoErr());
    const reader = rt.dos.Open(name, dos.MODE_OLDFILE) orelse {
        const code = rt.dos.IoErr();
        _ = rt.dos.Close(writer);
        return -errno.fromDos(code);
    };
    const status: u32 = @truncate(flags & O_NONBLOCK);
    const r = newOpen(.{ .kind = .stream, .fh = reader, .flags = O_RDONLY | status, .name = copyName(name) });
    const w = newOpen(.{ .kind = .stream, .fh = writer, .flags = O_WRONLY | status, .name = copyName(name) });
    if (r == null or w == null) {
        if (r) |o| release(o) else _ = rt.dos.Close(reader);
        if (w) |o| release(o) else _ = rt.dos.Close(writer);
        return -E.NOMEM;
    }
    const close_on_exec = flags & O_CLOEXEC != 0;
    const rfd = install(r.?, 0, close_on_exec);
    if (rfd < 0) {
        release(r.?);
        release(w.?);
        return rfd;
    }
    const wfd = install(w.?, 0, close_on_exec);
    if (wfd < 0) {
        _ = close(rfd);
        release(w.?);
        return wfd;
    }
    fds.* = .{ @intCast(rfd), @intCast(wfd) };
    return 0;
}

fn copyName(name: []const u8) ?[*:0]u8 {
    const block = sysAlloc(name.len + 1) orelse return null;
    @memcpy(block[0..name.len], name);
    block[name.len] = 0;
    return @ptrCast(block);
}

pub fn fcntl(fd: isize, cmd: usize, arg: usize) isize {
    const open = get(fd) orelse return -E.BADF;
    const i: usize = @intCast(fd);
    return switch (cmd) {
        0 => dup(fd, arg, false), // F_DUPFD
        1030 => dup(fd, arg, true), // F_DUPFD_CLOEXEC
        1 => @intFromBool(cloexec[i]), // F_GETFD
        2 => blk: { // F_SETFD
            cloexec[i] = arg & 1 != 0;
            break :blk 0;
        },
        3 => open.flags, // F_GETFL
        4 => blk: { // F_SETFL: O_APPEND and O_NONBLOCK may change
            const changeable: u32 = O_APPEND | O_NONBLOCK;
            open.flags = (open.flags & ~changeable) | (@as(u32, @truncate(arg)) & changeable);
            break :blk 0;
        },
        // F_GETLK, F_SETLK, F_SETLKW: nothing is locked, and it all may be.
        5 => blk: {
            const lock: *align(1) i16 = @ptrFromInt(arg);
            lock.* = 2; // F_UNLCK
            break :blk 0;
        },
        6, 7 => 0,
        memfd.F_ADD_SEALS => if (open.shm) |shm| memfd.addSeals(shm, arg) else -E.INVAL,
        memfd.F_GET_SEALS => if (open.shm) |shm| memfd.getSeals(shm) else -E.INVAL,
        else => -E.INVAL,
    };
}

/// Whether `name` is there: null if so or not, an errno for anything
/// else that went wrong.
fn there(name: [*:0]const u8) union(enum) { yes, no, err: isize } {
    if (rt.dos.Lock(name, dos.SHARED_LOCK)) |lock| {
        rt.dos.UnLock(lock);
        return .yes;
    }
    const code = rt.dos.IoErr();
    return switch (code) {
        dos.ERROR_OBJECT_NOT_FOUND, dos.ERROR_DIR_NOT_FOUND, dos.ERROR_DEVICE_NOT_MOUNTED => .no,
        // NIL:, a console, PIPE: - a handler with no locks, which is there.
        dos.ERROR_ACTION_NOT_KNOWN, dos.ERROR_NOT_IMPLEMENTED, dos.ERROR_OBJECT_WRONG_TYPE => .yes,
        else => .{ .err = -errno.fromDos(code) },
    };
}

/// openat, the name already dos's, `dirfd` already the current directory.
pub fn openName(name: [*:0]const u8, flags: usize) isize {
    const acc = flags & O_ACCMODE;
    const writes = acc != O_RDONLY;
    const close_on_exec = flags & O_CLOEXEC != 0;
    if (flags & (O_DIRECTORY | O_PATH) != 0 and !writes) return openDir(name, close_on_exec);
    const Must = enum { nothing, be_there, be_absent };
    var mode: i32 = dos.MODE_OLDFILE;
    var must: Must = .nothing;
    if (writes) {
        if (flags & O_CREAT != 0 and flags & O_EXCL != 0) {
            mode = dos.MODE_NEWFILE;
            must = .be_absent;
        } else if (flags & O_TRUNC != 0) {
            mode = dos.MODE_NEWFILE;
            if (flags & O_CREAT == 0) must = .be_there;
        } else {
            mode = dos.MODE_READWRITE;
            if (flags & O_CREAT == 0) must = .be_there;
        }
    }
    switch (must) {
        .nothing => {},
        .be_there => switch (there(name)) {
            .yes => {},
            .no => return -E.NOENT,
            .err => |e| return e,
        },
        .be_absent => switch (there(name)) {
            .yes => return -E.EXIST,
            .no => {},
            .err => |e| return e,
        },
    }
    const fh = rt.dos.Open(name, mode) orelse {
        const code = rt.dos.IoErr();
        if (code == dos.ERROR_OBJECT_WRONG_TYPE) return if (writes) -E.ISDIR else openDir(name, close_on_exec);
        return -errno.fromDos(code);
    };
    // A drawer opened as a file: one to read is walked as a directory.
    var fib: dos.FileInfoBlock = .{};
    if (rt.dos.ExamineFH(fh, &fib) and dos.isDirectory(fib.dir_entry_type)) {
        _ = rt.dos.Close(fh);
        return if (writes) -E.ISDIR else openDir(name, close_on_exec);
    }
    const kind: Kind = if (rt.dos.IsInteractive(fh)) .stream else .file;
    const o = newOpen(.{ .kind = kind, .fh = fh, .flags = @truncate(flags & (O_ACCMODE | O_APPEND | O_NONBLOCK)) }) orelse {
        _ = rt.dos.Close(fh);
        return -E.NOMEM;
    };
    const fd = install(o, 0, close_on_exec);
    if (fd < 0) release(o);
    return fd;
}

/// /dev/urandom, /dev/random (crypto.library's bytes) and /dev/zero.
pub fn openDevice(kind: Kind, flags: usize) isize {
    const o = newOpen(.{ .kind = kind, .flags = @truncate(flags & (O_ACCMODE | O_NONBLOCK)) }) orelse return -E.NOMEM;
    const fd = install(o, 0, flags & O_CLOEXEC != 0);
    if (fd < 0) release(o);
    return fd;
}

fn openDir(name: [*:0]const u8, close_on_exec: bool) isize {
    const lock = rt.dos.Lock(name, dos.SHARED_LOCK) orelse return -errno.fromDos(rt.dos.IoErr());
    const block = sysAlloc(@sizeOf(dos.FileInfoBlock)) orelse {
        rt.dos.UnLock(lock);
        return -E.NOMEM;
    };
    const fib: *dos.FileInfoBlock = @ptrCast(@alignCast(block));
    fib.* = .{};
    if (!rt.dos.Examine(lock, fib) or !dos.isDirectory(fib.dir_entry_type)) {
        sysFree(block, @sizeOf(dos.FileInfoBlock));
        rt.dos.UnLock(lock);
        return -E.NOTDIR;
    }
    const o = newOpen(.{ .kind = .dir, .lock = lock, .fib = fib, .started = true, .flags = O_RDONLY | O_DIRECTORY }) orelse {
        sysFree(block, @sizeOf(dos.FileInfoBlock));
        rt.dos.UnLock(lock);
        return -E.NOMEM;
    };
    const fd = install(o, 0, close_on_exec);
    if (fd < 0) release(o);
    return fd;
}

pub fn read(fd: isize, buf: [*]u8, len: usize) isize {
    const o = get(fd) orelse return -E.BADF;
    if (o.flags & O_ACCMODE == O_WRONLY) return -E.BADF;
    switch (o.kind) {
        .dir => return -E.ISDIR,
        .random => return randomBytes(buf, len),
        .zero => {
            @memset(buf[0..len], 0);
            return @intCast(len);
        },
        .socket => return sockets.recvfrom(fd, buf, len, 0, null, null),
        .event => return events.read(o, buf, len),
        .epoll => return -E.INVAL,
        .unix => return unix.read(o, buf, len),
        .memfd => {
            const n = memfd.pread(o.shm.?, buf, len, o.pos);
            if (n > 0) o.pos += @intCast(n);
            return n;
        },
        .stream, .file => {},
    }
    const fh = o.fh orelse return 0;
    if (len == 0 or o.beyond != null) return 0;
    // An empty pipe, O_NONBLOCK: EAGAIN, not a READ that waits.
    if (o.flags & O_NONBLOCK != 0 and isPipe(o) and !rt.dos.WaitForChar(fh, 0)) return -E.AGAIN;
    // One to wait for: waited for here, as poll does, and read once PIPE:
    // answers at once. A READ it held would be answered into this stack
    // and this buffer whenever bytes came - after the thread's end, if it
    // was ended (KillTask, at the program's end), when they are no longer
    // its.
    if (isPipe(o)) {
        var us: u64 = 1000;
        while (!rt.dos.WaitForChar(fh, 0)) {
            futex.sleep(us);
            us = @min(us * 2, 20_000);
        }
    }
    const n: usize = @min(len, std.math.maxInt(isize));
    const got = if (o.kind == .file and inWindow(@intFromPtr(buf), n)) readThrough(fh, buf, n) else rt.dos.Read(fh, buf, @intCast(n));
    if (got < 0) return -errno.fromDos(rt.dos.IoErr());
    return got;
}

// --- Memory a device cannot reach ----------------------------------------------

/// Where exec's reservations' window starts (a64psci's vm.zig). Memory in
/// it - a reservation's pages, a thread's stack, a program's segments the
/// shared-code loader mapped there - is pages that are elsewhere in RAM,
/// at other addresses: a device that moves bytes by DMA into the buffer
/// it is given, as nvme.device does, cannot reach it there (an I/O error,
/// or the bytes written somewhere else). A file's read or write from or
/// to it goes through a block of RAM here instead, a piece at a time.
const window_base: usize = 512 << 30;
const through_size: usize = 64 * 1024;

fn inWindow(buf: usize, len: usize) bool {
    return buf + len > window_base;
}

/// dos's Read into `buf` through RAM: what it read, or -1 (IoErr) when
/// the first piece failed.
fn readThrough(fh: *dos.FileHandle, buf: [*]u8, len: usize) isize {
    const block = sysAlloc(through_size) orelse return rt.dos.Read(fh, buf, @intCast(len));
    defer sysFree(block, through_size);
    var done: usize = 0;
    while (done < len) {
        const want = @min(len - done, through_size);
        const got = rt.dos.Read(fh, block, @intCast(want));
        if (got < 0) return if (done > 0) @intCast(done) else got;
        const n: usize = @intCast(got);
        @memcpy(buf[done..][0..n], block[0..n]);
        done += n;
        if (n < want) break; // the end of the file
    }
    return @intCast(done);
}

/// dos's Write from `buf` through RAM: what it wrote, or -1 (IoErr) when
/// the first piece failed.
fn writeThrough(fh: *dos.FileHandle, buf: [*]const u8, len: usize) isize {
    const block = sysAlloc(through_size) orelse return rt.dos.Write(fh, buf, @intCast(len));
    defer sysFree(block, through_size);
    var done: usize = 0;
    while (done < len) {
        const want = @min(len - done, through_size);
        @memcpy(block[0..want], buf[done..][0..want]);
        const wrote = rt.dos.Write(fh, block, @intCast(want));
        if (wrote < 0) return if (done > 0) @intCast(done) else wrote;
        done += @intCast(wrote);
        if (@as(usize, @intCast(wrote)) < want) break;
    }
    return @intCast(done);
}

pub fn write(fd: isize, buf: [*]const u8, len: usize) isize {
    const o = get(fd) orelse return -E.BADF;
    if (o.flags & O_ACCMODE == O_RDONLY) return -E.BADF;
    switch (o.kind) {
        .dir => return -E.ISDIR,
        .random, .zero => return @intCast(len),
        .socket => return sockets.sendto(fd, buf, len, 0, null, 0),
        .event => return events.write(o, buf, len),
        .epoll => return -E.INVAL,
        .unix => return unix.write(o, buf, len),
        .memfd => {
            const n = memfd.pwrite(o.shm.?, buf, len, o.pos);
            if (n > 0) o.pos += @intCast(n);
            return n;
        },
        .stream, .file => {},
    }
    const fh = o.fh orelse return @intCast(len);
    if (len == 0) return 0;
    if (o.flags & O_APPEND != 0 and o.kind == .file) {
        o.beyond = null;
        if (rt.dos.Seek(fh, 0, dos.OFFSET_END) < 0) return -errno.fromDos(rt.dos.IoErr());
    } else if (o.beyond != null) {
        const filled = fillToBeyond(o);
        if (filled < 0) return filled;
    }
    const n: usize = @min(len, std.math.maxInt(isize));
    const wrote = if (o.kind == .file and inWindow(@intFromPtr(buf), n)) writeThrough(fh, buf, n) else rt.dos.Write(fh, buf, @intCast(n));
    if (wrote < 0) return -errno.fromDos(rt.dos.IoErr());
    // A poll waiting on the reading end looks again at once.
    if (wrote > 0 and isPipe(o)) pipeChanged();
    return wrote;
}

pub const Iovec = extern struct { base: [*]u8, len: usize };

pub fn readv(fd: isize, iov: [*]const Iovec, count: usize) isize {
    var total: isize = 0;
    for (iov[0..count]) |v| {
        if (v.len == 0) continue;
        const got = read(fd, v.base, v.len);
        if (got < 0) return if (total > 0) total else got;
        total += got;
        // A short read - a console's line, the end of the file - is all
        // there is for now.
        if (@as(usize, @intCast(got)) < v.len) break;
    }
    return total;
}

pub fn writev(fd: isize, iov: [*]const Iovec, count: usize) isize {
    var total: isize = 0;
    for (iov[0..count]) |v| {
        if (v.len == 0) continue;
        const wrote = write(fd, v.base, v.len);
        if (wrote < 0) return if (total > 0) total else wrote;
        total += wrote;
        if (@as(usize, @intCast(wrote)) < v.len) break;
    }
    return total;
}

/// pread and pwrite: at `offset`, the file's position put back after.
pub fn pread(fd: isize, buf: [*]u8, len: usize, offset: i64, writing: bool) isize {
    const o = get(fd) orelse return -E.BADF;
    if (offset < 0) return -E.INVAL;
    if (o.kind == .memfd) return if (writing) memfd.pwrite(o.shm.?, buf, len, @intCast(offset)) else memfd.pread(o.shm.?, buf, len, @intCast(offset));
    if (o.kind != .file) return -E.SPIPE;
    const was = lseek(fd, 0, 1);
    if (was < 0) return was;
    const moved = lseek(fd, offset, 0);
    if (moved < 0) return moved;
    // pwrite writes where it is told, O_APPEND or not, as Linux's does not.
    const append = o.flags & O_APPEND;
    o.flags &= ~@as(u32, O_APPEND);
    const done = if (writing) write(fd, buf, len) else read(fd, buf, len);
    o.flags |= append;
    _ = lseek(fd, was, 0);
    return done;
}

/// Where a file's end is.
fn sizeOf(fh: *dos.FileHandle) i64 {
    var fib: dos.FileInfoBlock = .{};
    if (rt.dos.ExamineFH(fh, &fib)) return @intCast(fib.size);
    // A handler that cannot say: its end, by seeking there and back.
    const was = rt.dos.Seek(fh, 0, dos.OFFSET_END);
    if (was < 0) return -1;
    const size = rt.dos.Seek(fh, was, dos.OFFSET_BEGINNING);
    return size;
}

const SEEK_DATA = 3;
const SEEK_HOLE = 4;

/// SEEK_DATA and SEEK_HOLE of a file `size` bytes long, as Linux answers
/// for a file with no holes - which every file here is, dos's and memfd's:
/// the data is all of it, and the one hole is its end. An offset at the
/// end or past it, or before the start, has neither (ENXIO). A receiver of
/// Ladybird's IPC asks where the first hole of a message's file is before
/// it maps it.
fn dataOrHole(offset: i64, whence: usize, size: i64) isize {
    if (offset < 0 or offset >= size) return -E.NXIO;
    return @intCast(if (whence == SEEK_DATA) offset else size);
}

/// lseek. POSIX's file may be put past its end, where a write puts zeros
/// in between and a read finds the end; dos's seek fails there. So a
/// position past the end is kept (`Open.beyond`) and the handle left at
/// the end, until a write fills up to it (`fillToBeyond`) or a seek
/// moves back.
pub fn lseek(fd: isize, offset: i64, whence: usize) isize {
    const o = get(fd) orelse return -E.BADF;
    switch (o.kind) {
        .stream, .socket, .event, .unix, .epoll => return -E.SPIPE,
        .random, .zero => return 0,
        .dir => {
            // rewinddir: the walk starts again.
            if (offset != 0 or whence != 0) return -E.INVAL;
            o.done = false;
            o.pending = false;
            o.entries = 0;
            o.started = rt.dos.Examine(o.lock, o.fib.?);
            return 0;
        },
        .memfd => {
            const size: i64 = @intCast(memfd.sizeOf(o.shm.?));
            if (whence == SEEK_DATA or whence == SEEK_HOLE) {
                const at = dataOrHole(offset, whence, size);
                if (at >= 0) o.pos = @intCast(at);
                return at;
            }
            const base: i64 = switch (whence) {
                0 => 0,
                1 => @intCast(o.pos),
                2 => size,
                else => return -E.INVAL,
            };
            const target = std.math.add(i64, base, offset) catch return -E.OVERFLOW;
            if (target < 0) return -E.INVAL;
            o.pos = @intCast(target);
            return @intCast(target);
        },
        .file => {},
    }
    const fh = o.fh.?;
    if (whence == SEEK_DATA or whence == SEEK_HOLE) {
        const size = sizeOf(fh);
        if (size < 0) return -errno.fromDos(rt.dos.IoErr());
        const at = dataOrHole(offset, whence, size);
        if (at < 0) return at;
        o.beyond = null;
        if (rt.dos.Seek(fh, at, dos.OFFSET_BEGINNING) < 0) return -errno.fromDos(rt.dos.IoErr());
        return at;
    }
    const base: i64 = switch (whence) {
        0 => 0,
        1 => o.beyond orelse blk: {
            const now = rt.dos.Seek(fh, 0, dos.OFFSET_CURRENT);
            if (now < 0) return -errno.fromDos(rt.dos.IoErr());
            break :blk now;
        },
        2 => blk: {
            const size = sizeOf(fh);
            if (size < 0) return -errno.fromDos(rt.dos.IoErr());
            break :blk size;
        },
        else => return -E.INVAL,
    };
    const target = std.math.add(i64, base, offset) catch return -E.OVERFLOW;
    if (target < 0) return -E.INVAL;
    const size = sizeOf(fh);
    if (size < 0) return -errno.fromDos(rt.dos.IoErr());
    if (target > size) {
        if (rt.dos.Seek(fh, 0, dos.OFFSET_END) < 0) return -errno.fromDos(rt.dos.IoErr());
        o.beyond = target;
        return @intCast(target);
    }
    o.beyond = null;
    if (rt.dos.Seek(fh, target, dos.OFFSET_BEGINNING) < 0) return -errno.fromDos(rt.dos.IoErr());
    return @intCast(target);
}

/// Zeros from the file's end - where the handle is - up to a position a
/// seek put past it, for a write there.
fn fillToBeyond(o: *Open) isize {
    const target = o.beyond orelse return 0;
    const fh = o.fh.?;
    const zeros: [4096]u8 = @splat(0);
    var at = rt.dos.Seek(fh, 0, dos.OFFSET_END);
    if (at < 0) return -errno.fromDos(rt.dos.IoErr());
    at = rt.dos.Seek(fh, 0, dos.OFFSET_CURRENT);
    while (at < target) {
        const take: usize = @intCast(@min(target - at, zeros.len));
        const wrote = rt.dos.Write(fh, &zeros, @intCast(take));
        if (wrote <= 0) return -errno.fromDos(rt.dos.IoErr());
        at += wrote;
    }
    o.beyond = null;
    return 0;
}

pub fn ftruncate(fd: isize, size: i64) isize {
    const o = get(fd) orelse return -E.BADF;
    if (o.kind == .memfd) return if (size < 0) -E.INVAL else memfd.truncate(o.shm.?, @intCast(size));
    if (o.kind != .file) return -E.INVAL;
    if (o.flags & O_ACCMODE == O_RDONLY) return -E.BADF;
    if (size < 0) return -E.INVAL;
    if (rt.dos.SetFileSize(o.fh, size, dos.OFFSET_BEGINNING) < 0) return -errno.fromDos(rt.dos.IoErr());
    return 0;
}

pub fn fsync(fd: isize) isize {
    const o = get(fd) orelse return -E.BADF;
    if (o.fh) |fh| _ = rt.dos.Flush(fh);
    return 0;
}

// The kernel's struct stat, as musl's AArch64 reads it (kstat.h).
pub const Kstat = extern struct {
    dev: u64 = 0,
    ino: u64 = 0,
    mode: u32 = 0,
    nlink: u32 = 1,
    uid: u32 = 0,
    gid: u32 = 0,
    rdev: u64 = 0,
    pad: u64 = 0,
    size: i64 = 0,
    blksize: i32 = 4096,
    pad2: i32 = 0,
    blocks: i64 = 0,
    atime: [2]i64 = .{ 0, 0 },
    mtime: [2]i64 = .{ 0, 0 },
    ctime: [2]i64 = .{ 0, 0 },
    unused: [2]u32 = .{ 0, 0 },
};

const S_IFIFO = 0o010000;
const S_IFSOCK = 0o140000;
const S_IFCHR = 0o020000;
const S_IFDIR = 0o040000;
const S_IFREG = 0o100000;
const S_IFLNK = 0o120000;

/// Seconds since 1970 of a dos date, and the nanoseconds past them.
pub fn unixTime(date: dos.DateStamp) [2]i64 {
    const days_1970_to_1978 = 8 * 365 + 2;
    const tick: i64 = @max(date.tick, 0);
    const seconds = (days_1970_to_1978 + @as(i64, @max(date.days, 0))) * 86_400 + @as(i64, @max(date.minute, 0)) * 60 + @divTrunc(tick, 50);
    return .{ seconds, @mod(tick, 50) * 20_000_000 };
}

/// What a FileInfoBlock says, as stat says it.
pub fn statOf(fib: *const dos.FileInfoBlock, st: *Kstat) void {
    st.* = .{};
    const p = fib.protection;
    // The low four bits forbid what they name; group and other are given
    // what the owner is, writing aside.
    var perm: u32 = 0;
    if (p & dos.FIBF_READ == 0) perm |= 0o444;
    if (p & dos.FIBF_WRITE == 0) perm |= 0o200;
    if (p & dos.FIBF_EXECUTE == 0) perm |= 0o111;
    const t = fib.dir_entry_type;
    st.mode = perm | @as(u32, if (t == dos.ST_SOFTLINK) S_IFLNK else if (dos.isDirectory(t)) S_IFDIR else S_IFREG);
    if (dos.isDirectory(t)) st.mode |= 0o111;
    st.ino = fib.disk_key;
    st.size = @intCast(fib.size);
    st.blocks = @intCast((fib.size + 511) / 512);
    st.mtime = unixTime(fib.date);
    st.atime = st.mtime;
    st.ctime = st.mtime;
    st.uid = fib.owner_uid;
    st.gid = fib.owner_gid;
}

pub fn fstat(fd: isize, st: *Kstat) isize {
    const o = get(fd) orelse return -E.BADF;
    var fib: dos.FileInfoBlock = .{};
    switch (o.kind) {
        .dir => if (rt.dos.Examine(o.lock, &fib)) {
            statOf(&fib, st);
            return 0;
        },
        .file => if (rt.dos.ExamineFH(o.fh, &fib)) {
            statOf(&fib, st);
            return 0;
        },
        .memfd => {
            st.* = .{ .mode = S_IFREG | 0o600, .size = @intCast(memfd.sizeOf(o.shm.?)) };
            return 0;
        },
        .socket, .unix => {
            st.* = .{ .mode = S_IFSOCK | 0o777, .blksize = 4096 };
            return 0;
        },
        .stream, .random, .zero, .event, .epoll => {},
    }
    // A console, a pipe, NIL:, a device of /dev's - or a handle its handler
    // cannot say more of.
    st.* = .{};
    const fh = o.fh;
    st.mode = 0o620 | @as(u32, if (fh != null and rt.dos.IsInteractive(fh)) S_IFCHR else if (fh == null) S_IFCHR else S_IFIFO);
    if (fh != null and rt.dos.ExamineFH(fh, &fib)) st.size = @intCast(fib.size);
    return 0;
}

/// stat of a name.
pub fn statName(name: [*:0]const u8, st: *Kstat) isize {
    const lock = rt.dos.Lock(name, dos.SHARED_LOCK) orelse {
        const code = rt.dos.IoErr();
        // NIL: and the consoles are no file system's, and have no lock.
        if (code == dos.ERROR_ACTION_NOT_KNOWN or code == dos.ERROR_NOT_IMPLEMENTED or code == dos.ERROR_OBJECT_WRONG_TYPE) {
            st.* = .{ .mode = S_IFCHR | 0o666 };
            return 0;
        }
        return -errno.fromDos(code);
    };
    defer rt.dos.UnLock(lock);
    var fib: dos.FileInfoBlock = .{};
    if (!rt.dos.Examine(lock, &fib)) return -errno.fromDos(rt.dos.IoErr());
    statOf(&fib, st);
    return 0;
}

/// Linux's struct linux_dirent64, as musl's readdir reads it.
const Dirent64 = extern struct {
    ino: u64 align(1),
    off: i64 align(1),
    reclen: u16 align(1),
    type: u8,
};

pub fn getdents64(fd: isize, buf: [*]u8, len: usize) isize {
    const o = get(fd) orelse return -E.BADF;
    if (o.kind != .dir) return -E.NOTDIR;
    const fib = o.fib.?;
    var used: usize = 0;
    while (true) {
        if (!o.pending) {
            if (o.done or !o.started) break;
            if (!rt.dos.ExNext(o.lock, fib)) {
                const code = rt.dos.IoErr();
                o.done = true;
                if (code == dos.ERROR_NO_MORE_ENTRIES) break;
                if (used == 0) return -errno.fromDos(code);
                break;
            }
            o.pending = true;
        }
        const name = std.mem.sliceTo(&fib.file_name, 0);
        const reclen = std.mem.alignForward(usize, @sizeOf(Dirent64) + name.len + 1, 8);
        if (used + reclen > len) {
            if (used == 0) return -E.INVAL;
            break;
        }
        o.entries += 1;
        const rec: *Dirent64 = @ptrCast(buf + used);
        const t = fib.dir_entry_type;
        rec.* = .{
            .ino = if (fib.disk_key != 0) fib.disk_key else @intCast(o.entries),
            .off = o.entries,
            .reclen = @intCast(reclen),
            .type = if (t == dos.ST_SOFTLINK) 10 else if (dos.isDirectory(t)) 4 else 8,
        };
        const at = buf + used + @sizeOf(Dirent64);
        @memcpy(at[0..name.len], name);
        @memset(at[name.len..reclen - @sizeOf(Dirent64)], 0);
        used += reclen;
        o.pending = false;
    }
    return @intCast(used);
}

/// The lock of the directory `dirfd` stands for, for a name relative to
/// it; null for the current directory.
pub fn dirLock(dirfd: isize) union(enum) { cwd, lock: *dos.FileLock, err: isize } {
    if (dirfd == AT_FDCWD) return .cwd;
    const o = get(dirfd) orelse return .{ .err = -E.BADF };
    if (o.kind != .dir) return .{ .err = -E.NOTDIR };
    return .{ .lock = o.lock.? };
}
