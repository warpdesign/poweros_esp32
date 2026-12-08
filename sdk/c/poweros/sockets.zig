// SPDX-License-Identifier: MIT
//! Sockets, on bsdsocket.library: socket, bind, connect, listen, accept,
//! send and recv and their kin, the options, poll and select over them,
//! and names looked up (`__poweros_lookup`, for musl's getaddrinfo).
//!
//! **The net task.** A bsdsocket.library base is the task's that opened
//! it - its descriptor table, its error number, a signal of that task's
//! its waits use - while a C program's sockets are its descriptors, used
//! from every thread. So, as Rust's std has it on PowerOS (sdk/rust/std/
//! .../net/connection/poweros/server.rs), the layer opens the library
//! once, on a process of its own ("C net", started by the first call),
//! and makes every socket call there. Its sockets never wait (FIONBIO):
//! a call that would is kept, with the socket and what it waits for, and
//! made again when WaitSelect says the socket is ready - or given up when
//! its time is up (SO_RCVTIMEO, SO_SNDTIMEO, poll's timeout). The task
//! waits on every socket and on its own signal, which a thread sends with
//! a call, in the one WaitSelect. A call is a `Call` on the caller's
//! stack, which the caller waits on (a futex) until the net task has
//! answered it.
//!
//! **Linux's numbers** are the program's, as musl's headers have them;
//! bsdsocket.library's are BSD's. Addresses (a family of 16 bits, where
//! BSD has a length and a family of 8), the options, the message flags
//! and the error numbers are made one from the other here. AF_INET6 is
//! 10 for the program, 28 for the library.
//!
//! **What is not had:** AF_UNIX - socketpair gives two TCP sockets
//! connected over the loopback instead; descriptors passed in a message
//! (SCM_RIGHTS); SIGPIPE, which a write to a socket closed at the other
//! end does not raise (it fails with EPIPE, as with MSG_NOSIGNAL).
//!
//! **The program's end** ends the net task before the threads: the
//! calls it still has fail with ECONNABORTED, and the library is closed
//! with every socket left.

const std = @import("std");
const sdk = @import("sdk");
const rt = @import("poweros.zig");
const files = @import("files.zig");
const unix = @import("unix.zig");
const events = @import("events.zig");
const futex = @import("futex.zig");
const errno = @import("errno.zig");
const exec = sdk.exec;
const dos = sdk.dos;
const bsd = sdk.bsdsocket;
const SocketBase = sdk.interface.bsdsocket.SocketBase;
const ExecBase = sdk.interface.exec.ExecBase;
const Tag = sdk.utility.TagItem;
const E = errno.E;

// --- Linux's numbers, and BSD's for them -----------------------------------

const L = struct {
    const AF_UNSPEC = 0;
    const AF_UNIX = 1;
    const AF_INET = 2;
    const AF_INET6 = 10;
    const SOCK_NONBLOCK = 0o4000;
    const SOCK_CLOEXEC = 0o2000000;
    const SOL_SOCKET = 1;
    const MSG_TRUNC = 0x20;
    const MSG_CTRUNC = 0x08;
    const MSG_DONTWAIT = 0x40;
    const MSG_WAITALL = 0x100;
};

/// A BSD error number as Linux's: the first 34 are the same.
pub fn fromBsd(code: i32) isize {
    return switch (code) {
        1...34 => code,
        bsd.EWOULDBLOCK => E.AGAIN,
        bsd.EINPROGRESS => 115,
        bsd.EALREADY => 114,
        bsd.ENOTSOCK => 88,
        bsd.EDESTADDRREQ => 89,
        bsd.EMSGSIZE => 90,
        bsd.EPROTOTYPE => 91,
        bsd.ENOPROTOOPT => 92,
        bsd.EPROTONOSUPPORT => 93,
        bsd.ESOCKTNOSUPPORT => 94,
        bsd.EOPNOTSUPP => 95,
        bsd.EPFNOSUPPORT => 96,
        bsd.EAFNOSUPPORT => 97,
        bsd.EADDRINUSE => 98,
        bsd.EADDRNOTAVAIL => 99,
        bsd.ENETDOWN => 100,
        bsd.ENETUNREACH => 101,
        bsd.ENETRESET => 102,
        bsd.ECONNABORTED => 103,
        bsd.ECONNRESET => 104,
        bsd.ENOBUFS => 105,
        bsd.EISCONN => 106,
        bsd.ENOTCONN => 107,
        bsd.ESHUTDOWN => 108,
        bsd.ETOOMANYREFS => 109,
        bsd.ETIMEDOUT => 110,
        bsd.ECONNREFUSED => 111,
        bsd.EHOSTDOWN => 112,
        bsd.EHOSTUNREACH => 113,
        else => E.IO,
    };
}

const EINPROGRESS = 115;
const ECONNABORTED = 103;
const EAFNOSUPPORT = 97;
const ENOPROTOOPT = 92;
const ENOTSOCK = 88;
const EOPNOTSUPP = 95;

/// A BSD address: room for an IPv6 one.
const Addr = struct {
    bytes: [28]u8 align(4) = @splat(0),
    len: u32 = 0,

    fn any(a: *Addr) *bsd.sockaddr {
        return @ptrCast(&a.bytes);
    }
};

/// The program's address as the library's; an errno for a family it has
/// not.
fn toBsd(addr: [*]const u8, len: usize, out: *Addr) isize {
    if (len < 2) return -E.INVAL;
    const family = std.mem.readInt(u16, addr[0..2], .little);
    switch (family) {
        L.AF_INET => {
            if (len < 16) return -E.INVAL;
            @memcpy(out.bytes[2..16], addr[2..16]);
            out.bytes[0] = 16;
            out.bytes[1] = bsd.AF_INET;
            out.len = 16;
        },
        L.AF_INET6 => {
            if (len < 28) return -E.INVAL;
            @memcpy(out.bytes[2..28], addr[2..28]);
            out.bytes[0] = 28;
            out.bytes[1] = bsd.AF_INET6;
            out.len = 28;
        },
        L.AF_UNSPEC => {
            out.bytes[0] = 16;
            out.bytes[1] = bsd.AF_UNSPEC;
            out.len = 16;
        },
        else => return -EAFNOSUPPORT,
    }
    return 0;
}

