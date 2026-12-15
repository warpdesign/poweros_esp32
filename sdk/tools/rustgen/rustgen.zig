// SPDX-License-Identifier: MIT
//! rustgen [--check] <sdk dir> <out dir>: the Rust crate's bindings
//! (rust/poweros/src/sys.rs and sys/) from the SDK itself - its types, its
//! constants and its libraries' interfaces - as the AArch64 boards see
//! them.
//!
//! **Why from the SDK.** There are no C headers to read: the SDK is Zig,
//! and every type a library takes is an `extern struct` (C's layout) in
//! it. Zig sees those types exactly, at compile time, so this tool does
//! not parse them: it walks them (`@typeInfo`) and writes each as Rust
//! sees the same layout - `#[repr(C)]`, the same fields of the same
//! types - with every size, alignment and field offset written beside it
//! as an assertion, which rustc checks when it builds the crate for the
//! board. A layout that came out differently would not build.
//!
//! **The chip.** It is a host program that describes the board's types:
//! its root names the chip (`poweros_chip`, sdk/hardware/hardware.zig),
//! the Raspberry Pi 4's `a64v80`, whose types are `a64psci`'s too. The
//! host is a 64-bit one, so `usize` and pointers are the board's 8 bytes.
//!
//! **What comes out.** A Rust module for every Zig file and namespace that
//! has something to say, by the same path: `libs/dos/dos.zig` is
//! `sys::libs::dos::dos`, and what the SDK's root re-exports is re-exported
//! from `sys` under the same names, so `sys::dos::FileHandle` is
//! `sdk.dos.FileHandle`.
//!
//! - An extern struct is a `#[repr(C)]` struct, `Clone` and `Copy`, with
//!   `Default` where Zig gives every field a default - the same values. A
//!   field Zig aligns less than its type (`u64 align(4)`) is an
//!   `Align4<u64>`, a packed wrapper, so the offsets stay Zig's.
//! - An extern union is a `#[repr(C)]` union.
//! - A packed struct is its backing integer, a `#[repr(transparent)]`
//!   newtype, with each field's mask (and a wider field's shift) as a
//!   constant of it.
//! - An enum is its tag in a `#[repr(transparent)]` newtype with each
//!   value as a constant - not a Rust enum: a value the program does not
//!   know would be undefined behaviour in one.
//! - An opaque type, and a Zig struct reached only through a pointer, is
//!   an opaque Rust struct.
//! - A constant (an integer, a bool, a float, a string, an enum's value, a
//!   struct's value) is a `pub const`; a type alias a `pub type`.
//! - A library's interface (`interface/<lib>.zig`: its `LVO`s, its `Fn`
//!   types and its base) gives the base type a method per function, which
//!   calls through the library's jump table, with the function's
//!   documentation and its arguments' names from the library's .fd file.
//!
//! Zig's functions - the SDK's helpers, `Printf` and the rest - are not
//! here: they are Zig code, not the system's calls.
//!
//! With --check it writes nothing and fails if <out dir> is not what it
//! would write: the SDK's test that the bindings are up to date.

const std = @import("std");
const mem = std.mem;
const Type = std.builtin.Type;
const sdk = @import("sdk");

/// The chip whose types these are: the Raspberry Pi 4's, the same as
/// the A76 boards' (sdk/hardware/hardware.zig).
pub const poweros_chip: sdk.hardware.Chip = .a64v80;

// --- What there is: the namespaces and the types, found at compile time.

fn declsOf(comptime T: type) []const Type.Declaration {
    return switch (@typeInfo(T)) {
        .@"struct" => |s| s.decls,
        .@"union" => |u| u.decls,
        .@"enum" => |e| e.decls,
        .@"opaque" => |o| o.decls,
        else => &.{},
    };
}

/// A namespace: a struct of declarations and no fields - a file, or a
/// `struct { ... }` of constants.
fn isNamespace(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct" => |s| s.layout == .auto and s.fields.len == 0 and !s.is_tuple,
        else => false,
    };
}

/// Namespaces that are not the SDK's: Zig's own, and the chips' registers.
fn outsideTree(comptime T: type) bool {
    const name = @typeName(T);
    for ([_][]const u8{ "std.", "builtin.", "hardware.", "debug.", "fmt.", "mem.", "math." }) |prefix| {
        if (mem.startsWith(u8, name, prefix)) return true;
    }
    return false;
}

/// What a Rust module may say of a type: whether it is one of the kinds
/// that has a definition here.
fn isDefined(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct" => |s| !s.is_tuple and !(s.layout == .auto and s.fields.len == 0),
        .@"union", .@"enum" => true,
        .@"opaque" => T != anyopaque,
        else => false,
    };
}

const Found = struct {
    namespaces: []const type,
    types: []const type,
};

/// Every namespace reachable from the SDK's root, and every type any of
/// them - or any of those types - names.
fn find() Found {
    @setEvalBranchQuota(2_000_000_000);
    var namespaces: [4096]type = undefined;
    var n_namespaces: usize = 1;
    namespaces[0] = sdk;
    var types: [8192]type = undefined;
    var n_types: usize = 0;

    var i: usize = 0;
    while (i < n_namespaces) : (i += 1) {
        const N = namespaces[i];
        for (declsOf(N)) |d| {
            const value = @field(N, d.name);
            const V = @TypeOf(value);
            if (V == type) {
                if (isNamespace(value)) {
                    if (outsideTree(value)) continue;
                    if (!contains(namespaces[0..n_namespaces], value)) {
                        namespaces[n_namespaces] = value;
                        n_namespaces += 1;
                    }
                } else if (isAbi(value)) {
                    addReached(&types, &n_types, value);
                } else switch (@typeInfo(value)) {
                    // A type alias of a pointer, an array, a function: what
                    // it names. A Zig struct of the SDK's own is not.
                    .pointer, .optional, .array, .vector, .@"fn" => addInside(&types, &n_types, value),
                    else => {},
                }
            } else if (isDefined(V) and isAbi(V)) {
                addReached(&types, &n_types, V);
            }
        }
    }
    // The types the types name.
    var j: usize = 0;
    while (j < n_types) : (j += 1) {
        const T = types[j];
        switch (@typeInfo(T)) {
            .@"struct" => |s| if (s.layout != .auto) {
                for (s.fields) |f| {
                    if (!f.is_comptime) addInside(&types, &n_types, f.type);
                }
            },
            .@"union" => |u| if (u.layout != .auto) {
                for (u.fields) |f| addInside(&types, &n_types, f.type);
            },
            else => {},
        }
    }
    const ns = namespaces[0..n_namespaces].*;
    const ts = types[0..n_types].*;
    return .{ .namespaces = &ns, .types = &ts };
}

