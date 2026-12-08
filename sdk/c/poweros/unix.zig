// SPDX-License-Identifier: MIT
//! AF_UNIX sockets, between the threads of a program and between programs,
//! with descriptors sent along (SCM_RIGHTS); and the descriptors a command
//! the program starts is given beside 0, 1 and 2 (`handOff`).
//!
//! Every C program has a layer of its own: its descriptors, its futexes,
//! its pool. What two programs share is kept apart from all of them: one
//! **registry** for the whole system, in the system's memory
//! (MEMF_SYSTEM), found by the name of the exec semaphore at its head. Its
//! spinlock guards everything in it - the names sockets are bound to, the
//! connections and the bytes waiting on them, the descriptors handed to
//! commands - and nothing in it is code, so a program that made a part of
//! it may end while another uses it.
//!
//! A connection is two **endpoints**, each with the bytes sent to it
//! waiting in chunks, a chunk per send; the descriptors of a sendmsg go
//! with its first chunk. A read stops before a chunk with descriptors,
//! unless it begins with it, and after one - as Linux's does, so that the
//! descriptors come with the bytes they were sent with. The open files the
//! descriptors stand for are the system's memory too (files.newOpen), so
//! that another program can hold them.
//!
//! A wait for a socket is a waiter on the registry's list; every change
//! counts the registry's `gen` up and signals each waiter - its waitable,
//! or a task's signal (a poll the net task makes waits in the net task:
//! sockets.zig). The futexes are a program's own and see nothing of
//! another program's.
//!
//! The names a socket is bound to are kept here, not in a file system:
//! a path is the bytes it is given as (sun_path), an abstract name its
//! bytes after the NUL. A name is let go when its socket is closed.

const std = @import("std");
const sdk = @import("sdk");
const rt = @import("poweros.zig");
const files = @import("files.zig");
const futex = @import("futex.zig");
const errno = @import("errno.zig");
const exec = sdk.exec;
const E = errno.E;

const ENOTSOCK = 88;
const EPROTOTYPE = 91;
const ENOPROTOOPT = 92;
const EPROTONOSUPPORT = 93;
const EOPNOTSUPP = 95;
const EAFNOSUPPORT = 97;
const EADDRINUSE = 98;
const ECONNRESET = 104;
const EISCONN = 106;
const ENOTCONN = 107;
const ECONNREFUSED = 111;

pub const AF_UNIX = 1;
const SOCK_STREAM = 1;
const SOCK_NONBLOCK = 0o4000;
const SOCK_CLOEXEC = 0o2000000;
const SOL_SOCKET = 1;
const SCM_RIGHTS = 1;
const MSG_PEEK = 0x02;
const MSG_CTRUNC = 0x08;
const MSG_DONTWAIT = 0x40;
const MSG_WAITALL = 0x100;
const MSG_CMSG_CLOEXEC = 0x40000000;
const POLLIN = 0x1;
const POLLOUT = 0x4;
const POLLHUP = 0x10;
const POLLRDHUP = 0x2000;

/// What may wait in an endpoint before a send waits: Linux's default.
const capacity = 212992;
/// The most one chunk takes.
const max_chunk = 64 * 1024;
/// The most descriptors one sendmsg sends (Linux's SCM_MAX_FD).
const max_rights = 253;
/// The most descriptors one command is given beside 0, 1 and 2.
pub const max_handoff = 64;

const memf = exec.MEMF_SYSTEM | exec.MEMF_CLEAR;

fn create(comptime T: type) ?*T {
    const block = rt.sys.AllocMem(@sizeOf(T), memf) orelse return null;
    const p: *T = @ptrCast(@alignCast(block));
    p.* = .{};
    return p;
}

fn destroy(p: anytype) void {
    rt.sys.FreeMem(@ptrCast(p), @sizeOf(@TypeOf(p.*)));
}

// --- The registry -------------------------------------------------------------

const registry_name = "poweros-c unix 1";

const Registry = struct {
    sem: exec.SignalSemaphore = .{},
    name: [24]u8 = @splat(0),
    lock: exec.Lock = undefined,
    /// Counted up at every change, under the lock.
    gen: u32 = 0,
    names: ?*Endpoint = null,
    waiters: ?*Waiter = null,
    handoffs: ?*Handoff = null,
    next_handoff: u32 = 1,
    next_auto: u32 = 1,
};

var registry_found: ?*Registry = null;

/// The registry, made if no program has made it yet. Two programs that
/// make it at once both put theirs on exec's list; FindSemaphore answers
/// the first of them to both, and the other takes its own away again.
fn registry() ?*Registry {
    if (@atomicLoad(?*Registry, &registry_found, .acquire)) |r| return r;
    if (rt.sys.FindSemaphore(registry_name)) |s| {
        const r: *Registry = @fieldParentPtr("sem", s);
        @atomicStore(?*Registry, &registry_found, r, .release);
        return r;
    }
    const r = create(Registry) orelse return null;
    @memcpy(r.name[0..registry_name.len], registry_name);
    r.sem.link.name = @ptrCast(&r.name);
    rt.sys.InitLock(&r.lock, "C unix sockets", exec.LOCKORDER_DRIVER, 0);
    rt.sys.AddSemaphore(&r.sem);
    const first: *Registry = @fieldParentPtr("sem", rt.sys.FindSemaphore(registry_name).?);
    if (first != r) {
        rt.sys.RemSemaphore(&r.sem);
        destroy(r);
    }
    @atomicStore(?*Registry, &registry_found, first, .release);
    return first;
}

/// The registry's count of changes, for a poll to tell one by.
pub fn gen() u32 {
    const r = @atomicLoad(?*Registry, &registry_found, .acquire) orelse return 0;
    return @atomicLoad(u32, &r.gen, .acquire);
}

// --- Waiting ------------------------------------------------------------------