/// The library's address into the program's `addr`, of `*len` bytes; the
/// whole address's length into `*len`, as Linux has it.
fn fromBsdAddr(a: *const Addr, addr: ?[*]u8, len: ?*u32) void {
    const room = len orelse return;
    var linux: [28]u8 = @splat(0);
    const family = a.bytes[1];
    const size: u32 = if (family == bsd.AF_INET6) 28 else 16;
    @memcpy(linux[2..size], a.bytes[2..size]);
    const lf: u16 = switch (family) {
        bsd.AF_INET => L.AF_INET,
        bsd.AF_INET6 => L.AF_INET6,
        else => L.AF_UNSPEC,
    };
    std.mem.writeInt(u16, linux[0..2], lf, .little);
    if (addr) |out| @memcpy(out[0..@min(room.*, size)], linux[0..@min(room.*, size)]);
    room.* = size;
}

/// A Linux socket option as the library's, or null for one it has not.
fn optionToBsd(level: usize, option: usize) ?struct { level: i32, option: i32 } {
    return switch (level) {
        L.SOL_SOCKET => .{ .level = bsd.SOL_SOCKET, .option = switch (option) {
            2 => bsd.SO_REUSEADDR,
            3 => bsd.SO_TYPE,
            4 => bsd.SO_ERROR,
            6 => bsd.SO_BROADCAST,
            7 => bsd.SO_SNDBUF,
            8 => bsd.SO_RCVBUF,
            9 => bsd.SO_KEEPALIVE,
            13 => bsd.SO_LINGER,
            25 => bsd.SO_BINDTODEVICE,
            else => return null,
        } },
        bsd.IPPROTO_TCP => if (option == 1) .{ .level = bsd.IPPROTO_TCP, .option = bsd.TCP_NODELAY } else null,
        bsd.IPPROTO_IP => .{ .level = bsd.IPPROTO_IP, .option = switch (option) {
            32 => bsd.IP_MULTICAST_IF,
            33 => bsd.IP_MULTICAST_TTL,
            34 => bsd.IP_MULTICAST_LOOP,
            35 => bsd.IP_ADD_MEMBERSHIP,
            36 => bsd.IP_DROP_MEMBERSHIP,
            else => return null,
        } },
        bsd.IPPROTO_IPV6 => .{ .level = bsd.IPPROTO_IPV6, .option = switch (option) {
            16 => bsd.IPV6_UNICAST_HOPS,
            17 => bsd.IPV6_MULTICAST_IF,
            18 => bsd.IPV6_MULTICAST_HOPS,
            19 => bsd.IPV6_MULTICAST_LOOP,
            20 => bsd.IPV6_JOIN_GROUP,
            21 => bsd.IPV6_LEAVE_GROUP,
            26 => bsd.IPV6_V6ONLY,
            else => return null,
        } },
        else => null,
    };
}

// --- The net task ------------------------------------------------------------

const Op = enum { socket, bind, connect, listen, accept, send, recv, recvmsg, shutdown, getsockname, getpeername, setsockopt, getsockopt, close, ioctl, poll };

/// A socket in a poll: its descriptor, what is asked, what it is.
pub const PollItem = struct {
    sock: i32,
    events: i16,
    revents: i16 = 0,
};

pub const POLLIN = 0x001;
pub const POLLPRI = 0x002;
pub const POLLOUT = 0x004;

const Call = struct {
    op: Op,
    sock: i32 = -1,
    /// The op's numbers and pointers.
    a: [4]usize = .{ 0, 0, 0, 0 },
    addr: Addr = .{},
    /// Whether a call that would wait answers EAGAIN instead.
    nonblock: bool = false,
    /// MSG_WAITALL, or a blocking stream send: until all of it is done.
    all: bool = false,
    /// When it is given up, by the counter's nanoseconds.
    deadline: ?u64 = null,
    /// How much a send or a recv has done so far; for connect, 1 once it
    /// is under way.
    progress: usize = 0,
    poll: []PollItem = &.{},
    /// A poll's events.gen as its caller saw it: once it moves on, an
    /// eventfd among the caller's descriptors may be ready, and the poll
    /// is answered for the caller to look again. The same of unix.gen,
    /// when the caller's descriptors have AF_UNIX sockets among them.
    gen: u32 = 0,
    ugen: ?u32 = null,
    result: isize = 0,
    /// 1 once answered: the futex the caller waits on.
    done: u32 = 0,
    /// The caller is leaving (the program's end on the main task): the
    /// call is answered at once.
    give_up: u32 = 0,
    /// What it waits for: a socket ready to be read or written, or the
    /// poll's sockets.
    wait_sock: i32 = -1,
    wait_write: bool = false,
    next: ?*Call = null,
};

const State = enum(u32) { idle, starting, running, failed, ended };

var state: u32 = @intFromEnum(State.idle);
var net_task: ?*exec.Task = null;
var wake_mask: u32 = 0;
var queue: ?*Call = null;
var queue_lock: exec.Lock = undefined;
var stop: bool = false;
var end_msg: exec.Message = .{};
/// Where the net task's end comes (NP_EndMsg): a port that signals no
/// one - the first socket call, on any thread, starts the net task, and
/// its port would be that thread's, signalling it (or, gone by then, a
/// task no more) while the main task waits for the end (`end`).
var reaper_port: exec.MsgPort = .{ .flags = exec.PA_IGNORE };
var reaper: ?*exec.MsgPort = null;

pub fn init() void {
    rt.sys.InitLock(&queue_lock, "C net", exec.LOCKORDER_DRIVER, 0);
}