fn contains(comptime list: []const type, comptime T: type) bool {
    return comptime blk: {
        for (list) |o| {
            if (o == T) break :blk true;
        }
        break :blk false;
    };
}

/// A type that is part of the system's interface: C's layout, an enum,
/// an opaque type.
fn isAbi(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct" => |s| s.layout != .auto and !s.is_tuple,
        .@"union" => |u| u.layout != .auto,
        .@"enum" => true,
        .@"opaque" => T != anyopaque,
        else => false,
    };
}

fn addReached(comptime types: *[8192]type, comptime n: *usize, comptime T: type) void {
    if (!isDefined(T)) return;
    if (contains(types[0..n.*], T)) return;
    types[n.*] = T;
    n.* += 1;
}

/// What a field's or an alias's type names: the defined type under its
/// pointers, optionals and arrays, and a function's arguments and result.
fn addInside(comptime types: *[8192]type, comptime n: *usize, comptime T: type) void {
    switch (@typeInfo(T)) {
        .pointer => |p| addInside(types, n, p.child),
        .optional => |o| addInside(types, n, o.child),
        .array => |a| addInside(types, n, a.child),
        .vector => |v| addInside(types, n, v.child),
        .@"fn" => |f| {
            for (f.params) |p| {
                if (p.type) |P| addInside(types, n, P);
            }
            if (f.return_type) |R| addInside(types, n, R);
        },
        .@"struct" => |s| if (!s.is_tuple) addReached(types, n, T),
        .@"union", .@"enum", .@"opaque" => addReached(types, n, T),
        else => {},
    }
}

const found = find();

// --- Writing it out.

const Gen = struct {
    gpa: mem.Allocator,
    /// Each module's text, by its Rust path ("libs::dos::dos"; "" is sys).
    /// Each its own allocation, so that a pointer to one outlives the
    /// map's growing.
    modules: std.StringArrayHashMapUnmanaged(*std.ArrayList(u8)) = .empty,
    /// Every defined type's Zig name, for the paths of the types inside
    /// another (`Foo.Kind` is `Foo_Kind`).
    type_names: std.StringHashMapUnmanaged(void) = .empty,
    /// Each interface's function documentation and argument names, by the
    /// function's name.
    fd: std.StringHashMapUnmanaged(FdFunction) = .empty,
    sdk_dir: []const u8,
    io: std.Io,

    fn module(g: *Gen, path: []const u8) !*std.ArrayList(u8) {
        const got = try g.modules.getOrPut(g.gpa, path);
        if (!got.found_existing) {
            got.key_ptr.* = try g.gpa.dupe(u8, path);
            got.value_ptr.* = try g.gpa.create(std.ArrayList(u8));
            got.value_ptr.*.* = .empty;
        }
        return got.value_ptr.*;
    }

    fn print(g: *Gen, path: []const u8, comptime format: []const u8, args: anytype) !void {
        const text = try g.module(path);
        try text.print(g.gpa, format, args);
    }
};

/// A Zig name's parts at the top level: "a.b.C(x.y)" is "a", "b", "C(x.y)".
fn splitName(gpa: mem.Allocator, name: []const u8) ![]const []const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    var depth: usize = 0;
    var start: usize = 0;
    for (name, 0..) |c, i| {
        switch (c) {
            '(', '[', '{' => depth += 1,
            ')', ']', '}' => depth -|= 1,
            '.' => if (depth == 0) {
                try parts.append(gpa, name[start..i]);
                start = i + 1;
            },
            else => {},
        }
    }
    try parts.append(gpa, name[start..]);
    return parts.items;
}

const keywords = [_][]const u8{
    "as",   "break",  "const",  "continue", "crate",    "else",   "enum",   "extern",  "false",    "fn",
    "for",  "if",     "impl",   "in",       "let",      "loop",   "match",  "mod",     "move",     "mut",
    "pub",  "ref",    "return", "self",     "Self",     "static", "struct", "super",   "trait",    "true",
    "type", "unsafe", "use",    "where",    "while",    "async",  "await",  "dyn",     "abstract", "become",
    "box",  "do",     "final",  "macro",    "override", "priv",   "typeof", "unsized", "virtual",  "yield",
    "try",  "gen",
};

/// A Zig name as a Rust identifier: anything but a letter, a digit or `_`
/// becomes `_`, a keyword is raw (`r#type`), and the four a raw
/// identifier cannot be get a `_` after them.
fn ident(gpa: mem.Allocator, name: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (name.len == 0 or std.ascii.isDigit(name[0])) try out.append(gpa, '_');
    var last_underscore = false;
    for (name) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '_') {
            try out.append(gpa, c);
            last_underscore = c == '_';
        } else if (!last_underscore) {
            try out.append(gpa, '_');
            last_underscore = true;
        }
    }
    while (out.items.len > 1 and out.items[out.items.len - 1] == '_' and !mem.endsWith(u8, name, "_")) _ = out.pop();
    const text = out.items;
    for ([_][]const u8{ "self", "Self", "crate", "super" }) |word| {
        if (mem.eql(u8, text, word)) return std.fmt.allocPrint(gpa, "{s}_", .{text});
    }
    for (keywords) |word| {
        if (mem.eql(u8, text, word)) return std.fmt.allocPrint(gpa, "r#{s}", .{text});
    }
    return text;
}

/// A folder's own file - `libs/dos/dos.zig`, `interface/interface.zig` -
/// is the folder's module: "libs.dos.dos.FileHandle" is in `libs::dos`,
/// beside the folder's other files (`libs::dos::stdio`), as dos.zig
/// itself re-exports them. The type names keep their parts, for
/// `type_names`.
fn folded(g: *Gen, parts: []const []const u8) ![]const []const u8 {
    return foldedAll(g, parts, false);
}

/// `folded`, the last part too when it names a module, not a type.
fn foldedAll(g: *Gen, parts: []const []const u8, last_too: bool) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (parts, 0..) |part, i| {
        if (i > 0 and (last_too or i < parts.len - 1) and mem.eql(u8, part, parts[i - 1])) continue;
        try out.append(g.gpa, part);
    }
    return out.items;
}

/// Where a Zig name lives in Rust: its module and its own name there. A
/// type inside a defined type - which in Rust holds no items - is put
/// beside it, its name joined to the outer one: `Foo.Kind` is `Foo_Kind`.
const Place = struct { module: []const u8, name: []const u8 };