/// One waiting for a change: signalled at the next one - its waitable, or
/// `task`'s `mask`.
pub const Waiter = struct {
    next: ?*Waiter = null,
    prev: ?*Waiter = null,
    waitable: ?*exec.Waitable = null,
    task: ?*exec.Task = null,
    mask: u32 = 0,
    /// The program whose waiter it is: its main task's id.
    owner: u32 = 0,
};

/// The program is ending (`endProgram`): its threads are about to be
/// ended where they are, and none of them may leave a waiter - on its
/// stack - on the list. Read and written under the registry's lock.
var ending = false;

/// Under the lock: a change, which every waiter is told of.
fn changed(r: *Registry) void {
    _ = @atomicRmw(u32, &r.gen, .Add, 1, .release);
    var at = r.waiters;
    while (at) |w| : (at = w.next) {
        if (w.waitable) |wa| rt.sys.SignalWaitable(wa) else if (w.task) |t| rt.sys.Signal(t, w.mask);
    }
}

/// A pipe written to, or one of its ends closed (files.zig): every waiter
/// told, as a socket's change tells them, so that a poll waiting on the
/// pipe's other end - in this program or another, since the registry is
/// the system's - looks again at once instead of a fiftieth of a second
/// later. An event loop's wake pipe (Ladybird's) is written each time
/// another thread hands its loop work.
pub fn pipeChanged() void {
    const r = registry() orelse return;
    rt.sys.AcquireLock(&r.lock);
    defer rt.sys.ReleaseLock(&r.lock);
    changed(r);
}

/// False, and not on the list, once the program is ending.
fn link(r: *Registry, w: *Waiter) bool {
    if (ending) return false;
    w.owner = rt.main_task.id;
    w.prev = null;
    w.next = r.waiters;
    if (r.waiters) |h| h.prev = w;
    r.waiters = w;
    return true;
}

fn unlink(r: *Registry, w: *Waiter) void {
    if (w.prev) |p| p.next = w.next else r.waiters = w.next;
    if (w.next) |n| n.prev = w.prev;
    w.next = null;
    w.prev = null;
}

/// A poll's waiter on the list, unless a change came after `seen`: false
/// then, and the poll looks again at once.
pub fn arm(w: *Waiter, seen: u32) bool {
    const r = registry() orelse return true;
    rt.sys.AcquireLock(&r.lock);
    defer rt.sys.ReleaseLock(&r.lock);
    if (@atomicLoad(u32, &r.gen, .acquire) != seen) return false;
    return link(r, w);
}

pub fn disarm(w: *Waiter) void {
    const r = registry() orelse return;
    rt.sys.AcquireLock(&r.lock);
    defer rt.sys.ReleaseLock(&r.lock);
    if (w.owner != 0) unlink(r, w);
    w.owner = 0;
}

/// The program's end, before its threads are ended: its waiters taken
/// off the list, and no more put on it. A thread that waits on a socket
/// waits no longer.
pub fn endProgram() void {
    const r = @atomicLoad(?*Registry, &registry_found, .acquire) orelse return;
    const me = rt.main_task.id;
    rt.sys.AcquireLock(&r.lock);
    defer rt.sys.ReleaseLock(&r.lock);
    ending = true;
    var at = r.waiters;
    while (at) |w| {
        at = w.next;
        if (w.owner != me) continue;
        if (w.waitable) |wa| rt.sys.SignalWaitable(wa);
        unlink(r, w);
        w.owner = 0;
    }
}

const Woken = enum { changed, timeout, exit };

/// Under the lock, which is let go while it waits: until a change, the
/// time `deadline` names, or - on the main task - the program's end that
/// another thread asked for.
fn wait(r: *Registry, deadline: ?u64) Woken {
    var w: exec.Waitable = .{};
    var node: Waiter = .{ .waitable = &w };
    if (!link(r, &node)) return .exit;
    rt.sys.ReleaseLock(&r.lock);
    const waitables = [2]*exec.Waitable{ &w, &futex.exit_waitable };
    const left_us: u64 = if (deadline) |d| blk: {
        const now = rt.nowNanos();
        break :blk if (now >= d) 0 else (d - now + 999) / 1000;
    } else exec.WAIT_FOREVER;
    const got = if (left_us == 0) exec.WAIT_TIMEOUT else rt.sys.WaitForAny(&waitables, futex.watched(), left_us);
    rt.sys.AcquireLock(&r.lock);
    if (node.owner != 0) unlink(r, &node) else return .exit;
    if (got == 1) return .exit;
    if (got == exec.WAIT_TIMEOUT) return .timeout;
    return .changed;
}

fn deadlineOf(ns: u64) ?u64 {
    return if (ns == 0) null else rt.nowNanos() +| ns;
}

// --- Endpoints ----------------------------------------------------------------

const Chunk = struct {
    next: ?*Chunk = null,
    len: u32 = 0,
    off: u32 = 0,
    rights: ?[*]*files.Open = null,
    rights_count: u32 = 0,

    fn data(c: *Chunk) [*]u8 {
        return @ptrFromInt(@intFromPtr(c) + @sizeOf(Chunk));
    }
};

const Name = struct {
    len: u8 = 0,
    bytes: [108]u8 = @splat(0),

    fn slice(n: *const Name) []const u8 {
        return n.bytes[0..n.len];
    }
};

const State = enum(u8) { fresh, listening, connected, closed };

