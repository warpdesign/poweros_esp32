// SPDX-License-Identifier: MIT
//! Commands a program starts: posix_spawn (and so system and popen),
//! waited for with waitpid; and execve, as far as PowerOS has it.
//!
//! A command is a line dos's shell runs (`SystemTagList`), as one typed
//! at a prompt is, and as Rust's std has it (sdk/rust/std/.../process/
//! poweros.rs): `posix_spawn("C:List", {"List", "SYS:"})` is `C:List
//! SYS:`, an argument the shell or ReadArgs would take for its own put in
//! quotes; a name without a slash is the shell's to find, which is what
//! posix_spawnp's search of PATH would be; and `/bin/sh -c line` - what
//! system and popen run - is the line itself. Its return code is its exit
//! status (`WEXITSTATUS`), or 127 when it could not be started.
//!
//! **Waiting.** SystemTagList waits for the command, so each command has a
//! process of the layer's that runs it (a "waiter") and keeps its return
//! code; the command's pid is the waiter's task's number. waitpid waits
//! for it to be done.
//!
//! **Streams.** The command reads its 0 and writes its 1, as the program's
//! descriptors left them for it (`SYS_Input`, `SYS_Output`): the
//! program's own, a file, a pipe (PIPE:, files.zig), or NIL: for one
//! closed. Each is lent, held until the command ends - a pipe's end is
//! seen once the command and the program both closed it. The shell sends
//! a command's errors to its output; a 2 that is something else is the
//! line's - `*>NIL:`, or a channel of their own that a relay carries on
//! to the program's 2 (`Relay`). The program's end waits for the waiters
//! and the relays.
//!
//! **Its environment** is what the program's differs by from dos's
//! variables: a `Set` line for each one changed, an `Unset` for each local
//! one taken away, before the command. **Its drawer** is the program's
//! current one, or posix_spawn's chdir's.
//!
//! **The program's end** waits for the commands still running: the
//! waiters run the program's code, which is unloaded after.
//!
//! **execve** starts the command as posix_spawn would, waits for it and
//! ends the program with its exit status: the program is gone, the
//! command has run in its place, as far as the shell that ran the
//! program can tell. fork is not had.

const std = @import("std");
const sdk = @import("sdk");
const rt = @import("poweros.zig");
const unix = @import("unix.zig");
const files = @import("files.zig");
const paths = @import("paths.zig");
const futex = @import("futex.zig");
const errno = @import("errno.zig");
const exec = sdk.exec;
const dos = sdk.dos;
const ExecBase = sdk.interface.exec.ExecBase;
const Tag = sdk.utility.TagItem;
const E = errno.E;

const Child = struct {
    pid: u32 = 0,
    line: []u8,
    /// The program's open files lent to the command, held until it ends.
    held: [3]?*files.Open = .{ null, null, null },
    input: ?*dos.FileHandle = null,
    output: ?*dos.FileHandle = null,
    errors: ?*dos.FileHandle = null,
    /// NIL: opened for a stream the command was given none for.
    nil: [3]?*dos.FileHandle = .{ null, null, null },
    cwd: ?*dos.FileLock = null,
    /// The shell's process's name, for kill: "C command <pid>-<n>".
    name: [40]u8 = @splat(0),
    rc: i32 = 0,
    started: bool = true,
    /// 1 once the command has ended: the futex waitpid waits on.
    done: u32 = 0,
    waited: bool = false,
    end_msg: exec.Message = .{},
    next: ?*Child = null,
    relay: ?*Relay = null,
    /// The descriptors past 2 it was handed (unix.handOff): what it did
    /// not take is let go of when it ends.
    handoff: u32 = 0,
};

/// What carries a command's errors to the program's 2 when that is not
/// its output. The shell sends its commands' errors to their output, so
/// another 2 is the line's (`*>`); a channel of PIPE: takes one writer,
/// which for a pipe of the program's may be the program's own end, so
/// the shell writes the errors to a channel of their own, which a process
/// of the layer's reads and writes on to the program's file, pipe or
/// console.
const Relay = struct {
    reader: *dos.FileHandle,
    target: *files.Open,
    /// 1 once the command has ended: the shell, the channel's writer, is
    /// done with it for good.
    command_done: u32 = 0,
    end_msg: exec.Message = .{},
};