fn placeOf(g: *Gen, zig_name: []const u8) !Place {
    const parts = try folded(g, try splitName(g.gpa, zig_name));
    // The first part that is a defined type ends the module.
    var end: usize = parts.len - 1;
    var prefix: std.ArrayList(u8) = .empty;
    for (parts[0 .. parts.len - 1], 0..) |part, i| {
        if (i > 0) try prefix.append(g.gpa, '.');
        try prefix.appendSlice(g.gpa, part);
        if (g.type_names.contains(prefix.items)) {
            end = i;
            break;
        }
    }
    var module_path: std.ArrayList(u8) = .empty;
    const first: usize = if (mem.eql(u8, parts[0], "sdk")) 1 else 0;
    for (parts[first..end], 0..) |part, i| {
        if (i > 0) try module_path.appendSlice(g.gpa, "::");
        try module_path.appendSlice(g.gpa, try ident(g.gpa, part));
    }
    var name: std.ArrayList(u8) = .empty;
    for (parts[end..], 0..) |part, i| {
        if (i > 0) try name.append(g.gpa, '_');
        try name.appendSlice(g.gpa, part);
    }
    return .{ .module = module_path.items, .name = try ident(g.gpa, name.items) };
}

/// A namespace's own module path.
fn modulePathOf(g: *Gen, comptime N: type) ![]const u8 {
    if (N == sdk) return "";
    const place = try placeOf(g, try mem.join(g.gpa, ".", try foldedAll(g, try splitName(g.gpa, @typeName(N)), true)));
    if (place.module.len == 0) return place.name;
    return std.fmt.allocPrint(g.gpa, "{s}::{s}", .{ place.module, place.name });
}

/// The full Rust path of a defined type.
fn typePath(g: *Gen, comptime T: type) ![]const u8 {
    const place = try placeOf(g, @typeName(T));
    if (place.module.len == 0) return std.fmt.allocPrint(g.gpa, "crate::sys::{s}", .{place.name});
    return std.fmt.allocPrint(g.gpa, "crate::sys::{s}::{s}", .{ place.module, place.name });
}

const Unsupported = error{Unsupported};

/// The Rust integer of `bits` bits, signed or not, rounded up to one Rust
/// has.
fn intName(signedness: std.builtin.Signedness, bits: u16) Unsupported![]const u8 {
    const rounded: u16 = if (bits <= 8) 8 else if (bits <= 16) 16 else if (bits <= 32) 32 else if (bits <= 64) 64 else if (bits <= 128) 128 else return error.Unsupported;
    return switch (signedness) {
        .unsigned => switch (rounded) {
            8 => "u8",
            16 => "u16",
            32 => "u32",
            64 => "u64",
            else => "u128",
        },
        .signed => switch (rounded) {
            8 => "i8",
            16 => "i16",
            32 => "i32",
            64 => "i64",
            else => "i128",
        },
    };
}

/// A Zig type as Rust names it, or Unsupported where Rust has nothing of
/// the same layout: a slice, an optional that is not a pointer, a type
/// the bindings do not define. An integer of an odd width is the Rust
/// integer it fits in, which the layout assertions check wherever that
/// matters.
fn rustType(g: *Gen, comptime T: type) (Unsupported || mem.Allocator.Error)![]const u8 {
    if (T == usize) return "usize";
    if (T == isize) return "isize";
    if (T == c_int) return "i32";
    if (T == c_uint) return "u32";
    if (T == c_long) return "i64";
    if (T == c_ulong) return "u64";
    if (T == c_char) return "u8";
    if (T == anyopaque) return "::core::ffi::c_void";
    return switch (@typeInfo(T)) {
        .void => "()",
        .noreturn => "!",
        .bool => "bool",
        .int => |int| intName(int.signedness, int.bits),
        .float => |f| switch (f.bits) {
            32 => "f32",
            64 => "f64",
            else => error.Unsupported,
        },
        .pointer => |p| switch (p.size) {
            .slice => error.Unsupported,
            else => switch (@typeInfo(p.child)) {
                .@"fn" => fnType(g, p.child),
                else => std.fmt.allocPrint(g.gpa, "*{s} {s}", .{ if (p.is_const) "const" else "mut", try rustType(g, p.child) }),
            },
        },
        .optional => |o| switch (@typeInfo(o.child)) {
            .pointer => |p| switch (@typeInfo(p.child)) {
                .@"fn" => std.fmt.allocPrint(g.gpa, "::core::option::Option<{s}>", .{try fnType(g, p.child)}),
                else => if (p.size == .slice) error.Unsupported else rustType(g, o.child),
            },
            else => error.Unsupported,
        },
        .array => |a| std.fmt.allocPrint(g.gpa, "[{s}; {d}]", .{ try rustType(g, a.child), a.len + (if (a.sentinel_ptr != null) 1 else 0) }),
        .vector => |v| std.fmt.allocPrint(g.gpa, "[{s}; {d}]", .{ try rustType(g, v.child), v.len }),
        .@"struct", .@"union", .@"enum", .@"opaque" => if (isDefined(T) and contains(found.types, T)) typePath(g, T) else error.Unsupported,
        else => error.Unsupported,
    };
}

/// A function's type as a Rust function pointer: C's calling convention,
/// unsafe to call.
fn fnType(g: *Gen, comptime F: type) (Unsupported || mem.Allocator.Error)![]const u8 {
    @setEvalBranchQuota(100_000_000);
    const f = @typeInfo(F).@"fn";
    if (!f.calling_convention.eql(std.builtin.CallingConvention.c)) return error.Unsupported;
    if (f.is_generic) return error.Unsupported;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(g.gpa, "unsafe extern \"C\" fn(");
    inline for (f.params, 0..) |p, i| {
        if (i > 0) try out.appendSlice(g.gpa, ", ");
        const P = p.type orelse return error.Unsupported;
        try out.appendSlice(g.gpa, try rustType(g, P));
    }
    if (f.is_var_args) try out.appendSlice(g.gpa, if (f.params.len > 0) ", ..." else "...");
    try out.append(g.gpa, ')');
    const R = f.return_type orelse return error.Unsupported;
    if (R != void) try out.print(g.gpa, " -> {s}", .{try rustType(g, R)});
    return out.items;
}