/// The net task started, if it is not yet; false when bsdsocket.library
/// cannot be had.
fn ensure() bool {
    while (true) {
        const s: State = @enumFromInt(@atomicLoad(u32, &state, .acquire));
        switch (s) {
            .running => return true,
            .failed, .ended => return false,
            .starting => _ = futex.wait(&state, @intFromEnum(State.starting), null),
            .idle => {
                if (@cmpxchgStrong(u32, &state, @intFromEnum(State.idle), @intFromEnum(State.starting), .acq_rel, .acquire) != null) continue;
                reaper_port.msg_list.init(.message);
                reaper = &reaper_port;
                end_msg.reply_port = reaper;
                end_msg.length = @sizeOf(exec.Message);
                const tags = [_]Tag{
                    .{ .tag = dos.NP_Entry, .data = @intFromPtr(&netEntry) },
                    .{ .tag = dos.NP_Name, .data = @intFromPtr("C net") },
                    .{ .tag = dos.NP_StackSize, .data = 64 * 1024 },
                    .{ .tag = dos.NP_EndMsg, .data = @intFromPtr(&end_msg) },
                    .{ .tag = sdk.utility.TAG_DONE, .data = 0 },
                };
                if (reaper == null or rt.dos.CreateNewProc(&tags) == null) {
                    @atomicStore(u32, &state, @intFromEnum(State.failed), .release);
                    _ = futex.wake(&state, std.math.maxInt(u32));
                    return false;
                }
            },
        }
    }
}

/// `c` made on the net task; its answer.
fn submit(c: *Call) isize {
    if (!ensure()) return -E.NOSYS;
    rt.sys.AcquireLock(&queue_lock);
    if (stop) {
        rt.sys.ReleaseLock(&queue_lock);
        return -ECONNABORTED;
    }
    c.next = queue;
    queue = c;
    rt.sys.ReleaseLock(&queue_lock);
    rt.sys.Signal(net_task.?, wake_mask);
    // The main task does not leave while the net task may still write to
    // the call on its stack: a thread's exit has the call given up first.
    while (@atomicLoad(u32, &c.done, .acquire) == 0) {
        if (futex.waitStay(&c.done, 0) == .exit_asked and @atomicLoad(u32, &c.give_up, .acquire) == 0) {
            @atomicStore(u32, &c.give_up, 1, .release);
            rt.sys.Signal(net_task.?, wake_mask);
        }
    }
    @import("thread.zig").leaveIfAsked();
    return c.result;
}

fn answer(c: *Call, result: isize) void {
    c.result = result;
    @atomicStore(u32, &c.done, 1, .release);
    _ = futex.wake(&c.done, 1);
}

/// What a step of a call comes to: answered, or waiting.
const Step = enum { done, wait };

var base: *SocketBase = undefined;

fn lastError() isize {
    return -fromBsd(base.Errno());
}

fn wouldBlock() bool {
    return base.Errno() == bsd.EWOULDBLOCK;
}

/// For a call that would wait: EAGAIN if it may not, else wait on `sock`.
fn waitFor(c: *Call, sock: i32, write: bool) Step {
    if (c.nonblock) {
        answer(c, -E.AGAIN);
        return .done;
    }
    c.wait_sock = sock;
    c.wait_write = write;
    return .wait;
}