fn relayEntry(sys: *ExecBase) callconv(.c) void {
    _ = sys;
    const r: *Relay = @ptrCast(@alignCast(rt.me().user_data.?));
    var buf: [1024]u8 = undefined;
    while (true) {
        const done = @atomicLoad(u32, &r.command_done, .acquire) != 0;
        const got = rt.dos.Read(r.reader, &buf, buf.len);
        if (got > 0) {
            if (r.target.fh) |fh| _ = rt.dos.Write(fh, &buf, got);
            continue;
        }
        if (done or got < 0) break;
        // The writer has not come yet, or has gone before the command's
        // end: a tick, and again.
        rt.dos.Delay(1);
    }
    _ = rt.dos.Close(r.reader);
    files.release(r.target);
}

/// The relay of a command's errors to `target`, reading channel `name`.
fn startRelay(name: [:0]const u8, target: *files.Open) ?*Relay {
    const reader = rt.dos.Open(name, dos.MODE_OLDFILE) orelse return null;
    const block = rt.alloc(@sizeOf(Relay)) orelse {
        _ = rt.dos.Close(reader);
        return null;
    };
    const r: *Relay = @ptrCast(@alignCast(block));
    r.* = .{ .reader = reader, .target = target };
    files.retain(target);
    r.end_msg.reply_port = reaper;
    r.end_msg.length = @sizeOf(exec.Message);
    const tags = [_]Tag{
        .{ .tag = dos.NP_Entry, .data = @intFromPtr(&relayEntry) },
        .{ .tag = dos.NP_Name, .data = @intFromPtr("C command errors") },
        .{ .tag = dos.NP_StackSize, .data = 16 * 1024 },
        .{ .tag = dos.NP_UserData, .data = @intFromPtr(r) },
        .{ .tag = dos.NP_EndMsg, .data = @intFromPtr(&r.end_msg) },
        .{ .tag = sdk.utility.TAG_DONE, .data = 0 },
    };
    rt.sys.AcquireLock(&children_lock);
    waiters += 1;
    rt.sys.ReleaseLock(&children_lock);
    _ = rt.dos.CreateNewProc(&tags) orelse {
        rt.sys.AcquireLock(&children_lock);
        waiters -= 1;
        rt.sys.ReleaseLock(&children_lock);
        _ = rt.dos.Close(reader);
        files.release(target);
        rt.free(block, @sizeOf(Relay));
        return null;
    };
    return r;
}

var children: ?*Child = null;
var children_lock: exec.Lock = undefined;
/// The waiters not yet gone (their end messages not back), and the port
/// those come back to.
var waiters: usize = 0;
var reaper: ?*exec.MsgPort = null;
/// Bumped and woken as each command ends: what a wait for any waits on.
var ended_count: u32 = 0;
var count: u32 = 0;

pub fn init() bool {
    rt.sys.InitLock(&children_lock, "C commands", exec.LOCKORDER_DRIVER, 0);
    reaper = rt.sys.CreateMsgPort();
    return reaper != null;
}

