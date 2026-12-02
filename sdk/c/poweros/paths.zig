// SPDX-License-Identifier: MIT
//! A POSIX path as dos names it, and the current directory.
//!
//! A path with a colon is dos's own (`Work:src/main.c`, `T:x`) and is
//! taken as it is, from the part the colon is in: `/System/T:x` - a
//! program's getcwd with a dos name put after it - is `T:x`. Otherwise its parts are dos's, with what POSIX writes
//! differently made dos's way:
//!
//! - `.` is the directory it is in, and goes; `..` is its parent, which
//!   takes the part before it away, or is dos's `/` at the start
//!   (`../x` is `/x`); `a//b` is `a/b`, and a slash at the end goes;
//! - `/Volume/rest` is `Volume:rest`, and `/Volume` is `Volume:` - the
//!   volumes, assigns and devices are the root's directories, as on
//!   ixemul's Amiga; `/` alone is the current volume's root, `:`;
//! - `/dev/null` is `NIL:`, `/dev/tty` the process's console, `CONSOLE:`,
//!   and `/tmp` is `T:` (/dev/urandom, /dev/zero and /dev/stdin and the
//!   others are the layer's own: syscall.zig's openat).
//!
//! getcwd answers the other way round: `Work:src` is `/Work/src`.

const std = @import("std");
const sdk = @import("sdk");
const rt = @import("poweros.zig");
const dos = sdk.dos;

/// The longest dos name made, without its NUL.
pub const max = 1023;
pub const Buffer = [max + 1]u8;

/// `path` as dos names it, in `out`; null when it does not fit.
pub fn toDos(path: [*:0]const u8, out: *Buffer) ?[*:0]const u8 {
    const p = std.mem.span(path);
    var w = Writer{ .out = out };
    if (std.mem.indexOfScalar(u8, p, ':')) |colon| {
        // dos's own name, from the part the colon is in: what came before
        // it is a POSIX directory the name was put after (getcwd's, say),
        // and a dos name starts afresh.
        const from = if (std.mem.lastIndexOfScalar(u8, p[0..colon], '/')) |slash| slash + 1 else 0;
        w.put(p[from..]);
    } else if (p.len > 0 and p[0] == '/') {
        var rest = std.mem.trimStart(u8, p, "/");
        const end = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
        const volume = rest[0..end];
        rest = rest[end..];
        if (volume.len == 0) {
            w.put(":");
        } else if (std.mem.eql(u8, volume, "dev") and std.mem.eql(u8, std.mem.trim(u8, rest, "/"), "null")) {
            w.put("NIL:");
            rest = "";
        } else if (std.mem.eql(u8, volume, "dev") and std.mem.eql(u8, std.mem.trim(u8, rest, "/"), "tty")) {
            w.put("CONSOLE:");
            rest = "";
        } else if (std.mem.eql(u8, volume, "tmp")) {
            w.put("T:");
        } else {
            w.put(volume);
            w.put(":");
        }
        w.mark = w.len;
        parts(&w, rest);
    } else {
        parts(&w, p);
    }
    if (w.over) return null;
    out[w.len] = 0;
    return @ptrCast(out);
}

/// POSIX's parts of a relative path, after whatever `w` has.
fn parts(w: *Writer, path: []const u8) void {
    var it = std.mem.tokenizeScalar(u8, path, '/');
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (!w.pop()) w.put("/");
            continue;
        }
        if (w.names == w.starts.len) {
            w.over = true;
            return;
        }
        w.starts[w.names] = w.len;
        if (w.len > w.mark and w.out[w.len - 1] != '/') w.put("/");
        w.put(part);
        w.names += 1;
    }
}

const Writer = struct {
    out: *Buffer,
    len: usize = 0,
    /// Where the parts start: after the volume.
    mark: usize = 0,
    /// How many names `pop` may take away, and where each started.
    names: usize = 0,
    starts: [64]usize = undefined,
    over: bool = false,

    fn put(w: *Writer, bytes: []const u8) void {
        if (w.len + bytes.len > max) {
            w.over = true;
            return;
        }
        @memcpy(w.out[w.len..][0..bytes.len], bytes);
        w.len += bytes.len;
    }

    /// The last name taken away, for a `..` after it.
    fn pop(w: *Writer) bool {
        if (w.names == 0) return false;
        w.names -= 1;
        w.len = w.starts[w.names];
        return true;
    }
};

/// A dos name as POSIX writes it: `Work:src` as `/Work/src`, into `out`.
/// How long, or null when it does not fit.
pub fn toPosix(name: []const u8, out: []u8) ?usize {
    const colon = std.mem.indexOfScalar(u8, name, ':') orelse {
        if (name.len > out.len) return null;
        @memcpy(out[0..name.len], name);
        return name.len;
    };
    const volume = name[0..colon];
    const rest = name[colon + 1 ..];
    const len = 1 + volume.len + @as(usize, if (rest.len > 0) 1 + rest.len else 0);
    if (len > out.len) return null;
    out[0] = '/';
    @memcpy(out[1..][0..volume.len], volume);
    if (rest.len > 0) {
        out[1 + volume.len] = '/';
        @memcpy(out[2 + volume.len ..][0..rest.len], rest);
    }
    return len;
}

/// The current directory the shell gave the program, while chdir has put
/// another in its place: put back as the program ends.
var shells_dir: ?*dos.FileLock = null;
var changed = false;

/// The current directory made `lock`'s, which is the program's to keep
/// until another one replaces it.
pub fn setCurrentDir(lock: *dos.FileLock) void {
    const old = rt.dos.CurrentDir(lock);
    if (!changed) {
        shells_dir = old;
        changed = true;
    } else {
        rt.dos.UnLock(old);
    }
}

pub fn restoreCurrentDir() void {
    if (!changed) return;
    rt.dos.UnLock(rt.dos.CurrentDir(shells_dir));
    changed = false;
}