/// One go at `c` on the net task.
fn step(c: *Call) Step {
    var one: u32 = 1;
    switch (c.op) {
        .socket => {
            const s = base.Socket(@intCast(c.a[0]), @intCast(c.a[1]), @intCast(c.a[2]));
            if (s < 0) return finish(c, lastError());
            _ = base.IoctlSocket(s, bsd.FIONBIO, &one);
            return finish(c, s);
        },
        .bind => return finish(c, if (base.Bind(c.sock, c.addr.any(), c.addr.len) < 0) lastError() else 0),
        .listen => return finish(c, if (base.Listen(c.sock, @intCast(c.a[0])) < 0) lastError() else 0),
        .connect => {
            if (c.progress == 0) {
                c.progress = 1;
                if (base.Connect(c.sock, c.addr.any(), c.addr.len) == 0) return finish(c, 0);
                if (base.Errno() != bsd.EINPROGRESS) return finish(c, lastError());
                if (c.nonblock) return finish(c, -EINPROGRESS);
                c.wait_sock = c.sock;
                c.wait_write = true;
                return .wait;
            }
            // Writable: connected, or the reason it is not.
            var err: i32 = 0;
            var len: u32 = @sizeOf(i32);
            _ = base.GetSockOpt(c.sock, bsd.SOL_SOCKET, bsd.SO_ERROR, &err, &len);
            return finish(c, if (err != 0) -fromBsd(err) else 0);
        },
        .accept => {
            c.addr.len = c.addr.bytes.len;
            const s = base.Accept(c.sock, c.addr.any(), &c.addr.len);
            if (s >= 0) {
                _ = base.IoctlSocket(s, bsd.FIONBIO, &one);
                return finish(c, s);
            }
            if (wouldBlock()) return waitFor(c, c.sock, false);
            return finish(c, lastError());
        },
        .send => {
            const buf: [*]const u8 = @ptrFromInt(c.a[0]);
            const len = c.a[1];
            const to: ?*const bsd.sockaddr = if (c.addr.len != 0) c.addr.any() else null;
            const left: u32 = @intCast(@min(len - c.progress, std.math.maxInt(i32)));
            const n = base.SendTo(c.sock, buf + c.progress, left, @truncate(c.a[2]), to, c.addr.len);
            if (n >= 0) {
                c.progress += @intCast(n);
                if (c.all and c.progress < len) return waitFor(c, c.sock, true);
                return finish(c, @intCast(c.progress));
            }
            if (wouldBlock()) {
                if (c.progress > 0 and (c.nonblock or !c.all)) return finish(c, @intCast(c.progress));
                return waitFor(c, c.sock, true);
            }
            return finish(c, if (c.progress > 0) @intCast(c.progress) else lastError());
        },
        .recv => {
            const buf: [*]u8 = @ptrFromInt(c.a[0]);
            const len = c.a[1];
            const want: u32 = @intCast(@min(len - c.progress, std.math.maxInt(i32)));
            c.addr.len = c.addr.bytes.len;
            const from: ?*bsd.sockaddr = if (c.a[3] != 0) c.addr.any() else null;
            const n = base.RecvFrom(c.sock, buf + c.progress, want, @truncate(c.a[2]), from, if (from != null) &c.addr.len else null);
            if (n > 0) {
                c.progress += @intCast(n);
                if (c.all and c.progress < len) return waitFor(c, c.sock, false);
                return finish(c, @intCast(c.progress));
            }
            if (n == 0) return finish(c, @intCast(c.progress));
            if (wouldBlock()) {
                if (c.progress > 0 and c.nonblock) return finish(c, @intCast(c.progress));
                return waitFor(c, c.sock, false);
            }
            return finish(c, if (c.progress > 0) @intCast(c.progress) else lastError());
        },
        .recvmsg => {
            const msg: *bsd.msghdr = @ptrFromInt(c.a[0]);
            const n = base.RecvMsg(c.sock, msg, @truncate(c.a[2]));
            if (n >= 0) return finish(c, n);
            if (wouldBlock()) return waitFor(c, c.sock, false);
            return finish(c, lastError());
        },
        .shutdown => return finish(c, if (base.Shutdown(c.sock, @intCast(c.a[0])) < 0) lastError() else 0),
        .getsockname, .getpeername => {
            c.addr.len = c.addr.bytes.len;
            const r = if (c.op == .getsockname) base.GetSockName(c.sock, c.addr.any(), &c.addr.len) else base.GetPeerName(c.sock, c.addr.any(), &c.addr.len);
            return finish(c, if (r < 0) lastError() else 0);
        },
        .setsockopt => return finish(c, if (base.SetSockOpt(c.sock, @intCast(c.a[0]), @intCast(c.a[1]), @ptrFromInt(c.a[2]), @intCast(c.a[3])) < 0) lastError() else 0),
        .getsockopt => {
            const len: *u32 = @ptrFromInt(c.a[3]);
            return finish(c, if (base.GetSockOpt(c.sock, @intCast(c.a[0]), @intCast(c.a[1]), @ptrFromInt(c.a[2]), len) < 0) lastError() else 0);
        },
        .close => return finish(c, if (base.CloseSocket(c.sock) < 0) lastError() else 0),
        .ioctl => return finish(c, if (base.IoctlSocket(c.sock, @intCast(c.a[0]), @ptrFromInt(c.a[1])) < 0) lastError() else 0),
        .poll => {
            const ready = pollNow(c.poll);
            const stale = @atomicLoad(u32, &events.gen, .acquire) != c.gen or
                (if (c.ugen) |u| unix.gen() != u else false);
            if (ready > 0 or stale or c.deadline == null and c.a[0] == 0) return finish(c, ready);
            if (c.deadline) |d| if (rt.nowNanos() >= d) return finish(c, 0);
            return .wait;
        },
    }
}

fn finish(c: *Call, result: isize) Step {
    answer(c, result);
    return .done;
}

/// The poll's sockets as they are now: each one's revents, how many are
/// ready.
fn pollNow(items: []PollItem) isize {
    var r: bsd.fd_set = .{};
    var w: bsd.fd_set = .{};
    var x: bsd.fd_set = .{};
    var top: i32 = -1;
    for (items) |it| {
        if (it.events & POLLIN != 0) r.set(it.sock);
        if (it.events & POLLOUT != 0) w.set(it.sock);
        if (it.events & POLLPRI != 0) x.set(it.sock);
        top = @max(top, it.sock);
    }
    var zero: sdk.devices.timer.TimeVal = .{};
    var no_signals: u32 = 0;
    if (base.WaitSelect(top + 1, &r, &w, &x, &zero, &no_signals) < 0) return lastError();
    var ready: isize = 0;
    for (items) |*it| {
        it.revents = 0;
        if (r.isSet(it.sock)) it.revents |= POLLIN;
        if (w.isSet(it.sock)) it.revents |= POLLOUT;
        if (x.isSet(it.sock)) it.revents |= POLLPRI;
        if (it.revents != 0) ready += 1;
    }
    return ready;
}