/// The waiter's process: the line run, its return code kept, what it was
/// lent given back.
fn waiter(sys: *ExecBase) callconv(.c) void {
    _ = sys;
    const c: *Child = @ptrCast(@alignCast(rt.me().user_data.?));
    while (@atomicLoad(u32, &c.done, .acquire) == 2) _ = futex.wait(&c.done, 2, null);
    var tags = [_]Tag{
        .{ .tag = dos.SYS_Input, .data = @intFromPtr(c.input) },
        .{ .tag = dos.SYS_Output, .data = @intFromPtr(c.output) },
        .{ .tag = dos.NP_Error, .data = @intFromPtr(c.errors) },
        .{ .tag = dos.NP_Name, .data = @intFromPtr(&c.name) },
        .{ .tag = sdk.utility.TAG_IGNORE, .data = 0 },
        .{ .tag = sdk.utility.TAG_DONE, .data = 0 },
    };
    if (c.cwd) |lock| tags[4] = .{ .tag = dos.NP_CurrentDir, .data = @intFromPtr(lock) };
    const rc = rt.dos.SystemTagList(@ptrCast(c.line.ptr), &tags);
    if (rc < 0) {
        c.started = false;
        if (c.cwd) |lock| rt.dos.UnLock(lock);
    }
    c.rc = rc;
    if (c.relay) |r| @atomicStore(u32, &r.command_done, 1, .release);
    if (c.handoff != 0) unix.drop(c.handoff);
    for (c.held) |h| if (h) |o| files.release(o);
    for (c.nil) |n| if (n) |fh| {
        _ = rt.dos.Close(fh);
    };
    @atomicStore(u32, &c.done, 1, .release);
    _ = futex.wake(&c.done, std.math.maxInt(u32));
    _ = @atomicRmw(u32, &ended_count, .Add, 1, .release);
    _ = futex.wake(&ended_count, std.math.maxInt(u32));
}

/// A line being made, in the pool, grown as it goes.
const Line = struct {
    buf: [*]u8 = undefined,
    len: usize = 0,
    cap: usize = 0,
    failed: bool = false,

    fn put(l: *Line, bytes: []const u8) void {
        if (l.failed) return;
        if (l.len + bytes.len + 1 > l.cap) {
            const cap = @max(256, (l.len + bytes.len + 1) * 2);
            const block = rt.alloc(cap) orelse {
                l.failed = true;
                return;
            };
            if (l.cap > 0) {
                @memcpy(block[0..l.len], l.buf[0..l.len]);
                rt.free(l.buf, l.cap);
            }
            l.buf = block;
            l.cap = cap;
        }
        @memcpy(l.buf[l.len..][0..bytes.len], bytes);
        l.len += bytes.len;
        l.buf[l.len] = 0;
    }

    /// `arg` as the shell and ReadArgs take it back: as it is where
    /// nothing in it is theirs, else in quotes.
    fn quoted(l: *Line, arg: []const u8) void {
        const special = " \t\n\x1b\";<>|$`*+=";
        if (arg.len > 0 and std.mem.indexOfAny(u8, arg, special) == null) return l.put(arg);
        l.put("\"");
        for (arg) |b| switch (b) {
            '"' => l.put("*\""),
            '*' => l.put("**"),
            '\n' => l.put("*N"),
            0x1b => l.put("*E"),
            '$' => l.put("*$"),
            '`' => l.put("*`"),
            else => l.put(&.{b}),
        };
        l.put("\"");
    }

    fn free(l: *Line) void {
        if (l.cap > 0) rt.free(l.buf, l.cap);
        l.cap = 0;
    }
};

/// The lines for `path` and `argv`: the environment's changes, the
/// command, where its errors go.
/// `/bin/sh -c line`: a line for dos's shell, which system and popen run.
fn isShellLine(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) bool {
    const p = std.mem.span(path);
    const base = if (std.mem.lastIndexOfScalar(u8, p, '/')) |at| p[at + 1 ..] else p;
    if (!std.mem.eql(u8, base, "sh") or argv[0] == null or argv[1] == null) return false;
    return std.mem.eql(u8, std.mem.span(argv[1].?), "-c") and argv[2] != null;
}

fn makeLine(l: *Line, path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, envp: ?[*:null]const ?[*:0]const u8, errors: []const u8, handoff: u32) void {
    // No line's return code stops the lines after it, nor makes the shell
    // say it failed: the program reads the code.
    l.put("FailAt 2147483647\n");
    if (envp) |env| environment(l, env);
    if (handoff != 0) {
        var buf: [16]u8 = undefined;
        l.put("Set " ++ files.handoff_var ++ " ");
        l.put(std.fmt.bufPrint(&buf, "{d}", .{handoff}) catch unreachable);
        l.put("\n");
    }
    const p = std.mem.span(path);
    if (isShellLine(path, argv)) {
        // /bin/sh -c line: the line, for dos's shell.
        l.put(std.mem.span(argv[2].?));
    } else {
        var name_buf: paths.Buffer = undefined;
        const name: []const u8 = if (std.mem.indexOfAny(u8, p, "/:") != null)
            std.mem.span(paths.toDos(path, &name_buf) orelse path)
        else
            p;
        l.quoted(name);
        if (argv[0] != null) {
            var i: usize = 1;
            while (argv[i]) |arg| : (i += 1) {
                l.put(" ");
                l.quoted(std.mem.span(arg));
            }
        }
    }
    l.put(errors);
    l.put("\n");
}