pub const Endpoint = struct {
    /// Its holders, under the lock: its open file, its peer, and while it
    /// waits to be accepted its listener.
    refs: u32 = 1,
    state: State = .fresh,
    peer: ?*Endpoint = null,
    /// The bytes sent to it, not yet read.
    head: ?*Chunk = null,
    tail: ?*Chunk = null,
    queued: usize = 0,
    /// Nothing more comes: its peer is gone, or shut its writing.
    eof: bool = false,
    wr_shut: bool = false,
    /// A listener's connections not yet accepted.
    backlog: ?*Endpoint = null,
    backlog_tail: ?*Endpoint = null,
    next_pending: ?*Endpoint = null,
    pending: u32 = 0,
    max_pending: u32 = 0,
    name: Name = .{},
    bound: bool = false,
    next_name: ?*Endpoint = null,
    /// The program that made it: its main task's id, SO_PEERCRED's pid.
    owner: u32 = 0,
};

/// What the lock's holder lets go of once it has let go of the lock:
/// chunks, with the files sent in them, and endpoints no one holds.
const Dropped = struct {
    chunks: ?*Chunk = null,
    endpoints: ?*Endpoint = null,

    fn chunk(d: *Dropped, c: *Chunk) void {
        c.next = d.chunks;
        d.chunks = c;
    }

    /// Under the lock: one holder of `e` fewer.
    fn unref(d: *Dropped, e: *Endpoint) void {
        e.refs -= 1;
        if (e.refs != 0) return;
        e.next_pending = d.endpoints;
        d.endpoints = e;
    }

    /// With the lock let go.
    fn free(d: *Dropped) void {
        while (d.endpoints) |e| {
            d.endpoints = e.next_pending;
            var c = e.head;
            while (c) |ch| {
                c = ch.next;
                freeChunk(ch);
            }
            destroy(e);
        }
        while (d.chunks) |ch| {
            d.chunks = ch.next;
            freeChunk(ch);
        }
    }
};

fn newChunk(n: usize) ?*Chunk {
    const block = rt.sys.AllocMem(@sizeOf(Chunk) + n, exec.MEMF_SYSTEM) orelse return null;
    const c: *Chunk = @ptrCast(@alignCast(block));
    c.* = .{ .len = @intCast(n) };
    return c;
}

fn freeChunk(c: *Chunk) void {
    if (c.rights) |rights| {
        for (rights[0..c.rights_count]) |o| files.release(o);
        rt.sys.FreeMem(@ptrCast(rights), c.rights_count * @sizeOf(*files.Open));
    }
    rt.sys.FreeMem(@ptrCast(c), @sizeOf(Chunk) + c.len);
}

fn newEndpoint() ?*Endpoint {
    const e = create(Endpoint) orelse return null;
    e.owner = rt.main_task.id;
    return e;
}

fn endpointOf(fd: isize) union(enum) { ok: *files.Open, err: isize } {
    const o = files.get(fd) orelse return .{ .err = -E.BADF };
    if (o.kind != .unix) return .{ .err = -ENOTSOCK };
    return .{ .ok = o };
}

/// An open file for `e`, on the lowest free descriptor. When there is
/// none (no memory, or every descriptor taken), `e` is closed as its open
/// file would have closed it: its open file's hold let go, and its peer's
/// connection to it ended - the caller has no more of it to free.
fn install(e: *Endpoint, flags: usize) isize {
    const o = files.newUnix(e, @truncate(flags & SOCK_NONBLOCK)) orelse {
        closeEndpoint(e);
        return -E.NOMEM;
    };
    const fd = files.install(o, 0, flags & SOCK_CLOEXEC != 0);
    // The open file's release closes `e`.
    if (fd < 0) files.release(o);
    return fd;
}

pub fn socket(kind: usize) isize {
    if (kind & 0xf != SOCK_STREAM) return -EPROTONOSUPPORT;
    _ = registry() orelse return -E.NOMEM;
    const e = newEndpoint() orelse return -E.NOMEM;
    return install(e, kind);
}

pub fn socketpair(kind: usize, fds: *[2]i32) isize {
    if (kind & 0xf != SOCK_STREAM) return -EPROTONOSUPPORT;
    _ = registry() orelse return -E.NOMEM;
    const a = newEndpoint() orelse return -E.NOMEM;
    const b = newEndpoint() orelse {
        destroy(a);
        return -E.NOMEM;
    };
    a.* = .{ .refs = 2, .state = .connected, .peer = b, .owner = a.owner };
    b.* = .{ .refs = 2, .state = .connected, .peer = a, .owner = b.owner };
    const fa = install(a, kind);
    if (fa < 0) {
        // a closed has let go of b as its peer: b's own hold is left, the
        // open file it was to have.
        closeEndpoint(b);
        return fa;
    }
    const fb = install(b, kind);
    if (fb < 0) {
        // b is closed, and a's peer with it: a goes with its descriptor.
        _ = files.close(fa);
        return fb;
    }
    fds.* = .{ @intCast(fa), @intCast(fb) };
    return 0;
}

/// A sockaddr_un's name: the path's bytes up to its NUL, or the abstract
/// name's after its first; none for an address of its family alone.
fn parseName(addr: [*]const u8, len: usize, out: *Name) isize {
    if (len < 2) return -E.INVAL;
    if (std.mem.readInt(u16, addr[0..2], .little) != AF_UNIX) return -EAFNOSUPPORT;
    var path = addr[2..len];
    if (path.len > 0 and path[0] != 0) path = std.mem.sliceTo(path, 0);
    if (path.len > out.bytes.len) return -E.INVAL;
    out.len = @intCast(path.len);
    @memcpy(out.bytes[0..path.len], path);
    return 0;
}

/// `name` as a sockaddr_un in `addr` (its room is `len.*`), and its length.
fn putName(name: *const Name, addr: ?[*]u8, len: ?*u32) void {
    const l = len orelse return;
    const a = addr orelse return;
    var buf: [2 + 108 + 1]u8 = @splat(0);
    std.mem.writeInt(u16, buf[0..2], AF_UNIX, .little);
    @memcpy(buf[2..][0..name.len], name.slice());
    var size: usize = 2 + name.len;
    if (name.len > 0 and name.bytes[0] != 0) size += 1; // the path's NUL
    @memcpy(a[0..@min(size, l.*)], buf[0..@min(size, l.*)]);
    l.* = @intCast(size);
}