/// The net task: its base, its signal, and the one WaitSelect.
fn netEntry(sys: *ExecBase) callconv(.c) void {
    _ = sys;
    const me = rt.me();
    const lib = rt.sys.OpenLibrary(sdk.interface.bsdsocket.NAME, 0);
    const sig = rt.sys.AllocSignal(-1);
    if (lib == null or sig < 0) {
        if (lib) |l| rt.sys.CloseLibrary(l);
        @atomicStore(u32, &state, @intFromEnum(State.failed), .release);
        _ = futex.wake(&state, std.math.maxInt(u32));
        return;
    }
    base = @ptrCast(lib.?);
    // As many sockets as a select can name, not the library's 64: a
    // browser's network process has a connection open to every host a
    // page draws from. Set before any socket is open, as it must be.
    const table = [_]Tag{ .{ .tag = bsd.SBTM_SETVAL(bsd.SBTC_DTABLESIZE), .data = bsd.FD_SETSIZE }, .{} };
    _ = base.SocketBaseTagList(&table);
    wake_mask = @as(u32, 1) << @intCast(sig);
    net_task = me;
    @atomicStore(u32, &state, @intFromEnum(State.running), .release);
    _ = futex.wake(&state, std.math.maxInt(u32));

    var waiting: ?*Call = null;
    while (true) {
        // The calls handed in since the last look, each tried once.
        rt.sys.AcquireLock(&queue_lock);
        var fresh = queue;
        queue = null;
        const stopping = stop;
        rt.sys.ReleaseLock(&queue_lock);
        while (fresh) |c| {
            fresh = c.next;
            if (step(c) == .wait) {
                c.next = waiting;
                waiting = c;
            }
        }
        if (stopping) break;
        // The waiting calls' sockets, and the first deadline.
        var r: bsd.fd_set = .{};
        var w: bsd.fd_set = .{};
        var x: bsd.fd_set = .{};
        var top: i32 = -1;
        var first: ?u64 = null;
        var at = waiting;
        while (at) |c| : (at = c.next) {
            if (c.op == .poll) {
                for (c.poll) |it| {
                    if (it.events & POLLIN != 0) r.set(it.sock);
                    if (it.events & POLLOUT != 0) w.set(it.sock);
                    if (it.events & POLLPRI != 0) x.set(it.sock);
                    top = @max(top, it.sock);
                }
            } else if (c.wait_write) {
                w.set(c.wait_sock);
                top = @max(top, c.wait_sock);
            } else {
                r.set(c.wait_sock);
                top = @max(top, c.wait_sock);
            }
            if (c.deadline) |d| first = if (first) |f| @min(f, d) else d;
        }
        var timeout: sdk.devices.timer.TimeVal = .{};
        var limit: ?*sdk.devices.timer.TimeVal = null;
        if (first) |d| {
            const now = rt.nowNanos();
            const left = if (d > now) d - now else 0;
            timeout = .{ .secs = @intCast(left / 1_000_000_000), .micro = @intCast(left % 1_000_000_000 / 1000) };
            limit = &timeout;
        }
        var signals: u32 = wake_mask;
        _ = base.WaitSelect(top + 1, &r, &w, &x, limit, &signals);
        // Each waiting call: ready, out of time, given up, or still waiting.
        const now = rt.nowNanos();
        var link = &waiting;
        while (link.*) |c| {
            // Taken first: an answered call is its caller's again, which may
            // be gone with it, its stack and all, as soon as it is woken.
            const next = c.next;
            const timed_out = if (c.deadline) |d| now >= d else false;
            const ready = if (c.op == .poll) true else if (c.wait_write) w.isSet(c.wait_sock) else r.isSet(c.wait_sock);
            var answered = false;
            if (@atomicLoad(u32, &c.give_up, .acquire) != 0) {
                answer(c, -E.INTR);
                answered = true;
            } else if (ready and step(c) == .done) {
                answered = true;
            } else if (timed_out) {
                answer(c, if (c.op == .poll) 0 else -E.AGAIN);
                answered = true;
            }
            if (answered) link.* = next else link = &c.next;
        }
    }
    // The program's end: every call left given up, the library closed with
    // every socket.
    while (waiting) |c| {
        waiting = c.next;
        answer(c, -ECONNABORTED);
    }
    rt.sys.CloseLibrary(@ptrCast(@alignCast(base)));
    rt.sys.FreeSignal(sig);
    @atomicStore(u32, &state, @intFromEnum(State.ended), .release);
}

/// An eventfd changed (events.zig): the net task looks at its polls
/// again, and answers those handed an older events.gen.
pub fn kick() void {
    if (@atomicLoad(u32, &state, .acquire) != @intFromEnum(State.running)) return;
    rt.sys.Signal(net_task.?, wake_mask);
}

/// The program's end: the net task ended, the calls still waiting failed.
pub fn end() void {
    if (@atomicLoad(u32, &state, .acquire) != @intFromEnum(State.running)) return;
    rt.sys.AcquireLock(&queue_lock);
    stop = true;
    rt.sys.ReleaseLock(&queue_lock);
    rt.sys.Signal(net_task.?, wake_mask);
    // Its process gone, code and all: the end message, looked for every
    // fiftieth of a second (the port signals no one). Delay, on the main
    // task, which is not ended under it.
    while (rt.sys.GetMsg(reaper.?) == null) rt.dos.Delay(1);
}

// --- The calls, as the layer's syscalls make them -----------------------------

/// The socket `fd` stands for.
fn sockOf(fd: isize) union(enum) { ok: *files.Open, err: isize } {
    const o = files.get(fd) orelse return .{ .err = -E.BADF };
    if (o.kind != .socket) return .{ .err = -ENOTSOCK };
    return .{ .ok = o };
}

fn deadlineOf(ns: u64) ?u64 {
    return if (ns == 0) null else rt.nowNanos() +| ns;
}

pub fn socket(domain: usize, kind: usize, protocol: usize) isize {
    const family: usize = switch (domain) {
        L.AF_INET => bsd.AF_INET,
        L.AF_INET6 => bsd.AF_INET6,
        else => return -EAFNOSUPPORT,
    };
    var c: Call = .{ .op = .socket, .a = .{ family, kind & 0xf, protocol, 0 } };
    const s = submit(&c);
    if (s < 0) return s;
    return install(@intCast(s), @intCast(domain), kind);
}

/// A descriptor for library socket `s`.
fn install(s: i32, domain: i32, kind: usize) isize {
    const nonblock: u32 = if (kind & L.SOCK_NONBLOCK != 0) files.O_NONBLOCK else 0;
    const o = files.newSocket(s, domain, @intCast(kind & 0xf), files.O_RDWR | nonblock) orelse {
        var c: Call = .{ .op = .close, .sock = s };
        _ = submit(&c);
        return -E.NOMEM;
    };
    const fd = files.install(o, 0, kind & L.SOCK_CLOEXEC != 0);
    if (fd < 0) files.release(o);
    return fd;
}

/// The library's socket closed, as its descriptor's last holder goes.
pub fn closeSocket(s: i32) void {
    var c: Call = .{ .op = .close, .sock = s };
    _ = submit(&c);
}

fn nonblocking(o: *const files.Open) bool {
    return o.flags & files.O_NONBLOCK != 0;
}