/// A `Set` for each variable of `env` that dos's has not as it is, an
/// `Unset` for each local one `env` does not have.
fn environment(l: *Line, env: [*:null]const ?[*:0]const u8) void {
    var value: [1024]u8 = undefined;
    var i: usize = 0;
    while (env[i]) |entry| : (i += 1) {
        const e = std.mem.span(entry);
        const eq = std.mem.indexOfScalar(u8, e, '=') orelse continue;
        if (eq == 0 or eq >= 200) continue;
        var name: [201]u8 = undefined;
        @memcpy(name[0..eq], e[0..eq]);
        name[eq] = 0;
        const want = e[eq + 1 ..];
        const got = rt.dos.GetVar(@ptrCast(&name), &value, value.len, dos.GVF_BINARY_VAR | dos.GVF_DONT_NULL_TERM);
        if (got >= 0 and @as(usize, @intCast(got)) == want.len and std.mem.eql(u8, value[0..want.len], want)) continue;
        l.put("Set ");
        l.quoted(e[0..eq]);
        l.put(" ");
        l.quoted(want);
        l.put("\n");
    }
    const me = rt.me();
    if (me.node.type != .process) return;
    const process: *dos.Process = @ptrCast(me);
    var node = process.local_vars.head;
    while (node) |n| : (node = n.succ) {
        if (n.succ == null) break;
        const v: *dos.LocalVar = @ptrCast(n);
        if (v.var_type != dos.LV_VAR) continue;
        const name = std.mem.span(v.name);
        var j: usize = 0;
        var found = false;
        while (env[j]) |entry| : (j += 1) {
            const e = std.mem.span(entry);
            if (e.len > name.len and e[name.len] == '=' and std.ascii.eqlIgnoreCase(e[0..name.len], name)) {
                found = true;
                break;
            }
        }
        if (found) continue;
        l.put("Unset ");
        l.quoted(name);
        l.put("\n");
    }
}

/// posix_spawn's work, once its file actions are read
/// (sdk/c/musl/src/process/posix_spawn.c): what the command's 0, 1 and 2
/// are (the program's descriptors, or -1), and its drawer. 0, or an
/// errno.
export fn __poweros_spawn(pid: ?*i32, path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, envp: ?[*:null]const ?[*:0]const u8, fds: [*]const c_int, nfds: c_int, cwd: ?[*:0]const u8, cwd_fd: c_int) callconv(.c) c_int {
    const n: usize = @intCast(@max(nfds, 3));
    const r = spawn(path, argv, envp, fds[0..3], fds[3..n], cwd, cwd_fd);
    if (r < 0) return @intCast(-r);
    if (pid) |p| p.* = @intCast(r);
    return 0;
}

