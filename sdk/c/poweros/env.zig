// SPDX-License-Identifier: MIT
//! The environment a C program starts with: dos's variables, as the
//! shell's `$name` has them - the process's local ones (`Set`), then the
//! global ones in ENV: (`Setenv`) whose names no local one has - each as
//! `name=value`. It is a copy, as a POSIX environment is: what the
//! program changes with setenv and putenv is its own, and dos's variables
//! stay as they were.

const std = @import("std");
const sdk = @import("sdk");
const rt = @import("poweros.zig");
const dos = sdk.dos;
const exec = sdk.exec;

/// The longest global value taken; a longer one is left out.
const value_max = 4096;

const List = struct {
    items: [*][*:0]u8 = undefined,
    len: usize = 0,
    cap: usize = 0,

    fn add(l: *List, item: [*:0]u8) bool {
        if (l.len == l.cap) {
            const cap = @max(16, l.cap * 2);
            const block = rt.alloc(cap * @sizeOf([*:0]u8)) orelse return false;
            const items: [*][*:0]u8 = @ptrCast(@alignCast(block));
            if (l.cap > 0) {
                @memcpy(items[0..l.len], l.items[0..l.len]);
                rt.free(@ptrCast(l.items), l.cap * @sizeOf([*:0]u8));
            }
            l.items = items;
            l.cap = cap;
        }
        l.items[l.len] = item;
        l.len += 1;
        return true;
    }

    fn has(l: *const List, name: []const u8) bool {
        for (l.items[0..l.len]) |item| {
            const e = std.mem.span(item);
            const eq = std.mem.indexOfScalar(u8, e, '=') orelse continue;
            if (std.ascii.eqlIgnoreCase(e[0..eq], name)) return true;
        }
        return false;
    }
};

/// `name=value`, in the pool.
fn makeEntry(name: []const u8, value: []const u8) ?[*:0]u8 {
    const len = name.len + 1 + value.len;
    const block = rt.alloc(len + 1) orelse return null;
    @memcpy(block[0..name.len], name);
    block[name.len] = '=';
    @memcpy(block[name.len + 1 ..][0..value.len], value);
    block[len] = 0;
    return @ptrCast(block);
}

/// Every variable the program starts with; an empty list when there is
/// no memory for them.
pub fn collect() []const [*:0]u8 {
    var list: List = .{};
    const me = rt.main_task;
    if (me.node.type == .process) {
        const process: *dos.Process = @ptrCast(me);
        var node = process.local_vars.head;
        while (node) |n| : (node = n.succ) {
            if (n.succ == null) break; // the list's tail
            const v: *dos.LocalVar = @ptrCast(n);
            if (v.var_type != dos.LV_VAR) continue;
            const name = std.mem.span(v.name);
            if (name.len == 0 or std.mem.indexOfScalar(u8, name, '=') != null) continue;
            const e = makeEntry(name, v.value[0..v.len]) orelse break;
            if (!list.add(e)) break;
        }
    }
    globals(&list);
    return list.items[0..list.len];
}

/// The files in ENV:'s top level, each a global variable.
fn globals(list: *List) void {
    const lock = rt.dos.Lock("ENV:", dos.SHARED_LOCK) orelse return;
    defer rt.dos.UnLock(lock);
    const fib_block = rt.alloc(@sizeOf(dos.FileInfoBlock)) orelse return;
    defer rt.free(fib_block, @sizeOf(dos.FileInfoBlock));
    const fib: *dos.FileInfoBlock = @ptrCast(@alignCast(fib_block));
    fib.* = .{};
    if (!rt.dos.Examine(lock, fib)) return;
    const value_block = rt.alloc(value_max + 1) orelse return;
    defer rt.free(value_block, value_max + 1);
    while (rt.dos.ExNext(lock, fib)) {
        if (dos.isDirectory(fib.dir_entry_type)) continue;
        const name = std.mem.sliceTo(&fib.file_name, 0);
        if (name.len == 0 or std.mem.indexOfScalar(u8, name, '=') != null or list.has(name)) continue;
        const got = rt.dos.GetVar(@ptrCast(&fib.file_name), value_block, value_max + 1, dos.GVF_GLOBAL_ONLY | dos.GVF_BINARY_VAR | dos.GVF_DONT_NULL_TERM);
        if (got < 0 or got > value_max) continue;
        var value = value_block[0..@intCast(got)];
        // A file written by an editor ends in a line end, which is no
        // part of the value.
        if (value.len > 0 and value[value.len - 1] == '\n') value = value[0 .. value.len - 1];
        const e = makeEntry(name, value) orelse return;
        if (!list.add(e)) return;
    }
}