/// A comptime value of type `T` as a Rust constant expression, or
/// Unsupported where Rust's constants cannot say it (a pointer that is
/// not null, a function).
fn valueExpr(g: *Gen, comptime T: type, comptime value: T) (Unsupported || mem.Allocator.Error)![]const u8 {
    @setEvalBranchQuota(100_000_000);
    return switch (@typeInfo(T)) {
        .bool => if (value) "true" else "false",
        .int => std.fmt.allocPrint(g.gpa, "{d}", .{value}),
        .float => blk: {
            const text = try std.fmt.allocPrint(g.gpa, "{e}", .{value});
            break :blk std.fmt.allocPrint(g.gpa, "{s}_{s}", .{ text, try rustType(g, T) });
        },
        .optional => |o| if (value == null) switch (@typeInfo(o.child)) {
            .pointer => |p| switch (@typeInfo(p.child)) {
                .@"fn" => "::core::option::Option::None",
                else => if (p.is_const) "::core::ptr::null()" else "::core::ptr::null_mut()",
            },
            else => error.Unsupported,
        } else error.Unsupported,
        .array => |a| blk: {
            const len = a.len + (if (a.sentinel_ptr != null) 1 else 0);
            if (len == 0) break :blk "[]";
            const all: [len]a.child = if (a.sentinel_ptr != null) value ++ [_]a.child{a.sentinel().?} else value;
            var same = true;
            inline for (all) |item| {
                if (!std.meta.eql(item, all[0])) same = false;
            }
            if (same) break :blk std.fmt.allocPrint(g.gpa, "[{s}; {d}]", .{ try valueExpr(g, a.child, all[0]), len });
            var out: std.ArrayList(u8) = .empty;
            try out.append(g.gpa, '[');
            inline for (all, 0..) |item, i| {
                if (i > 0) try out.appendSlice(g.gpa, ", ");
                try out.appendSlice(g.gpa, try valueExpr(g, a.child, item));
            }
            try out.append(g.gpa, ']');
            break :blk out.items;
        },
        .@"enum" => |e| std.fmt.allocPrint(g.gpa, "{s}({d})", .{ try typePath(g, T), @as(e.tag_type, @intFromEnum(value)) }),
        .@"struct" => |s| switch (s.layout) {
            .@"packed" => std.fmt.allocPrint(g.gpa, "{s}({d})", .{ try typePath(g, T), @as(s.backing_integer.?, @bitCast(value)) }),
            .@"extern" => blk: {
                var out: std.ArrayList(u8) = .empty;
                try out.print(g.gpa, "{s} {{ ", .{try typePath(g, T)});
                inline for (s.fields) |f| {
                    if (f.is_comptime) continue;
                    const inner = try valueExpr(g, f.type, @field(value, f.name));
                    if (lessAligned(f)) {
                        try out.print(g.gpa, "{s}: crate::sys::Align{d}({s}), ", .{ try ident(g.gpa, f.name), fieldAlign(f), inner });
                    } else {
                        try out.print(g.gpa, "{s}: {s}, ", .{ try ident(g.gpa, f.name), inner });
                    }
                }
                try out.append(g.gpa, '}');
                break :blk out.items;
            },
            .auto => error.Unsupported,
        },
        .@"union" => |u| switch (u.layout) {
            .@"extern" => blk: {
                const bytes: [@sizeOf(T)]u8 = @bitCast(value);
                for (bytes) |b| {
                    if (b != 0) break :blk error.Unsupported;
                }
                break :blk "unsafe { ::core::mem::zeroed() }";
            },
            else => error.Unsupported,
        },
        else => error.Unsupported,
    };
}

/// A field Zig places less aligned than its type would be (`u64
/// align(4)`).
fn lessAligned(comptime f: Type.StructField) bool {
    return fieldAlign(f) < @alignOf(f.type);
}

/// A field's alignment: what Zig was told (`align(n)`), or its type's.
fn fieldAlign(comptime f: anytype) comptime_int {
    return f.alignment orelse @alignOf(f.type);
}

/// The field's type as it is written in the struct: wrapped when it is
/// aligned less than its type.
fn fieldType(g: *Gen, comptime f: Type.StructField) ![]const u8 {
    const inner = try rustType(g, f.type);
    if (!lessAligned(f)) return inner;
    const a = fieldAlign(f);
    if (a != 1 and a != 2 and a != 4) return error.Unsupported;
    return std.fmt.allocPrint(g.gpa, "crate::sys::Align{d}<{s}>", .{ a, inner });
}

const opaque_body = "{\n    _opaque: [u8; 0],\n    _pinned: ::core::marker::PhantomData<(*mut u8, ::core::marker::PhantomPinned)>,\n}\n";

/// One defined type, in its module.
fn emitType(g: *Gen, comptime T: type) !void {
    const place = try placeOf(g, @typeName(T));
    const name = place.name;
    const m = place.module;
    switch (@typeInfo(T)) {
        .@"opaque" => try g.print(m, "\n/// `{s}`, only ever behind a pointer.\n#[repr(C)]\npub struct {s} {s}", .{ @typeName(T), name, opaque_body }),
        .@"struct" => |s| switch (s.layout) {
            .auto => try g.print(m, "\n/// `{s}`: a Zig struct, only ever behind a pointer.\n#[repr(C)]\npub struct {s} {s}", .{ @typeName(T), name, opaque_body }),
            .@"packed" => try emitPacked(g, T, m, name),
            .@"extern" => emitExtern(g, T, m, name) catch |err| switch (err) {
                error.Unsupported => try g.print(m, "\n/// `{s}`: a type Rust cannot say field by field, only ever behind a pointer.\n#[repr(C, align({d}))]\npub struct {s} {{\n    _bytes: [u8; {d}],\n}}\n", .{ @typeName(T), @alignOf(T), name, @sizeOf(T) }),
                else => |e| return e,
            },
        },
        .@"union" => |u| switch (u.layout) {
            .auto => try g.print(m, "\n/// `{s}`: a Zig union, only ever behind a pointer.\n#[repr(C)]\npub struct {s} {s}", .{ @typeName(T), name, opaque_body }),
            .@"packed" => try g.print(m, "\n/// `{s}`: a packed union, its bits.\n#[repr(transparent)]\n#[derive(Clone, Copy, Default, PartialEq, Eq)]\npub struct {s}(pub {s});\n", .{ @typeName(T), name, try intName(.unsigned, @bitSizeOf(T)) }),
            .@"extern" => emitUnion(g, T, m, name) catch |err| switch (err) {
                error.Unsupported => try g.print(m, "\n/// `{s}`: a union Rust cannot say field by field.\n#[repr(C, align({d}))]\n#[derive(Clone, Copy)]\npub struct {s} {{\n    _bytes: [u8; {d}],\n}}\n", .{ @typeName(T), @alignOf(T), name, @sizeOf(T) }),
                else => |e| return e,
            },
        },
        .@"enum" => |e| try emitEnum(g, T, e, m, name),
        else => unreachable,
    }
}