/// The command started: its pid, or an errno below 0. `fds` are its 0,
/// 1 and 2; `beyond` its 3 and on, each the program's descriptor it is to
/// have there, or -1.
pub fn spawn(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, envp: ?[*:null]const ?[*:0]const u8, fds: *const [3]c_int, beyond: []const c_int, cwd: ?[*:0]const u8, cwd_fd: c_int) isize {
    // A program named by its path is there, or posix_spawn fails as
    // Linux's does (ENOENT, EACCES for a drawer) - the shell would only
    // say so once the command had run, and a caller that tries one place
    // after another would take the first for started.
    if (!isShellLine(path, argv)) {
        const p = std.mem.span(path);
        if (std.mem.indexOfAny(u8, p, "/:") != null) {
            var name_buf: paths.Buffer = undefined;
            const name = paths.toDos(path, &name_buf) orelse return -E.NAMETOOLONG;
            const lock = rt.dos.Lock(name, dos.SHARED_LOCK) orelse return -errno.fromDos(rt.dos.IoErr());
            defer rt.dos.UnLock(lock);
            var fib: dos.FileInfoBlock = .{};
            if (rt.dos.Examine(lock, &fib) and dos.isDirectory(fib.dir_entry_type)) return -E.ACCES;
        }
    }
    var held: [3]?*files.Open = .{ null, null, null };
    for (fds, &held) |fd, *h| {
        if (fd < 0) continue;
        h.* = files.get(fd) orelse return -E.BADF;
    }
    // Past 2: handed over through the registry, for its layer to take.
    // What may not leave the program is not handed (trace says which).
    var hand_fds: [unix.max_handoff]i32 = undefined;
    var hand_opens: [unix.max_handoff]*files.Open = undefined;
    var hand_count: usize = 0;
    for (beyond, 3..) |from, to| {
        if (from < 0) continue;
        const o = files.get(from) orelse continue;
        if (!files.transferable(o) or hand_count == unix.max_handoff) {
            rt.log("descriptor {d} is not handed to a command (kind {s})", .{ from, @tagName(o.kind) });
            continue;
        }
        files.retain(o);
        hand_fds[hand_count] = @intCast(to);
        hand_opens[hand_count] = o;
        hand_count += 1;
    }
    const handed = unix.handOff(hand_fds[0..hand_count], hand_opens[0..hand_count]);
    if (handed < 0) {
        for (hand_opens[0..hand_count]) |o| files.release(o);
        return handed;
    }
    const handoff: u32 = @intCast(handed);
    // Its errors: its output's (2 and 1 one file, or one dos handle),
    // NIL:'s, or a relay's channel.
    var channel_buf: [40]u8 = undefined;
    var errors_buf: [48]u8 = undefined;
    var errors: []const u8 = "";
    var relay_name: ?[:0]const u8 = null;
    const same_handle = held[1] != null and held[2] != null and held[1].?.fh == held[2].?.fh;
    if (held[2] != held[1] and !same_handle) {
        if (held[2] == null or held[2].?.fh == null) {
            errors = " *>NIL:";
        } else {
            const n = @atomicRmw(u32, &count, .Add, 1, .monotonic);
            const name = std.fmt.bufPrintZ(&channel_buf, "PIPE:c-{d}-e{d}", .{ rt.main_task.id, n }) catch return -E.NAMETOOLONG;
            relay_name = name;
            errors = std.fmt.bufPrint(&errors_buf, " *>{s}", .{name}) catch return -E.NAMETOOLONG;
        }
    }
    var l: Line = .{};
    makeLine(&l, path, argv, envp, errors, handoff);
    if (l.failed) {
        l.free();
        if (handoff != 0) unix.drop(handoff);
        return -E.NOMEM;
    }
    const block = rt.alloc(@sizeOf(Child)) orelse {
        l.free();
        if (handoff != 0) unix.drop(handoff);
        return -E.NOMEM;
    };
    const c: *Child = @ptrCast(@alignCast(block));
    c.* = .{ .line = l.buf[0..l.cap], .handoff = handoff };
    // Its drawer: posix_spawn's chdir's, or fchdir's; the waiter's own -
    // the program's, as the waiter is started - otherwise.
    if (cwd) |dir| {
        var name_buf: paths.Buffer = undefined;
        const name = paths.toDos(dir, &name_buf) orelse return fail(c, -E.NAMETOOLONG);
        c.cwd = rt.dos.Lock(name, dos.SHARED_LOCK) orelse return fail(c, -errno.fromDos(rt.dos.IoErr()));
    } else if (cwd_fd >= 0) {
        switch (files.dirLock(cwd_fd)) {
            .lock => |lock| c.cwd = rt.dos.DupLock(lock) orelse return fail(c, -errno.fromDos(rt.dos.IoErr())),
            .cwd => {},
            .err => |e| return fail(c, e),
        }
    }
    // Its streams, held until it ends.
    const modes = [3]i32{ dos.MODE_OLDFILE, dos.MODE_NEWFILE, dos.MODE_NEWFILE };
    const streams = [3]*?*dos.FileHandle{ &c.input, &c.output, &c.errors };
    for (0..3) |i| {
        const fh = if (held[i]) |o| o.fh else null;
        if (fh) |f| {
            files.retain(held[i].?);
            c.held[i] = held[i];
            streams[i].* = f;
        } else {
            const nil = rt.dos.Open("NIL:", modes[i]) orelse return fail(c, -errno.fromDos(rt.dos.IoErr()));
            c.nil[i] = nil;
            streams[i].* = nil;
        }
    }
    if (relay_name) |name| {
        c.relay = startRelay(name, held[2].?) orelse return fail(c, -E.AGAIN);
    }
    const n = @atomicRmw(u32, &count, .Add, 1, .monotonic);
    _ = std.fmt.bufPrintZ(&c.name, "C command {d}-{d}", .{ rt.main_task.id, n }) catch {};
    c.end_msg.reply_port = reaper;
    c.end_msg.length = @sizeOf(exec.Message);
    // The waiter does not begin until its pid is written: 2 until then.
    c.done = 2;
    const tags = [_]Tag{
        .{ .tag = dos.NP_Entry, .data = @intFromPtr(&waiter) },
        .{ .tag = dos.NP_Name, .data = @intFromPtr("C command waiter") },
        .{ .tag = dos.NP_StackSize, .data = 16 * 1024 },
        .{ .tag = dos.NP_UserData, .data = @intFromPtr(c) },
        .{ .tag = dos.NP_EndMsg, .data = @intFromPtr(&c.end_msg) },
        .{ .tag = sdk.utility.TAG_DONE, .data = 0 },
    };
    rt.sys.AcquireLock(&children_lock);
    waiters += 1;
    rt.sys.ReleaseLock(&children_lock);
    const process = rt.dos.CreateNewProc(&tags) orelse {
        rt.sys.AcquireLock(&children_lock);
        waiters -= 1;
        rt.sys.ReleaseLock(&children_lock);
        return fail(c, -E.AGAIN);
    };
    const task: *exec.Task = @ptrCast(process);
    c.pid = task.id;
    rt.sys.AcquireLock(&children_lock);
    c.next = children;
    children = c;
    rt.sys.ReleaseLock(&children_lock);
    @atomicStore(u32, &c.done, 0, .release);
    _ = futex.wake(&c.done, 1);
    return @intCast(c.pid);
}