fn findName(r: *Registry, name: []const u8) ?*Endpoint {
    var at = r.names;
    while (at) |e| : (at = e.next_name) {
        if (std.mem.eql(u8, e.name.slice(), name)) return e;
    }
    return null;
}

/// Under the lock: `e` named `name`, or an abstract name of its own made
/// up when it has none (Linux's autobind).
fn bindLocked(r: *Registry, e: *Endpoint, name: *const Name) isize {
    if (e.bound) return -E.INVAL;
    var n = name.*;
    if (n.len == 0) {
        var buf: [6]u8 = undefined;
        while (true) {
            const s = std.fmt.bufPrint(&buf, "\x00{x:0>5}", .{r.next_auto & 0xfffff}) catch unreachable;
            r.next_auto +%= 1;
            if (findName(r, s) == null) {
                n.len = @intCast(s.len);
                @memcpy(n.bytes[0..s.len], s);
                break;
            }
        }
    } else if (findName(r, n.slice()) != null) return -EADDRINUSE;
    e.name = n;
    e.bound = true;
    e.next_name = r.names;
    r.names = e;
    return 0;
}

pub fn bind(fd: isize, addr: [*]const u8, len: usize) isize {
    const o = switch (endpointOf(fd)) {
        .ok => |o| o,
        .err => |e| return e,
    };
    var name: Name = .{};
    const p = parseName(addr, len, &name);
    if (p < 0) return p;
    const r = registry() orelse return -E.NOMEM;
    rt.sys.AcquireLock(&r.lock);
    defer rt.sys.ReleaseLock(&r.lock);
    return bindLocked(r, o.ep.?, &name);
}

pub fn listen(fd: isize, backlog: usize) isize {
    const o = switch (endpointOf(fd)) {
        .ok => |o| o,
        .err => |e| return e,
    };
    const e = o.ep.?;
    const r = registry() orelse return -E.NOMEM;
    rt.sys.AcquireLock(&r.lock);
    defer rt.sys.ReleaseLock(&r.lock);
    switch (e.state) {
        .fresh => {},
        .listening => {},
        else => return -E.INVAL,
    }
    if (!e.bound) {
        const none: Name = .{};
        const b = bindLocked(r, e, &none);
        if (b < 0) return b;
    }
    e.state = .listening;
    const n: i64 = @bitCast(backlog);
    e.max_pending = @intCast(std.math.clamp(n, 1, 4096));
    changed(r);
    return 0;
}

pub fn connect(fd: isize, addr: [*]const u8, len: usize) isize {
    const o = switch (endpointOf(fd)) {
        .ok => |o| o,
        .err => |e| return e,
    };
    const e = o.ep.?;
    var name: Name = .{};
    const p = parseName(addr, len, &name);
    if (p < 0) return p;
    if (name.len == 0) return -E.INVAL;
    const r = registry() orelse return -E.NOMEM;
    // The listener's end of the connection, made before the lock is taken.
    const s = newEndpoint() orelse return -E.NOMEM;
    const deadline = deadlineOf(o.sndtimeo);
    rt.sys.AcquireLock(&r.lock);
    while (true) {
        if (e.state == .connected) {
            rt.sys.ReleaseLock(&r.lock);
            destroy(s);
            return -EISCONN;
        }
        if (e.state != .fresh) {
            rt.sys.ReleaseLock(&r.lock);
            destroy(s);
            return -E.INVAL;
        }
        const l = findName(r, name.slice()) orelse {
            rt.sys.ReleaseLock(&r.lock);
            destroy(s);
            // A path no socket is bound to is no file either.
            return if (name.bytes[0] == 0) -ECONNREFUSED else -E.NOENT;
        };
        if (l.state != .listening) {
            rt.sys.ReleaseLock(&r.lock);
            destroy(s);
            return -ECONNREFUSED;
        }
        if (l.pending < l.max_pending) {
            s.* = .{ .refs = 2, .state = .connected, .peer = e, .name = l.name, .owner = l.owner };
            e.peer = s;
            e.state = .connected;
            e.refs += 1;
            if (l.backlog_tail) |t| t.next_pending = s else l.backlog = s;
            l.backlog_tail = s;
            l.pending += 1;
            changed(r);
            rt.sys.ReleaseLock(&r.lock);
            return 0;
        }
        if (o.flags & files.O_NONBLOCK != 0) {
            rt.sys.ReleaseLock(&r.lock);
            destroy(s);
            return -E.AGAIN;
        }
        switch (wait(r, deadline)) {
            .changed => {},
            .timeout => {
                rt.sys.ReleaseLock(&r.lock);
                destroy(s);
                return -E.AGAIN;
            },
            .exit => {
                rt.sys.ReleaseLock(&r.lock);
                destroy(s);
                @import("thread.zig").leaveIfAsked();
                return -E.INTR;
            },
        }
    }
}