pub fn bind(fd: isize, addr: [*]const u8, len: usize) isize {
    const o = switch (sockOf(fd)) {
        .ok => |o| o,
        .err => |e| return e,
    };
    var c: Call = .{ .op = .bind, .sock = o.sock };
    const r = toBsd(addr, len, &c.addr);
    if (r < 0) return r;
    return submit(&c);
}

pub fn connect(fd: isize, addr: [*]const u8, len: usize) isize {
    const o = switch (sockOf(fd)) {
        .ok => |o| o,
        .err => |e| return e,
    };
    var c: Call = .{ .op = .connect, .sock = o.sock, .nonblock = nonblocking(o), .deadline = deadlineOf(o.sndtimeo) };
    const r = toBsd(addr, len, &c.addr);
    if (r < 0) return r;
    const got = submit(&c);
    return if (got == -E.AGAIN) -E.TIMEDOUT else got;
}

pub fn listen(fd: isize, backlog: usize) isize {
    const o = switch (sockOf(fd)) {
        .ok => |o| o,
        .err => |e| return e,
    };
    var c: Call = .{ .op = .listen, .sock = o.sock, .a = .{ @min(backlog, 128), 0, 0, 0 } };
    const r = submit(&c);
    if (r == 0) o.listening = true;
    return r;
}

pub fn accept(fd: isize, addr: ?[*]u8, len: ?*u32, flags: usize) isize {
    const o = switch (sockOf(fd)) {
        .ok => |o| o,
        .err => |e| return e,
    };
    var c: Call = .{ .op = .accept, .sock = o.sock, .nonblock = nonblocking(o), .deadline = deadlineOf(o.rcvtimeo) };
    const s = submit(&c);
    if (s < 0) return s;
    fromBsdAddr(&c.addr, addr, len);
    return install(@intCast(s), o.domain, @as(usize, @intCast(o.sock_type)) | (flags & (L.SOCK_NONBLOCK | L.SOCK_CLOEXEC)));
}

pub fn sendto(fd: isize, buf: [*]const u8, len: usize, flags: usize, addr: ?[*]const u8, addr_len: usize) isize {
    const o = switch (sockOf(fd)) {
        .ok => |o| o,
        .err => |e| return e,
    };
    const nonblock = nonblocking(o) or flags & L.MSG_DONTWAIT != 0;
    var c: Call = .{
        .op = .send,
        .sock = o.sock,
        .a = .{ @intFromPtr(buf), len, flags & 0x7, 0 },
        .nonblock = nonblock,
        .all = !nonblock and o.sock_type == bsd.SOCK_STREAM,
        .deadline = deadlineOf(o.sndtimeo),
    };
    if (addr) |a| {
        const r = toBsd(a, addr_len, &c.addr);
        if (r < 0) return r;
    }
    return submit(&c);
}

pub fn recvfrom(fd: isize, buf: [*]u8, len: usize, flags: usize, addr: ?[*]u8, addr_len: ?*u32) isize {
    const o = switch (sockOf(fd)) {
        .ok => |o| o,
        .err => |e| return e,
    };
    var c: Call = .{
        .op = .recv,
        .sock = o.sock,
        .a = .{ @intFromPtr(buf), len, flags & 0x7, @intFromBool(addr_len != null) },
        .nonblock = nonblocking(o) or flags & L.MSG_DONTWAIT != 0,
        .all = flags & L.MSG_WAITALL != 0,
        .deadline = deadlineOf(o.rcvtimeo),
    };
    const r = submit(&c);
    if (r >= 0 and addr_len != null) fromBsdAddr(&c.addr, addr, addr_len);
    return r;
}

/// Linux's struct msghdr, as musl's AArch64 lays it out.
pub const LinuxMsg = extern struct {
    name: ?[*]u8,
    namelen: u32,
    pad1: u32,
    iov: [*]files.Iovec,
    iovlen: i32,
    pad2: u32,
    control: ?*anyopaque,
    controllen: u32,
    pad3: u32,
    flags: i32,
};

/// sendmsg: its buffers gathered into one send - a datagram is one - and
/// its control messages left out.
pub fn sendmsg(fd: isize, msg: *const LinuxMsg, flags: usize) isize {
    const iov = msg.iov[0..@intCast(msg.iovlen)];
    var total: usize = 0;
    for (iov) |v| total += v.len;
    if (iov.len == 1) return sendto(fd, iov[0].base, iov[0].len, flags, msg.name, msg.namelen);
    const block = rt.alloc(@max(total, 1)) orelse return -E.NOMEM;
    defer rt.free(block, @max(total, 1));
    var at: usize = 0;
    for (iov) |v| {
        @memcpy(block[at..][0..v.len], v.base[0..v.len]);
        at += v.len;
    }
    return sendto(fd, block, total, flags, msg.name, msg.namelen);
}

/// recvmsg: bsdsocket.library's, on its own msghdr and iovecs.
pub fn recvmsg(fd: isize, msg: *LinuxMsg, flags: usize) isize {
    const o = switch (sockOf(fd)) {
        .ok => |o| o,
        .err => |e| return e,
    };
    const count: usize = @intCast(@max(msg.iovlen, 0));
    if (count > 16) return -E.INVAL;
    var iov: [16]bsd.iovec = undefined;
    for (msg.iov[0..count], iov[0..count]) |v, *b| b.* = .{ .iov_base = v.base, .iov_len = @intCast(@min(v.len, std.math.maxInt(u32))) };
    var name: Addr = .{};
    var m: bsd.msghdr = .{
        .msg_name = if (msg.name != null) @ptrCast(&name.bytes) else null,
        .msg_namelen = name.bytes.len,
        .msg_iov = &iov,
        .msg_iovlen = @intCast(count),
        .msg_control = msg.control,
        .msg_controllen = msg.controllen,
    };
    var c: Call = .{
        .op = .recvmsg,
        .sock = o.sock,
        .a = .{ @intFromPtr(&m), 0, flags & 0x7, 0 },
        .nonblock = nonblocking(o) or flags & L.MSG_DONTWAIT != 0,
        .deadline = deadlineOf(o.rcvtimeo),
    };
    const r = submit(&c);
    if (r < 0) return r;
    if (msg.name != null) {
        name.len = m.msg_namelen;
        fromBsdAddr(&name, msg.name, &msg.namelen);
    }
    msg.controllen = m.msg_controllen;
    var out: i32 = 0;
    if (m.msg_flags & bsd.MSG_TRUNC != 0) out |= L.MSG_TRUNC;
    if (m.msg_flags & bsd.MSG_CTRUNC != 0) out |= L.MSG_CTRUNC;
    msg.flags = out;
    return r;
}