/// A command that could not start: what it was given back, and `e`.
fn fail(c: *Child, e: isize) isize {
    if (c.relay) |r| @atomicStore(u32, &r.command_done, 1, .release);
    if (c.handoff != 0) unix.drop(c.handoff);
    for (c.held) |h| if (h) |o| files.release(o);
    for (c.nil) |n| if (n) |fh| {
        _ = rt.dos.Close(fh);
    };
    if (c.cwd) |lock| rt.dos.UnLock(lock);
    rt.free(c.line.ptr, c.line.len);
    rt.free(@ptrCast(c), @sizeOf(Child));
    return e;
}

const WNOHANG = 1;

/// The child `pid` names - or, for -1 (or 0, any of the program's group),
/// any not yet waited for - that has ended; null if none has yet.
fn ended(pid: isize, any: *bool) ?*Child {
    rt.sys.AcquireLock(&children_lock);
    defer rt.sys.ReleaseLock(&children_lock);
    var at = children;
    while (at) |c| : (at = c.next) {
        if (c.waited) continue;
        if (pid > 0 and c.pid != pid) continue;
        any.* = true;
        if (@atomicLoad(u32, &c.done, .acquire) == 1) {
            c.waited = true;
            return c;
        }
    }
    return null;
}

/// wait4: a command's end, its status as Linux's (its return code in the
/// second byte), or 0 with WNOHANG while none has ended.
pub fn wait4(pid: isize, status: ?*c_int, options: usize) isize {
    while (true) {
        const seen = @atomicLoad(u32, &ended_count, .acquire);
        var any = false;
        if (ended(pid, &any)) |c| {
            const code: i32 = if (c.started) c.rc & 0xff else 127;
            if (status) |s| s.* = code << 8;
            return @intCast(c.pid);
        }
        if (!any) return -E.CHILD;
        if (options & WNOHANG != 0) return 0;
        _ = futex.wait(&ended_count, seen, null);
    }
}