fn emitExtern(g: *Gen, comptime T: type, m: []const u8, name: []const u8) !void {
    @setEvalBranchQuota(100_000_000);
    const s = @typeInfo(T).@"struct";
    // Every field's type first, so that one Rust cannot say leaves the
    // struct out whole rather than half written.
    var types: [s.fields.len][]const u8 = undefined;
    inline for (s.fields, 0..) |f, i| {
        types[i] = if (f.is_comptime) "" else try fieldType(g, f);
    }
    const natural = naturalAlign(T);
    const text = try g.module(m);
    try text.print(g.gpa, "\n/// `{s}`.\n", .{@typeName(T)});
    if (@alignOf(T) > natural) {
        try text.print(g.gpa, "#[repr(C, align({d}))]\n", .{@alignOf(T)});
    } else {
        try text.appendSlice(g.gpa, "#[repr(C)]\n");
    }
    try text.print(g.gpa, "#[derive(Clone, Copy)]\npub struct {s} {{\n", .{name});
    inline for (s.fields, 0..) |f, i| {
        if (!f.is_comptime) try text.print(g.gpa, "    pub {s}: {s},\n", .{ try ident(g.gpa, f.name), types[i] });
    }
    try text.appendSlice(g.gpa, "}\n");
    try emitLayout(g, T, m, name);
    inline for (s.fields) |f| {
        if (!f.is_comptime) try text.print(g.gpa, "const _: () = assert!(::core::mem::offset_of!({s}, {s}) == {d});\n", .{ name, try ident(g.gpa, f.name), @offsetOf(T, f.name) });
    }
    // Default, where Zig gives every field one Rust can say.
    const zig_default: ?T = comptime blk: {
        for (s.fields) |f| {
            if (!f.is_comptime and f.default_value_ptr == null) break :blk null;
        }
        break :blk @as(T, .{});
    };
    if (zig_default) |value| {
        if (valueExpr(g, T, value)) |expr| {
            try text.print(g.gpa, "impl ::core::default::Default for {s} {{\n    fn default() -> Self {{\n        {s}\n    }}\n}}\n", .{ name, expr });
        } else |err| switch (err) {
            error.Unsupported => {},
            else => |e| return e,
        }
    }
}

/// The alignment Rust gives a `#[repr(C)]` struct of these fields: the
/// largest of theirs, as Zig puts them.
fn naturalAlign(comptime T: type) comptime_int {
    var largest: comptime_int = 1;
    switch (@typeInfo(T)) {
        inline .@"struct", .@"union" => |s| for (s.fields) |f| {
            const a = if (@hasField(@TypeOf(f), "is_comptime") and f.is_comptime) 1 else fieldAlign(f);
            largest = @max(largest, a);
        },
        else => {},
    }
    return largest;
}

fn emitLayout(g: *Gen, comptime T: type, m: []const u8, name: []const u8) !void {
    try g.print(m, "const _: () = assert!(::core::mem::size_of::<{s}>() == {d});\nconst _: () = assert!(::core::mem::align_of::<{s}>() == {d});\n", .{ name, @sizeOf(T), name, @alignOf(T) });
}

fn emitUnion(g: *Gen, comptime T: type, m: []const u8, name: []const u8) !void {
    @setEvalBranchQuota(100_000_000);
    const u = @typeInfo(T).@"union";
    var types: [u.fields.len][]const u8 = undefined;
    inline for (u.fields, 0..) |f, i| {
        types[i] = try rustType(g, f.type);
        if (fieldAlign(f) < @alignOf(f.type)) return error.Unsupported;
    }
    const text = try g.module(m);
    try text.print(g.gpa, "\n/// `{s}`.\n", .{@typeName(T)});
    if (@alignOf(T) > naturalAlign(T)) {
        try text.print(g.gpa, "#[repr(C, align({d}))]\n", .{@alignOf(T)});
    } else {
        try text.appendSlice(g.gpa, "#[repr(C)]\n");
    }
    try text.print(g.gpa, "#[derive(Clone, Copy)]\npub union {s} {{\n", .{name});
    inline for (u.fields, 0..) |f, i| {
        try text.print(g.gpa, "    pub {s}: {s},\n", .{ try ident(g.gpa, f.name), types[i] });
    }
    try text.appendSlice(g.gpa, "}\n");
    try emitLayout(g, T, m, name);
}

fn emitPacked(g: *Gen, comptime T: type, m: []const u8, name: []const u8) !void {
    @setEvalBranchQuota(100_000_000);
    const s = @typeInfo(T).@"struct";
    const Backing = s.backing_integer.?;
    const backing = try intName(.unsigned, @bitSizeOf(Backing));
    const text = try g.module(m);
    try text.print(g.gpa, "\n/// `{s}`: a packed struct, its {d} bits.\n#[repr(transparent)]\n#[derive(Clone, Copy, PartialEq, Eq)]\npub struct {s}(pub {s});\n", .{ @typeName(T), @bitSizeOf(Backing), name, backing });
    try text.print(g.gpa, "impl {s} {{\n", .{name});
    inline for (s.fields) |f| {
        const offset = @bitOffsetOf(T, f.name);
        const bits = @bitSizeOf(f.type);
        const mask: u128 = ((@as(u128, 1) << bits) - 1) << offset;
        if (bits == 1) {
            try text.print(g.gpa, "    pub const {s}: {s} = {s}(0x{x});\n", .{ try ident(g.gpa, f.name), name, name, mask });
        } else {
            try text.print(g.gpa, "    pub const {s}_shift: u32 = {d};\n    pub const {s}_mask: {s} = 0x{x};\n", .{ f.name, offset, f.name, backing, mask });
        }
    }
    try text.appendSlice(g.gpa, "}\n");
    const all_default = comptime blk: {
        for (s.fields) |f| {
            if (f.default_value_ptr == null) break :blk false;
        }
        break :blk true;
    };
    if (all_default) {
        const value: Backing = @bitCast(@as(T, .{}));
        try text.print(g.gpa, "impl ::core::default::Default for {s} {{\n    fn default() -> Self {{\n        {s}({d})\n    }}\n}}\n", .{ name, name, value });
    }
    try text.print(g.gpa, "const _: () = assert!(::core::mem::size_of::<{s}>() == {d});\n", .{ name, @sizeOf(T) });
}

fn emitEnum(g: *Gen, comptime T: type, comptime e: Type.Enum, m: []const u8, name: []const u8) !void {
    @setEvalBranchQuota(100_000_000);
    const tag = try intName(@typeInfo(e.tag_type).int.signedness, @typeInfo(e.tag_type).int.bits);
    const text = try g.module(m);
    try text.print(g.gpa, "\n/// `{s}`: an enum, its tag; the values Zig names are its constants.\n#[repr(transparent)]\n#[derive(Clone, Copy, PartialEq, Eq, Hash, Default)]\npub struct {s}(pub {s});\n", .{ @typeName(T), name, tag });
    try text.print(g.gpa, "impl {s} {{\n", .{name});
    inline for (e.fields) |f| {
        try text.print(g.gpa, "    pub const {s}: {s} = {s}({d});\n", .{ try ident(g.gpa, f.name), name, name, f.value });
    }
    try text.appendSlice(g.gpa, "}\n");
}