pub fn accept(fd: isize, addr: ?[*]u8, len: ?*u32, flags: usize) isize {
    const o = switch (endpointOf(fd)) {
        .ok => |o| o,
        .err => |e| return e,
    };
    const l = o.ep.?;
    const r = registry() orelse return -E.NOMEM;
    const deadline = deadlineOf(o.rcvtimeo);
    rt.sys.AcquireLock(&r.lock);
    const s = while (true) {
        if (l.state != .listening) {
            rt.sys.ReleaseLock(&r.lock);
            return -E.INVAL;
        }
        if (l.backlog) |s| {
            l.backlog = s.next_pending;
            if (l.backlog == null) l.backlog_tail = null;
            s.next_pending = null;
            l.pending -= 1;
            changed(r);
            break s;
        }
        if (o.flags & files.O_NONBLOCK != 0) {
            rt.sys.ReleaseLock(&r.lock);
            return -E.AGAIN;
        }
        switch (wait(r, deadline)) {
            .changed => {},
            .timeout => {
                rt.sys.ReleaseLock(&r.lock);
                return -E.AGAIN;
            },
            .exit => {
                rt.sys.ReleaseLock(&r.lock);
                @import("thread.zig").leaveIfAsked();
                return -E.INTR;
            },
        }
    };
    var peer_name: Name = .{};
    if (s.peer) |p| peer_name = p.name;
    rt.sys.ReleaseLock(&r.lock);
    // The listener's hold on it is its open file's now; with no descriptor
    // for it, install has closed it.
    const new = install(s, flags);
    if (new < 0) return new;
    putName(&peer_name, addr, len);
    return new;
}

/// Its open file closed: its name let go, its connections ended.
pub fn closeEndpoint(e: *Endpoint) void {
    const r = registry() orelse return;
    var d: Dropped = .{};
    rt.sys.AcquireLock(&r.lock);
    if (e.bound) {
        var link_at = &r.names;
        while (link_at.*) |n| : (link_at = &n.next_name) {
            if (n == e) {
                link_at.* = n.next_name;
                break;
            }
        }
        e.bound = false;
    }
    // Connections not accepted: their other ends see the end.
    while (e.backlog) |s| {
        e.backlog = s.next_pending;
        s.next_pending = null;
        if (s.peer) |c| {
            c.peer = null;
            c.eof = true;
            d.unref(s); // c's hold on s
            s.peer = null;
            d.unref(c); // s's hold on c
        }
        d.unref(s); // the backlog's
    }
    e.backlog_tail = null;
    e.pending = 0;
    if (e.peer) |p| {
        p.peer = null;
        p.eof = true;
        d.unref(e); // p's hold on e
        e.peer = null;
        d.unref(p); // e's hold on p
    }
    e.state = .closed;
    // What was sent to it and not read goes with it.
    while (e.head) |c| {
        e.head = c.next;
        d.chunk(c);
    }
    e.tail = null;
    e.queued = 0;
    d.unref(e); // its open file's
    changed(r);
    rt.sys.ReleaseLock(&r.lock);
    d.free();
}

// --- Sending and receiving -------------------------------------------------------

fn total(iov: []const files.Iovec) usize {
    var n: usize = 0;
    for (iov) |v| n += v.len;
    return n;
}

/// `n` bytes of `iov` from `at` into `dst`.
fn gather(iov: []const files.Iovec, at: usize, dst: [*]u8, n: usize) void {
    var skip = at;
    var done: usize = 0;
    for (iov) |v| {
        if (done == n) break;
        if (skip >= v.len) {
            skip -= v.len;
            continue;
        }
        const part = @min(v.len - skip, n - done);
        @memcpy(dst[done..][0..part], v.base[skip..][0..part]);
        done += part;
        skip = 0;
    }
}

/// `n` bytes of `src` into `iov` from `at`.
fn scatter(iov: []const files.Iovec, at: usize, src: [*]const u8, n: usize) void {
    var skip = at;
    var done: usize = 0;
    for (iov) |v| {
        if (done == n) break;
        if (skip >= v.len) {
            skip -= v.len;
            continue;
        }
        const part = @min(v.len - skip, n - done);
        @memcpy(v.base[skip..][0..part], src[done..][0..part]);
        done += part;
        skip = 0;
    }
}

/// The bytes of `iov` to `o`'s peer, with `rights` (held already, and let
/// go of here if they are not sent) on the first of them. How many, or an
/// errno below 0.
pub fn send(o: *files.Open, iov: []const files.Iovec, rights: []const *files.Open, flags: usize) isize {
    const e = o.ep.?;
    const r = registry() orelse return -E.NOMEM;
    const nonblock = o.flags & files.O_NONBLOCK != 0 or flags & MSG_DONTWAIT != 0;
    const deadline = deadlineOf(o.sndtimeo);
    const want = total(iov);
    var pending_rights = rights;
    defer for (pending_rights) |f| files.release(f);
    if (want == 0) return 0;
    var sent: usize = 0;
    rt.sys.AcquireLock(&r.lock);
    while (sent < want) {
        if (e.state != .connected) {
            rt.sys.ReleaseLock(&r.lock);
            return if (sent > 0) @intCast(sent) else if (e.state == .fresh or e.state == .listening) -ENOTCONN else -E.PIPE;
        }
        const peer = e.peer orelse {
            rt.sys.ReleaseLock(&r.lock);
            return if (sent > 0) @intCast(sent) else -E.PIPE;
        };
        if (e.wr_shut) {
            rt.sys.ReleaseLock(&r.lock);
            return if (sent > 0) @intCast(sent) else -E.PIPE;
        }
        const space = capacity -| peer.queued;
        if (space == 0) {
            if (nonblock) {
                rt.sys.ReleaseLock(&r.lock);
                return if (sent > 0) @intCast(sent) else -E.AGAIN;
            }
            switch (wait(r, deadline)) {
                .changed => continue,
                .timeout => {
                    rt.sys.ReleaseLock(&r.lock);
                    return if (sent > 0) @intCast(sent) else -E.AGAIN;
                },
                .exit => {
                    rt.sys.ReleaseLock(&r.lock);
                    @import("thread.zig").leaveIfAsked();
                    return if (sent > 0) @intCast(sent) else -E.INTR;
                },
            }
        }
        const n = @min(want - sent, space, max_chunk);
        rt.sys.ReleaseLock(&r.lock);
        const c = newChunk(n) orelse return if (sent > 0) @intCast(sent) else -E.NOMEM;
        gather(iov, sent, c.data(), n);
        if (pending_rights.len > 0) {
            const block = rt.sys.AllocMem(pending_rights.len * @sizeOf(*files.Open), exec.MEMF_SYSTEM) orelse {
                freeChunk(c);
                return if (sent > 0) @intCast(sent) else -E.NOMEM;
            };
            const list: [*]*files.Open = @ptrCast(@alignCast(block));
            @memcpy(list[0..pending_rights.len], pending_rights);
            c.rights = list;
            c.rights_count = @intCast(pending_rights.len);
        }
        rt.sys.AcquireLock(&r.lock);
        const to = e.peer orelse {
            rt.sys.ReleaseLock(&r.lock);
            // The chunk holds the rights now: freeing it lets go of them.
            pending_rights = &.{};
            freeChunk(c);
            return if (sent > 0) @intCast(sent) else -E.PIPE;
        };
        pending_rights = &.{};
        if (to.tail) |t| t.next = c else to.head = c;
        to.tail = c;
        to.queued += n;
        sent += n;
        changed(r);
    }
    rt.sys.ReleaseLock(&r.lock);
    return @intCast(sent);
}