/// kill of a command: a break signal to the shell that runs it, as `Break`
/// sends one - Ctrl-C for SIGINT, Ctrl-F for SIGKILL, and Ctrl-D for
/// SIGTERM and every other, which a C program takes as those signals
/// (signals.zig) and any other command where it looks for them. Signal 0
/// only asks whether it is there. False when `pid` is no command of the
/// program's.
pub fn kill(pid: isize, sig: usize) bool {
    var name: [40]u8 = undefined;
    rt.sys.AcquireLock(&children_lock);
    var found: ?*Child = null;
    var at = children;
    while (at) |c| : (at = c.next) {
        if (c.pid == pid and !c.waited) found = c;
    }
    if (found) |c| name = c.name;
    rt.sys.ReleaseLock(&children_lock);
    const c = found orelse return false;
    if (sig == 0 or @atomicLoad(u32, &c.done, .acquire) == 1) return true;
    // The shell's CLI: its process is called the name given, with the
    // CLI's number after it ("C command 3-0 [4]").
    const wanted = std.mem.sliceTo(&name, 0);
    var num: u32 = 1;
    while (num <= rt.dos.MaxCli()) : (num += 1) {
        const shell = rt.dos.FindCliProc(num) orelse continue;
        const shell_name = std.mem.span(shell.task.node.name orelse continue);
        if (std.mem.startsWith(u8, shell_name, wanted) and std.mem.startsWith(u8, shell_name[wanted.len..], " [")) {
            const signals = @import("signals.zig");
            const which: u32 = switch (sig) {
                2 => signals.BREAK_SIGINT,
                9 => signals.BREAK_SIGKILL,
                else => signals.BREAK_SIGTERM,
            };
            rt.sys.Signal(&shell.task, which);
            break;
        }
    }
    return true;
}

/// execve: the command run in the program's place, as far as PowerOS
/// can - started, waited for, and the program ended with its status.
pub fn execve(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, envp: ?[*:null]const ?[*:0]const u8) isize {
    // Every descriptor it does not close on exec, as Linux's has it.
    const fds = [3]c_int{ 0, 1, 2 };
    var beyond: [files.max_fds - 3]c_int = undefined;
    for (&beyond, 3..) |*b, fd| b.* = if (files.inheritable(@intCast(fd))) @intCast(fd) else -1;
    const pid = spawn(path, argv, envp, &fds, &beyond, null, -1);
    if (pid < 0) return pid;
    var status: c_int = 0;
    _ = wait4(pid, &status, 0);
    const code: i32 = (status >> 8) & 0xff;
    if (rt.me() == rt.main_task) @import("start.zig").__poweros_exit(code);
    @import("thread.zig").exitElsewhere(code);
    return -E.NOSYS;
}

/// The program's end: every command it started has ended, and every
/// waiter has gone.
pub fn endAll() void {
    const port = reaper orelse return;
    var at = children;
    while (at) |c| : (at = c.next) {
        while (@atomicLoad(u32, &c.done, .acquire) != 1) _ = futex.wait(&c.done, @atomicLoad(u32, &c.done, .acquire), null);
    }
    while (true) {
        while (rt.sys.GetMsg(port)) |_| {
            rt.sys.AcquireLock(&children_lock);
            waiters -= 1;
            rt.sys.ReleaseLock(&children_lock);
        }
        rt.sys.AcquireLock(&children_lock);
        const left = waiters;
        rt.sys.ReleaseLock(&children_lock);
        if (left == 0) break;
        _ = rt.sys.WaitPort(port);
    }
    rt.sys.DeleteMsgPort(port);
    reaper = null;
}