pub fn shutdown(fd: isize, how: usize) isize {
    const o = switch (sockOf(fd)) {
        .ok => |o| o,
        .err => |e| return e,
    };
    var c: Call = .{ .op = .shutdown, .sock = o.sock, .a = .{ how, 0, 0, 0 } };
    return submit(&c);
}

pub fn sockName(fd: isize, addr: ?[*]u8, len: ?*u32, peer: bool) isize {
    const o = switch (sockOf(fd)) {
        .ok => |o| o,
        .err => |e| return e,
    };
    var c: Call = .{ .op = if (peer) .getpeername else .getsockname, .sock = o.sock };
    const r = submit(&c);
    if (r == 0) fromBsdAddr(&c.addr, addr, len);
    return r;
}

/// A struct timeval's nanoseconds, as SO_RCVTIMEO takes it.
fn timevalNanos(value: [*]const u8, len: usize) ?u64 {
    if (len < 16) return null;
    const secs = std.mem.readInt(i64, value[0..8], .little);
    const usecs = std.mem.readInt(i64, value[8..16], .little);
    if (secs < 0 or usecs < 0) return null;
    return @as(u64, @intCast(secs)) * 1_000_000_000 + @as(u64, @intCast(usecs)) * 1000;
}

pub fn setsockopt(fd: isize, level: usize, option: usize, value: [*]const u8, len: usize) isize {
    const o = switch (sockOf(fd)) {
        .ok => |o| o,
        .err => |e| return e,
    };
    if (level == L.SOL_SOCKET) switch (option) {
        20, 66 => { // SO_RCVTIMEO
            o.rcvtimeo = timevalNanos(value, len) orelse return -E.INVAL;
            return 0;
        },
        21, 67 => { // SO_SNDTIMEO
            o.sndtimeo = timevalNanos(value, len) orelse return -E.INVAL;
            return 0;
        },
        // SO_REUSEPORT, SO_OOBINLINE, SO_DONTROUTE, SO_PRIORITY, SO_PASSCRED,
        // SO_RCVLOWAT, SO_SNDLOWAT: let be.
        15, 10, 5, 12, 16, 18, 19 => return 0,
        else => {},
    };
    if (level == bsd.IPPROTO_TCP and option != 1) return 0; // the keep-alive's times, TCP_QUICKACK...
    if (level == bsd.IPPROTO_IP and (option == 1 or option == 2)) return 0; // IP_TOS, IP_TTL
    const b = optionToBsd(level, option) orelse return -ENOPROTOOPT;
    var c: Call = .{ .op = .setsockopt, .sock = o.sock, .a = .{ @bitCast(@as(isize, b.level)), @bitCast(@as(isize, b.option)), @intFromPtr(value), len } };
    return submit(&c);
}

pub fn getsockopt(fd: isize, level: usize, option: usize, value: [*]u8, len: *u32) isize {
    const o = switch (sockOf(fd)) {
        .ok => |o| o,
        .err => |e| return e,
    };
    const int = struct {
        fn put(v: [*]u8, l: *u32, x: i32) isize {
            if (l.* < 4) return -E.INVAL;
            std.mem.writeInt(i32, v[0..4], x, .little);
            l.* = 4;
            return 0;
        }
        fn tv(v: [*]u8, l: *u32, ns: u64) isize {
            if (l.* < 16) return -E.INVAL;
            std.mem.writeInt(i64, v[0..8], @intCast(ns / 1_000_000_000), .little);
            std.mem.writeInt(i64, v[8..16], @intCast(ns % 1_000_000_000 / 1000), .little);
            l.* = 16;
            return 0;
        }
    };
    if (level == L.SOL_SOCKET) switch (option) {
        20, 66 => return int.tv(value, len, o.rcvtimeo),
        21, 67 => return int.tv(value, len, o.sndtimeo),
        30 => return int.put(value, len, @intFromBool(o.listening)), // SO_ACCEPTCONN
        39 => return int.put(value, len, o.domain), // SO_DOMAIN
        38 => return int.put(value, len, if (o.sock_type == bsd.SOCK_STREAM) bsd.IPPROTO_TCP else bsd.IPPROTO_UDP), // SO_PROTOCOL
        else => {},
    };
    const b = optionToBsd(level, option) orelse return -ENOPROTOOPT;
    var c: Call = .{ .op = .getsockopt, .sock = o.sock, .a = .{ @bitCast(@as(isize, b.level)), @bitCast(@as(isize, b.option)), @intFromPtr(value), @intFromPtr(len) } };
    const r = submit(&c);
    // SO_ERROR's number is BSD's.
    if (r == 0 and b.level == bsd.SOL_SOCKET and b.option == bsd.SO_ERROR and len.* >= 4) {
        const code = std.mem.readInt(i32, value[0..4], .little);
        std.mem.writeInt(i32, value[0..4], @intCast(if (code == 0) 0 else fromBsd(code)), .little);
    }
    return r;
}

/// FIONREAD: how much waits to be read.
pub fn pending(o: *files.Open, out: *c_int) isize {
    var n: u32 = 0;
    var c: Call = .{ .op = .ioctl, .sock = o.sock, .a = .{ bsd.FIONREAD, @intFromPtr(&n), 0, 0 } };
    const r = submit(&c);
    if (r == 0) out.* = @intCast(n);
    return r;
}