/// Descriptors a receive took, for the caller to install.
pub const Received = struct {
    opens: [max_rights]*files.Open = undefined,
    count: usize = 0,
};

/// Bytes sent to `o` into `iov`, and with the first of them the
/// descriptors sent with them into `got`. How many bytes, 0 at the end,
/// or an errno below 0.
pub fn receive(o: *files.Open, iov: []const files.Iovec, flags: usize, got: *Received) isize {
    const e = o.ep.?;
    const r = registry() orelse return -E.NOMEM;
    const peek = flags & MSG_PEEK != 0;
    const nonblock = o.flags & files.O_NONBLOCK != 0 or flags & MSG_DONTWAIT != 0;
    const deadline = deadlineOf(o.rcvtimeo);
    const want = total(iov);
    var d: Dropped = .{};
    var done: usize = 0;
    rt.sys.AcquireLock(&r.lock);
    while (true) {
        if (e.state == .listening or e.state == .fresh) {
            rt.sys.ReleaseLock(&r.lock);
            return -ENOTCONN;
        }
        var took_rights = false;
        var at = e.head;
        while (at) |c| {
            if (done >= want and want > 0) break;
            if (c.rights != null and done > 0) break;
            if (c.rights) |rights| if (!peek) {
                const n = @min(c.rights_count, max_rights);
                @memcpy(got.opens[0..n], rights[0..n]);
                got.count = n;
                rt.sys.FreeMem(@ptrCast(rights), c.rights_count * @sizeOf(*files.Open));
                c.rights = null;
                c.rights_count = 0;
                took_rights = true;
            };
            const n = @min(c.len - c.off, want - done);
            scatter(iov, done, c.data() + c.off, n);
            done += n;
            if (peek) {
                at = c.next;
            } else {
                c.off += @intCast(n);
                e.queued -= n;
                if (c.off == c.len) {
                    e.head = c.next;
                    if (e.head == null) e.tail = null;
                    d.chunk(c);
                }
                at = e.head;
            }
            if (took_rights or want == 0) break;
        }
        if (done > 0 or want == 0) {
            const more = flags & MSG_WAITALL != 0 and done < want and !took_rights and !nonblock and !peek and !e.eof and e.peer != null;
            if (!more) break;
        } else if (e.eof or e.peer == null) {
            break;
        } else if (nonblock) {
            rt.sys.ReleaseLock(&r.lock);
            return -E.AGAIN;
        }
        if (!peek and done > 0) changed(r);
        switch (wait(r, deadline)) {
            .changed => {},
            .timeout => {
                rt.sys.ReleaseLock(&r.lock);
                d.free();
                return if (done > 0) @intCast(done) else -E.AGAIN;
            },
            .exit => {
                rt.sys.ReleaseLock(&r.lock);
                d.free();
                @import("thread.zig").leaveIfAsked();
                return if (done > 0) @intCast(done) else -E.INTR;
            },
        }
    }
    if (!peek and done > 0) changed(r);
    rt.sys.ReleaseLock(&r.lock);
    d.free();
    return @intCast(done);
}

pub fn read(o: *files.Open, buf: [*]u8, len: usize) isize {
    var got: Received = .{};
    const iov = [1]files.Iovec{.{ .base = buf, .len = len }};
    const n = receive(o, &iov, 0, &got);
    // Descriptors a plain read meets are not had by anyone.
    for (got.opens[0..got.count]) |f| files.release(f);
    return n;
}

pub fn write(o: *files.Open, buf: [*]const u8, len: usize) isize {
    const iov = [1]files.Iovec{.{ .base = @constCast(buf), .len = len }};
    return send(o, &iov, &.{}, 0);
}

/// sendmsg's control messages: the descriptors of its SCM_RIGHTS, held.
pub fn takeRights(control: ?*anyopaque, len: usize, out: []*files.Open) union(enum) { ok: usize, err: isize } {
    const base: [*]const u8 = @ptrCast(control orelse return .{ .ok = 0 });
    var at: usize = 0;
    var n: usize = 0;
    while (at + 16 <= len) {
        const clen = std.mem.readInt(u32, base[at..][0..4], .little);
        if (clen < 16 or at + clen > len) break;
        const level = std.mem.readInt(i32, base[at + 8 ..][0..4], .little);
        const kind = std.mem.readInt(i32, base[at + 12 ..][0..4], .little);
        if (level == SOL_SOCKET and kind == SCM_RIGHTS) {
            var i: usize = 16;
            while (i + 4 <= clen) : (i += 4) {
                const fd = std.mem.readInt(i32, base[at + i ..][0..4], .little);
                const f = files.get(fd) orelse {
                    for (out[0..n]) |held| files.release(held);
                    return .{ .err = -E.BADF };
                };
                if (!files.transferable(f) or n == out.len) {
                    for (out[0..n]) |held| files.release(held);
                    return .{ .err = if (n == out.len) -E.INVAL else -EOPNOTSUPP };
                }
                files.retain(f);
                out[n] = f;
                n += 1;
            }
        }
        at += (clen + 7) & ~@as(usize, 7);
    }
    return .{ .ok = n };
}