/// One namespace's declarations: its constants, its aliases, the
/// namespaces and types it re-exports, and - an interface's - the
/// library's calls.
fn emitNamespace(g: *Gen, comptime N: type) !void {
    @setEvalBranchQuota(100_000_000);
    const m = try modulePathOf(g, N);
    _ = try g.module(m);
    const ns_name = @typeName(N);
    inline for (comptime declsOf(N)) |d| {
        const value = @field(N, d.name);
        const V = @TypeOf(value);
        const rust_name = try ident(g.gpa, d.name);
        if (V == type) {
            if (isNamespace(value)) {
                if (!outsideTree(value) and !isOwn(ns_name, d.name, @typeName(value))) {
                    const target = try namespacePath(g, value);
                    const own_child = if (m.len == 0) try std.fmt.allocPrint(g.gpa, "crate::sys::{s}", .{rust_name}) else try std.fmt.allocPrint(g.gpa, "crate::sys::{s}::{s}", .{ m, rust_name });
                    // A file of the folder is its child module already.
                    if (!mem.eql(u8, target, own_child)) try g.print(m, "pub use {s} as {s};\n", .{ target, rust_name });
                }
            } else if (isDefined(value) and contains(found.types, value)) {
                if (!isOwn(ns_name, d.name, @typeName(value))) {
                    try g.print(m, "pub use {s} as {s};\n", .{ try typePath(g, value), rust_name });
                }
            } else if (!isDefined(value)) {
                if (rustType(g, value)) |rust| {
                    try g.print(m, "pub type {s} = {s};\n", .{ rust_name, rust });
                } else |err| switch (err) {
                    error.Unsupported => {},
                    else => |e| return e,
                }
            }
        } else {
            try emitConstant(g, m, rust_name, V, value);
        }
    }
    if (comptime isInterface(N)) try emitInterface(g, N, m);
}

/// Whether the declaration `decl` of namespace `ns` is where the type
/// named `type_name` is defined, rather than a name for it.
fn isOwn(ns: []const u8, decl: []const u8, type_name: []const u8) bool {
    return type_name.len == ns.len + 1 + decl.len and mem.startsWith(u8, type_name, ns) and type_name[ns.len] == '.' and mem.eql(u8, type_name[ns.len + 1 ..], decl);
}

fn namespacePath(g: *Gen, comptime N: type) ![]const u8 {
    const path = try modulePathOf(g, N);
    if (path.len == 0) return "crate::sys";
    return std.fmt.allocPrint(g.gpa, "crate::sys::{s}", .{path});
}

fn emitConstant(g: *Gen, m: []const u8, rust_name: []const u8, comptime V: type, comptime value: V) !void {
    switch (@typeInfo(V)) {
        .comptime_int => {
            const ty: []const u8 = if (value >= 0)
                (if (value <= std.math.maxInt(u32)) "u32" else if (value <= std.math.maxInt(u64)) "u64" else return)
            else
                (if (value >= std.math.minInt(i32)) "i32" else if (value >= std.math.minInt(i64)) "i64" else return);
            try g.print(m, "pub const {s}: {s} = {d};\n", .{ rust_name, ty, value });
        },
        .comptime_float => try g.print(m, "pub const {s}: f64 = {e};\n", .{ rust_name, @as(f64, value) }),
        .int, .bool, .float, .@"enum" => {
            if (V == bool or @typeInfo(V) != .@"enum" or (isDefined(V) and contains(found.types, V))) {
                const ty = rustType(g, V) catch return;
                const expr = valueExpr(g, V, value) catch return;
                try g.print(m, "pub const {s}: {s} = {s};\n", .{ rust_name, ty, expr });
            }
        },
        .pointer => |p| {
            // A string: `*const [N:0]u8` (a literal) or `[]const u8`.
            const child = @typeInfo(p.child);
            if (p.size == .one and child == .array and child.array.child == u8) {
                const bytes: []const u8 = value;
                if (child.array.sentinel_ptr != null and mem.indexOfScalar(u8, bytes, 0) == null) {
                    try g.print(m, "pub const {s}: &::core::ffi::CStr = c\"{f}\";\n", .{ rust_name, Escaped{ .bytes = bytes } });
                } else {
                    try g.print(m, "pub const {s}: &[u8] = b\"{f}\";\n", .{ rust_name, Escaped{ .bytes = bytes } });
                }
            } else if (p.size == .slice and p.child == u8 and p.is_const) {
                if (std.unicode.utf8ValidateSlice(value)) {
                    try g.print(m, "pub const {s}: &str = \"{f}\";\n", .{ rust_name, Escaped{ .bytes = value, .text = true } });
                } else {
                    try g.print(m, "pub const {s}: &[u8] = b\"{f}\";\n", .{ rust_name, Escaped{ .bytes = value } });
                }
            }
        },
        .@"struct", .array => {
            if (@typeInfo(V) == .@"struct" and !(isDefined(V) and contains(found.types, V))) return;
            const ty = rustType(g, V) catch return;
            const expr = valueExpr(g, V, value) catch return;
            try g.print(m, "pub const {s}: {s} = {s};\n", .{ rust_name, ty, expr });
        },
        else => {},
    }
}

/// Bytes in a Rust string literal: `"`, `\` and anything not printable
/// escaped; with `text`, UTF-8 left as it is.
const Escaped = struct {
    bytes: []const u8,
    text: bool = false,

    pub fn format(e: Escaped, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (e.bytes) |c| {
            switch (c) {
                '"' => try w.writeAll("\\\""),
                '\\' => try w.writeAll("\\\\"),
                '\n' => try w.writeAll("\\n"),
                '\r' => try w.writeAll("\\r"),
                '\t' => try w.writeAll("\\t"),
                0x20...0x21, 0x23...0x5B, 0x5D...0x7E => try w.writeByte(c),
                else => if (e.text and c >= 0x80) try w.writeByte(c) else try w.print("\\x{x:0>2}", .{c}),
            }
        }
    }
};

// --- The libraries' interfaces.

/// An interface: `LVO`, the vectors, and `Fn`, the functions' types
/// (sdk/interface/<lib>.zig, from fd2zig).
fn isInterface(comptime N: type) bool {
    return @hasDecl(N, "LVO") and @hasDecl(N, "Fn") and @TypeOf(N.LVO) == type and @TypeOf(N.Fn) == type and isNamespace(N.LVO) and isNamespace(N.Fn);
}