/// The sockets of a poll waited on for up to `timeout_ns` (null: for
/// ever, 0: only a look). How many are ready; their revents set.
pub fn poll(items: []PollItem, timeout_ns: ?u64, gen: u32, ugen: ?u32) isize {
    var c: Call = .{ .op = .poll, .poll = items, .gen = gen, .ugen = ugen, .a = .{ @intFromBool(timeout_ns == null), 0, 0, 0 } };
    c.deadline = if (timeout_ns) |t| rt.nowNanos() +| t else null;
    // AF_UNIX sockets beside: a change to any of them signals the net
    // task, which then answers the poll (its ugen is old).
    if (ugen) |seen| {
        if (!ensure()) return -E.NOSYS;
        var w: unix.Waiter = .{ .task = net_task.?, .mask = wake_mask };
        if (!unix.arm(&w, seen)) {
            c.deadline = rt.nowNanos();
            c.ugen = null;
            return submit(&c);
        }
        defer unix.disarm(&w);
        return submit(&c);
    }
    return submit(&c);
}

/// socketpair: AF_UNIX is not had, so two TCP sockets connected over the
/// loopback stand in for the pair.
pub fn socketpair(domain: usize, kind: usize, fds: *[2]i32) isize {
    if (domain != L.AF_UNIX and domain != L.AF_INET) return -EAFNOSUPPORT;
    if (kind & 0xf != bsd.SOCK_STREAM) return -EOPNOTSUPP;
    const listener = socket(L.AF_INET, bsd.SOCK_STREAM, 0);
    if (listener < 0) return listener;
    defer _ = files.close(listener);
    var addr: [16]u8 = @splat(0);
    std.mem.writeInt(u16, addr[0..2], L.AF_INET, .little);
    addr[4] = 127;
    addr[7] = 1;
    var r = bind(listener, &addr, 16);
    if (r == 0) r = listen(listener, 1);
    var len: u32 = 16;
    if (r == 0) r = sockName(listener, &addr, &len, false);
    if (r < 0) return r;
    const one = socket(L.AF_INET, kind, 0);
    if (one < 0) return one;
    r = connect(one, &addr, 16);
    if (r < 0) {
        _ = files.close(one);
        return r;
    }
    const other = accept(listener, null, null, kind & (L.SOCK_NONBLOCK | L.SOCK_CLOEXEC));
    if (other < 0) {
        _ = files.close(one);
        return other;
    }
    fds.* = .{ @intCast(one), @intCast(other) };
    return 0;
}

// --- Names ----------------------------------------------------------------------

/// musl's `struct address` (src/network/lookup.h).
const Address = extern struct {
    family: c_int,
    scopeid: c_uint,
    addr: [16]u8,
    sortkey: c_int,
};

const EAI_NONAME = -2;
const EAI_AGAIN = -3;
const EAI_FAIL = -4;
const EAI_MEMORY = -10;

/// A name's addresses, for musl's __lookup_name (sdk/c/musl.patch): how
/// many, or an EAI_ error below 0. It is looked up on the asking thread,
/// with a base of its own for that one call - the lookup may wait for
/// the name servers, and the net task does not wait.
export fn __poweros_lookup(buf: [*]Address, max: c_int, canon: [*]u8, host: [*:0]const u8, family: c_int) callconv(.c) c_int {
    const lib = rt.sys.OpenLibrary(sdk.interface.bsdsocket.NAME, 0) orelse return EAI_FAIL;
    defer rt.sys.CloseLibrary(lib);
    const sb: *SocketBase = @ptrCast(lib);
    var hints: bsd.addrinfo = .{
        .ai_family = switch (family) {
            L.AF_INET => bsd.AF_INET,
            L.AF_INET6 => bsd.AF_INET6,
            else => bsd.AF_UNSPEC,
        },
        .ai_socktype = bsd.SOCK_STREAM,
        .ai_flags = bsd.AI_CANONNAME,
    };
    var list: ?*bsd.addrinfo = null;
    const r = sb.GetAddrInfo(host, null, &hints, &list);
    if (r != 0 or list == null) return switch (r) {
        bsd.EAI_AGAIN => EAI_AGAIN,
        bsd.EAI_MEMORY => EAI_MEMORY,
        bsd.EAI_FAIL => EAI_FAIL,
        else => EAI_NONAME,
    };
    defer sb.FreeAddrInfo(list.?);
    if (list.?.ai_canonname) |cn| {
        const s = std.mem.span(cn);
        const n = @min(s.len, 255);
        @memcpy(canon[0..n], s[0..n]);
        canon[n] = 0;
    }
    var count: c_int = 0;
    var at = list;
    while (at) |ai| : (at = ai.ai_next) {
        if (count == max) break;
        const sa: [*]const u8 = @ptrCast(ai.ai_addr orelse continue);
        var a: Address = .{ .family = 0, .scopeid = 0, .addr = @splat(0), .sortkey = 0 };
        switch (sa[1]) {
            bsd.AF_INET => {
                a.family = L.AF_INET;
                @memcpy(a.addr[0..4], sa[4..8]);
            },
            bsd.AF_INET6 => {
                a.family = L.AF_INET6;
                @memcpy(a.addr[0..16], sa[8..24]);
                a.scopeid = std.mem.readInt(u32, sa[24..28], .little);
            },
            else => continue,
        }
        buf[@intCast(count)] = a;
        count += 1;
    }
    return if (count == 0) EAI_NONAME else count;
}

/// The machine's name, for uname.
pub fn hostname(out: []u8) bool {
    const lib = rt.sys.OpenLibrary(sdk.interface.bsdsocket.NAME, 0) orelse return false;
    defer rt.sys.CloseLibrary(lib);
    const sb: *SocketBase = @ptrCast(lib);
    return sb.GetHostName(out.ptr, @intCast(out.len)) == 0;
}