/// recvmsg's control message: the descriptors received installed, as
/// much of them as `room` bytes take (the rest closed, MSG_CTRUNC). The
/// bytes it took, and the message's flags.
pub fn putRights(got: *Received, control: ?*anyopaque, room: usize, cloexec: bool, msg_flags: *i32) usize {
    if (got.count == 0) return 0;
    const fits = if (room >= 16) @min(got.count, (room - 16) / 4) else 0;
    if (fits < got.count) msg_flags.* |= MSG_CTRUNC;
    const base: [*]u8 = @ptrCast(control orelse {
        for (got.opens[0..got.count]) |f| files.release(f);
        return 0;
    });
    var n: usize = 0;
    for (got.opens[0..got.count], 0..) |f, i| {
        if (i >= fits) {
            files.release(f);
            continue;
        }
        const fd = files.install(f, 0, cloexec);
        if (fd < 0) {
            files.release(f);
            msg_flags.* |= MSG_CTRUNC;
            continue;
        }
        std.mem.writeInt(i32, base[16 + 4 * n ..][0..4], @intCast(fd), .little);
        n += 1;
    }
    if (n == 0) return 0;
    const clen: u32 = @intCast(16 + 4 * n);
    std.mem.writeInt(u32, base[0..4], clen, .little);
    std.mem.writeInt(u32, base[4..8], 0, .little);
    std.mem.writeInt(i32, base[8..12], SOL_SOCKET, .little);
    std.mem.writeInt(i32, base[12..16], SCM_RIGHTS, .little);
    return @min(room, (clen + 7) & ~@as(usize, 7));
}

const LinuxMsg = @import("sockets.zig").LinuxMsg;

pub fn sendmsg(o: *files.Open, msg: *const LinuxMsg, flags: usize) isize {
    var rights: [max_rights]*files.Open = undefined;
    const n = switch (takeRights(msg.control, msg.controllen, &rights)) {
        .ok => |n| n,
        .err => |e| return e,
    };
    const iov = msg.iov[0..@intCast(@max(msg.iovlen, 0))];
    return send(o, iov, rights[0..n], flags);
}

pub fn recvmsg(o: *files.Open, msg: *LinuxMsg, flags: usize) isize {
    var got: Received = .{};
    const iov = msg.iov[0..@intCast(@max(msg.iovlen, 0))];
    const n = receive(o, iov, flags, &got);
    if (n < 0) {
        for (got.opens[0..got.count]) |f| files.release(f);
        return n;
    }
    var out: i32 = 0;
    msg.controllen = @intCast(putRights(&got, msg.control, msg.controllen, flags & MSG_CMSG_CLOEXEC != 0, &out));
    msg.flags = out;
    // A stream's bytes come from its peer, whose name getpeername says.
    msg.namelen = 0;
    return n;
}

pub fn sendto(o: *files.Open, buf: [*]const u8, len: usize, flags: usize) isize {
    const iov = [1]files.Iovec{.{ .base = @constCast(buf), .len = len }};
    return send(o, &iov, &.{}, flags);
}

pub fn recvfrom(o: *files.Open, buf: [*]u8, len: usize, flags: usize, addr_len: ?*u32) isize {
    var got: Received = .{};
    const iov = [1]files.Iovec{.{ .base = buf, .len = len }};
    const n = receive(o, &iov, flags, &got);
    for (got.opens[0..got.count]) |f| files.release(f);
    if (addr_len) |l| l.* = 0;
    return n;
}

pub fn shutdown(fd: isize, how: usize) isize {
    const o = switch (endpointOf(fd)) {
        .ok => |o| o,
        .err => |e| return e,
    };
    const e = o.ep.?;
    const r = registry() orelse return -E.NOMEM;
    rt.sys.AcquireLock(&r.lock);
    defer rt.sys.ReleaseLock(&r.lock);
    if (e.state != .connected) return -ENOTCONN;
    if (how == 1 or how == 2) {
        e.wr_shut = true;
        if (e.peer) |p| p.eof = true;
    }
    if (how == 0 or how == 2) e.eof = true;
    changed(r);
    return 0;
}

pub fn sockName(fd: isize, addr: ?[*]u8, len: ?*u32, peer: bool) isize {
    const o = switch (endpointOf(fd)) {
        .ok => |o| o,
        .err => |e| return e,
    };
    const e = o.ep.?;
    const r = registry() orelse return -E.NOMEM;
    rt.sys.AcquireLock(&r.lock);
    var name: Name = .{};
    if (peer) {
        const p = e.peer orelse {
            rt.sys.ReleaseLock(&r.lock);
            return -ENOTCONN;
        };
        name = p.name;
    } else if (e.bound or e.state == .connected) {
        name = e.name;
    }
    rt.sys.ReleaseLock(&r.lock);
    putName(&name, addr, len);
    return 0;
}

const SO_TYPE = 3;
const SO_ERROR = 4;
const SO_SNDBUF = 7;
const SO_RCVBUF = 8;
const SO_PASSCRED = 16;
const SO_PEERCRED = 17;
const SO_RCVTIMEO = 20;
const SO_SNDTIMEO = 21;
const SO_ACCEPTCONN = 30;
const SO_DOMAIN = 39;