/// What a library's .fd file says of one of its functions.
const FdFunction = struct {
    doc: []const []const u8,
    params: []const []const u8,
};

/// The functions of `sdk/fd/<lib>_lib.fd`, by name; empty without the
/// file.
fn readFd(g: *Gen, lib: []const u8) !std.StringHashMapUnmanaged(FdFunction) {
    var out: std.StringHashMapUnmanaged(FdFunction) = .empty;
    const path = try std.fmt.allocPrint(g.gpa, "{s}/fd/{s}_lib.fd", .{ g.sdk_dir, lib });
    const text = std.Io.Dir.cwd().readFileAlloc(g.io, path, g.gpa, .unlimited) catch return out;
    var doc: std.ArrayList([]const u8) = .empty;
    var lines = mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = mem.trim(u8, raw, " \t\r");
        if (mem.startsWith(u8, line, "///")) {
            const rest = line[3..];
            try doc.append(g.gpa, if (rest.len > 0 and rest[0] == ' ') rest[1..] else rest);
            continue;
        }
        if (line.len == 0 or mem.startsWith(u8, line, "//") or mem.startsWith(u8, line, "##")) {
            if (!mem.startsWith(u8, line, "//")) doc.clearRetainingCapacity();
            continue;
        }
        const open = mem.indexOfScalar(u8, line, '(') orelse continue;
        const close = mem.lastIndexOfScalar(u8, line, ')') orelse continue;
        const head = mem.trim(u8, line[0..open], " ");
        const space = mem.lastIndexOfScalar(u8, head, ' ') orelse continue;
        const name = head[space + 1 ..];
        var params: std.ArrayList([]const u8) = .empty;
        // Split at the commas between the arguments, not those inside an
        // argument's type - a function pointer's own parameters.
        const list = line[open + 1 .. close];
        var depth: usize = 0;
        var start: usize = 0;
        for (list, 0..) |c, i| {
            switch (c) {
                '(' => depth += 1,
                ')' => depth -|= 1,
                else => {},
            }
            if ((c == ',' and depth == 0) or i + 1 == list.len) {
                const end = if (c == ',' and depth == 0) i else i + 1;
                const a = mem.trim(u8, list[start..end], " ");
                start = i + 1;
                if (a.len == 0) continue;
                const at = mem.lastIndexOfScalar(u8, a, ' ') orelse continue;
                try params.append(g.gpa, a[at + 1 ..]);
            }
        }
        try out.put(g.gpa, name, .{ .doc = try doc.toOwnedSlice(g.gpa), .params = params.items });
        doc = .empty;
    }
    return out;
}

/// The library's calls, as methods of its base type: each a call through
/// the jump table, the base as the first argument.
fn emitInterface(g: *Gen, comptime N: type, m: []const u8) !void {
    @setEvalBranchQuota(100_000_000);
    const Fns = N.Fn;
    const fn_decls = comptime declsOf(Fns);
    if (fn_decls.len == 0) return;
    const Base = comptime blk: {
        const F = @field(Fns, fn_decls[0].name);
        const first = @typeInfo(@typeInfo(F).pointer.child).@"fn".params[0].type.?;
        break :blk @typeInfo(first).pointer.child;
    };
    if (!contains(found.types, Base)) return;
    const lib = blk: {
        const name = @typeName(N);
        const dot = mem.lastIndexOfScalar(u8, name, '.') orelse break :blk name;
        break :blk name[dot + 1 ..];
    };
    const fd = try readFd(g, lib);
    const text = try g.module(m);
    try text.print(g.gpa, "\nimpl {s} {{\n", .{try typePath(g, Base)});
    inline for (fn_decls) |d| {
        if (@hasDecl(N.LVO, d.name)) {
            emitCall(g, text, N, d.name, fd.get(d.name)) catch |err| switch (err) {
                error.Unsupported => {},
                else => |e| return e,
            };
        }
    }
    try text.appendSlice(g.gpa, "}\n");
}

fn emitCall(g: *Gen, text: *std.ArrayList(u8), comptime N: type, comptime name: []const u8, fd: ?FdFunction) !void {
    @setEvalBranchQuota(100_000_000);
    const F = @field(N.Fn, name);
    const info = @typeInfo(@typeInfo(F).pointer.child).@"fn";
    const offset: isize = @field(N.LVO, name);
    // The arguments' types first: a function Rust cannot say is left out.
    var params: [info.params.len][]const u8 = undefined;
    inline for (info.params, 0..) |p, i| params[i] = try rustType(g, p.type.?);
    const R = info.return_type.?;
    const ret = try rustType(g, R);
    const fn_type = try fnType(g, @typeInfo(F).pointer.child);

    var body: std.ArrayList(u8) = .empty;
    if (fd) |f| {
        for (f.doc) |line| try body.print(g.gpa, "    ///{s}{s}\n", .{ if (line.len > 0) " " else "", line });
        if (f.doc.len > 0) try body.appendSlice(g.gpa, "    ///\n");
    }
    try body.print(g.gpa, "    /// Vector {d} (LVO {d}).\n", .{ @divExact(-offset, @sizeOf(usize)) - 1, offset });
    try body.print(g.gpa, "    #[inline(always)]\n    pub unsafe fn {s}(&self", .{try ident(g.gpa, name)});
    var names: [info.params.len][]const u8 = undefined;
    inline for (info.params, 0..) |_, i| {
        if (i == 0) continue;
        const fd_name: ?[]const u8 = if (fd) |f| (if (i - 1 < f.params.len) f.params[i - 1] else null) else null;
        names[i] = if (fd_name) |n| try ident(g.gpa, n) else try std.fmt.allocPrint(g.gpa, "arg{d}", .{i});
        try body.print(g.gpa, ", {s}: {s}", .{ names[i], params[i] });
    }
    try body.append(g.gpa, ')');
    if (R != void) try body.print(g.gpa, " -> {s}", .{ret});
    try body.print(g.gpa, " {{\n        // SAFETY: the caller's - the library open, the arguments what it takes.\n        unsafe {{\n            let f: {s} = crate::library::vector_at(self as *const Self as *const ::core::ffi::c_void, {d});\n            f(self as *const Self as *mut Self", .{ fn_type, offset });
    inline for (info.params, 0..) |_, i| {
        if (i > 0) try body.print(g.gpa, ", {s}", .{names[i]});
    }
    try body.appendSlice(g.gpa, ")\n        }\n    }\n");
    try text.appendSlice(g.gpa, body.items);
}

// --- The files.

const header =
    \\// SPDX-License-Identifier: MIT
    \\// Generated by sdk/tools/rustgen from the SDK's types and interfaces
    \\// (`zig build rust-sys` in sdk/): change those, not this file.
    \\
;

const root_text =
    \\
    \\/// A field Zig aligns to one byte though its type is aligned more
    \\/// (`align(1)`): the value, read and written by copying.
    \\#[repr(C, packed(1))]
    \\pub struct Align1<T: Copy>(pub T);
    \\/// A field aligned to two bytes (`align(2)`).
    \\#[repr(C, packed(2))]
    \\pub struct Align2<T: Copy>(pub T);
    \\/// A field aligned to four bytes though its type is aligned more
    \\/// (`u64 align(4)`): the 64-bit fields of the structures whose layout
    \\/// is the ESP32s' too.
    \\#[repr(C, packed(4))]
    \\pub struct Align4<T: Copy>(pub T);
    \\
    \\macro_rules! aligned {
    \\    ($($name:ident),*) => {$(
    \\        impl<T: Copy> Clone for $name<T> {
    \\            fn clone(&self) -> Self {
    \\                *self
    \\            }
    \\        }
    \\        impl<T: Copy> Copy for $name<T> {}
    \\        impl<T: Copy + Default> Default for $name<T> {
    \\            fn default() -> Self {
    \\                $name(T::default())
    \\            }
    \\        }
    \\        impl<T: Copy> $name<T> {
    \\            /// The value.
    \\            pub const fn get(self) -> T {
    \\                self.0
    \\            }
    \\        }
    \\    )*};
    \\}
    \\aligned!(Align1, Align2, Align4);
    \\
;

pub fn main(init: std.process.Init) !void {
    @setEvalBranchQuota(100_000_000);
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const check = args.len == 4 and mem.eql(u8, args[1], "--check");
    if (args.len != 3 and !check) {
        std.debug.print("usage: rustgen [--check] <sdk dir> <out dir>\n", .{});
        std.process.exit(1);
    }
    const sdk_dir = args[args.len - 2];
    const out_dir = args[args.len - 1];

    var g: Gen = .{ .gpa = arena, .sdk_dir = sdk_dir, .io = io };
    inline for (found.types) |T| try g.type_names.put(arena, try mem.join(arena, ".", try folded(&g, try splitName(arena, @typeName(T)))), {});
    _ = try g.module("");
    inline for (found.types) |T| try emitType(&g, T);
    inline for (found.namespaces) |N| try emitNamespace(&g, N);

    const files = try layOut(&g);
    var stale = false;
    const cwd = std.Io.Dir.cwd();
    for (files.keys(), files.values()) |path, data| {
        const full = try std.fmt.allocPrint(arena, "{s}/{s}", .{ out_dir, path });
        if (check) {
            const current = cwd.readFileAlloc(io, full, arena, .unlimited) catch "";
            if (!mem.eql(u8, current, data)) {
                std.debug.print("rustgen: {s} is out of date with the SDK: run `zig build rust-sys` in sdk/\n", .{full});
                stale = true;
            }
            continue;
        }
        if (std.fs.path.dirname(full)) |dir| try cwd.createDirPath(io, dir);
        try cwd.writeFile(io, .{ .sub_path = full, .data = data });
    }
    // A module the SDK no longer has goes - or, checking, is stale.
    sweep: {
        const sys = try std.fmt.allocPrint(arena, "{s}/sys", .{out_dir});
        var dir = cwd.openDir(io, sys, .{ .iterate = true }) catch break :sweep;
        defer dir.close(io);
        var walker = try dir.walk(arena);
        var gone: std.ArrayList([]const u8) = .empty;
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file) continue;
            const rel = try std.fmt.allocPrint(arena, "sys/{s}", .{entry.path});
            if (!files.contains(rel)) try gone.append(arena, try arena.dupe(u8, entry.path));
        }
        for (gone.items) |path| {
            if (check) {
                std.debug.print("rustgen: {s}/sys/{s} is a module the SDK no longer has: run `zig build rust-sys` in sdk/\n", .{ out_dir, path });
                stale = true;
            } else {
                try dir.deleteFile(io, path);
            }
        }
    }
    if (stale) std.process.exit(1);
    std.debug.print("rustgen: {d} types, {d} namespaces, {d} files\n", .{ found.types.len, found.namespaces.len, files.count() });
}

/// The modules as files: `a::b` in `sys/a/b.rs`, declaring its children,
/// `sys.rs` the root.
fn layOut(g: *Gen) !std.StringArrayHashMapUnmanaged([]const u8) {
    // Every module's parents are modules too.
    var all: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (g.modules.keys()) |path| {
        var at: usize = 0;
        while (mem.indexOfPos(u8, path, at, "::")) |sep| : (at = sep + 2) try all.put(g.gpa, path[0..sep], {});
        try all.put(g.gpa, path, {});
    }
    try all.put(g.gpa, "", {});
    const Less = struct {
        keys: []const []const u8,
        pub fn lessThan(ctx: @This(), a: usize, b: usize) bool {
            return mem.lessThan(u8, ctx.keys[a], ctx.keys[b]);
        }
    };
    all.sort(Less{ .keys = all.keys() });

    var files: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
    for (all.keys()) |path| {
        var text: std.ArrayList(u8) = .empty;
        try text.appendSlice(g.gpa, header);
        if (path.len == 0) try text.appendSlice(g.gpa, root_text);
        // Its children, in order.
        var children: std.ArrayList([]const u8) = .empty;
        for (all.keys()) |other| {
            if (other.len == 0) continue;
            const parent = if (mem.lastIndexOf(u8, other, "::")) |sep| other[0..sep] else "";
            if (!mem.eql(u8, parent, path)) continue;
            const child = if (mem.lastIndexOf(u8, other, "::")) |sep| other[sep + 2 ..] else other;
            try children.append(g.gpa, child);
        }
        if (children.items.len > 0) try text.append(g.gpa, '\n');
        for (children.items) |child| try text.print(g.gpa, "pub mod {s};\n", .{child});
        if (g.modules.get(path)) |own| {
            if (own.items.len > 0) {
                try text.append(g.gpa, '\n');
                try text.appendSlice(g.gpa, own.items);
            }
        }
        var file: std.ArrayList(u8) = .empty;
        if (path.len == 0) {
            try file.appendSlice(g.gpa, "sys.rs");
        } else {
            try file.appendSlice(g.gpa, "sys/");
            var parts = mem.splitSequence(u8, path, "::");
            var first = true;
            while (parts.next()) |part| {
                if (!first) try file.append(g.gpa, '/');
                first = false;
                try file.appendSlice(g.gpa, if (mem.startsWith(u8, part, "r#")) part[2..] else part);
            }
            try file.appendSlice(g.gpa, ".rs");
        }
        try files.put(g.gpa, file.items, text.items);
    }
    return files;
}