pub fn setsockopt(o: *files.Open, level: usize, option: usize, value: [*]const u8, len: usize) isize {
    if (level != SOL_SOCKET) return -ENOPROTOOPT;
    switch (option) {
        SO_RCVTIMEO, SO_SNDTIMEO => {
            if (len < 16) return -E.INVAL;
            const s = std.mem.readInt(i64, value[0..8], .little);
            const us = std.mem.readInt(i64, value[8..16], .little);
            const ns: u64 = @as(u64, @intCast(@max(s, 0))) * 1_000_000_000 + @as(u64, @intCast(@max(us, 0))) * 1000;
            if (option == SO_RCVTIMEO) o.rcvtimeo = ns else o.sndtimeo = ns;
            return 0;
        },
        SO_SNDBUF, SO_RCVBUF, SO_PASSCRED => return 0,
        else => return -ENOPROTOOPT,
    }
}

pub fn getsockopt(o: *files.Open, level: usize, option: usize, value: [*]u8, len: *u32) isize {
    if (level != SOL_SOCKET) return -ENOPROTOOPT;
    const e = o.ep.?;
    var word: i32 = 0;
    switch (option) {
        SO_TYPE => word = SOCK_STREAM,
        SO_DOMAIN => word = AF_UNIX,
        SO_ERROR => word = 0,
        SO_SNDBUF, SO_RCVBUF => word = capacity,
        SO_ACCEPTCONN => word = @intFromBool(e.state == .listening),
        SO_PEERCRED => {
            // struct ucred: pid, uid, gid.
            if (len.* < 12) return -E.INVAL;
            const r = registry() orelse return -E.NOMEM;
            rt.sys.AcquireLock(&r.lock);
            const pid: u32 = if (e.peer) |p| p.owner else 0;
            rt.sys.ReleaseLock(&r.lock);
            std.mem.writeInt(u32, value[0..4], pid, .little);
            std.mem.writeInt(u32, value[4..8], 0, .little);
            std.mem.writeInt(u32, value[8..12], 0, .little);
            len.* = 12;
            return 0;
        },
        SO_RCVTIMEO, SO_SNDTIMEO => {
            if (len.* < 16) return -E.INVAL;
            const ns = if (option == SO_RCVTIMEO) o.rcvtimeo else o.sndtimeo;
            std.mem.writeInt(i64, value[0..8], @intCast(ns / 1_000_000_000), .little);
            std.mem.writeInt(i64, value[8..16], @intCast(ns % 1_000_000_000 / 1000), .little);
            len.* = 16;
            return 0;
        },
        else => return -ENOPROTOOPT,
    }
    if (len.* < 4) return -E.INVAL;
    std.mem.writeInt(i32, value[0..4], word, .little);
    len.* = 4;
    return 0;
}

/// FIONREAD: the bytes waiting.
pub fn pending(o: *files.Open) usize {
    const r = registry() orelse return 0;
    rt.sys.AcquireLock(&r.lock);
    defer rt.sys.ReleaseLock(&r.lock);
    return o.ep.?.queued;
}

/// What a poll sees of `o` now.
pub fn ready(o: *files.Open, events: i16) i16 {
    const e = o.ep.?;
    const r = registry() orelse return 0;
    rt.sys.AcquireLock(&r.lock);
    defer rt.sys.ReleaseLock(&r.lock);
    var got: i32 = 0;
    switch (e.state) {
        .listening => if (e.backlog != null) {
            got |= POLLIN;
        },
        .connected, .closed => {
            if (e.head != null or e.eof or e.peer == null) got |= POLLIN;
            if (e.eof or e.peer == null) got |= POLLRDHUP;
            if (e.peer) |p| {
                if (!e.wr_shut and p.queued < capacity) got |= POLLOUT;
            } else got |= POLLHUP;
        },
        .fresh => got |= POLLOUT,
    }
    const wanted: i32 = @as(i32, events) | POLLHUP;
    return @truncate(got & wanted);
}

// --- Descriptors a command is given ----------------------------------------------

/// The descriptors beside 0, 1 and 2 a command is started with, kept in
/// the registry until the command's layer takes them (`claim`), or - for a
/// command that is no C program - the command ends (`drop`).
pub const Handoff = struct {
    next: ?*Handoff = null,
    id: u32 = 0,
    count: u32 = 0,
    fds: [max_handoff]i32 = undefined,
    opens: [max_handoff]*files.Open = undefined,
};

/// `opens` (held already: theirs now) as `fds` for a command: the number
/// it finds them by, 0 when there is nothing to hand, or an errno below 0.
pub fn handOff(fds: []const i32, opens: []const *files.Open) isize {
    if (fds.len == 0) return 0;
    const r = registry() orelse return -E.NOMEM;
    const h = create(Handoff) orelse return -E.NOMEM;
    h.count = @intCast(fds.len);
    @memcpy(h.fds[0..fds.len], fds);
    @memcpy(h.opens[0..opens.len], opens);
    rt.sys.AcquireLock(&r.lock);
    h.id = r.next_handoff;
    r.next_handoff +%= 1;
    if (r.next_handoff == 0) r.next_handoff = 1;
    h.next = r.handoffs;
    r.handoffs = h;
    rt.sys.ReleaseLock(&r.lock);
    return h.id;
}

fn take(id: u32) ?*Handoff {
    const r = registry() orelse return null;
    rt.sys.AcquireLock(&r.lock);
    defer rt.sys.ReleaseLock(&r.lock);
    var at = &r.handoffs;
    while (at.*) |h| : (at = &h.next) {
        if (h.id == id) {
            at.* = h.next;
            return h;
        }
    }
    return null;
}

/// The command's side: what it was handed, taken from the registry.
pub fn claim(id: u32) ?*Handoff {
    return take(id);
}

pub fn freeHandoff(h: *Handoff) void {
    destroy(h);
}

/// The program's side, once the command has ended: what it did not take,
/// let go of.
pub fn drop(id: u32) void {
    const h = take(id) orelse return;
    for (h.opens[0..h.count]) |o| files.release(o);
    destroy(h);
}
