// SPDX-License-Identifier: MIT
//! cgen [--check] <sdk dir> <out file>: the C header of the SDK -
//! c/include/poweros/sys.h - its types, its constants and its libraries'
//! calls, as the AArch64 boards see them, for C and C++ programs built
//! with poweros-cc.
//!
//! **From the SDK, as rustgen.** The SDK is Zig, and every type a library
//! takes is an `extern struct` in it; Zig sees those types exactly at
//! compile time, so this tool walks them (`@typeInfo`) and writes each as
//! C lays out the same - with every size, alignment and field offset
//! beside it as a `_Static_assert`, which the compiler checks when a
//! program includes the header. A layout that came out differently would
//! not compile. The host is a 64-bit one, so `usize` and pointers are the
//! board's 8 bytes; the chip is the Raspberry Pi 4's `a64v80`.
//!
//! A string - `[*:0]const u8` - is `const char *`, what a literal is.
//! In C++ the header's names are in `namespace poweros` (its macros
//! aside), apart from the program's own.
//! The program's exec and dos are the layer's `SysBase` and `DOSBase`.
//!
//! **The names are the SDK's**, as an Amiga program's are: `struct
//! Window`, `WA_Title`, `OpenWindowTagList`. C has one namespace where
//! the SDK has a module for each file, so a name the SDK defines in more
//! than one library - each library's `NAME`, graphics' and layers' `Rect`
//! - carries its library's: `graphics_Rect`, `intuition_NAME`; and the
//! file's whole path where one library has it twice. So does a name the
//! C library's headers define (libc-names.txt, from libc-names.sh), which
//! a program includes beside this one: bsdsocket's `struct sockaddr` is
//! `bsdsocket_sockaddr`. A type inside another is joined to it:
//! `Foo.Kind` is `Foo_Kind`.
//!
//! - An extern struct or union is a `struct` or `union` of that name. A
//!   field Zig aligns less than its type (`u64 align(4)`) is packed to
//!   that alignment; a type C cannot say field by field is its bytes.
//! - An opaque type, and a Zig struct reached only through a pointer, is
//!   a `struct` declared and never defined.
//! - An enum is its tag type, a typedef, with each value a macro of it:
//!   `PixelFormat_rgba32`. A packed struct is its backing integer, with
//!   each field's mask (`Name_field`, and `_shift`/`_mask` for a wider
//!   one).
//! - A constant - an integer, a bool, a float, a string, an enum's value,
//!   an address - is a macro; one of Zig's own style, with no capital
//!   (`max_line`), always has its prefix, as a macro of that name would
//!   meet every field and argument named so. A type alias is a typedef.
//! - A library's interface (`interface/<lib>.zig`) gives a `static inline`
//!   function for each of its calls, the library's base as the first
//!   argument, calling through the base's jump table - with the call's
//!   documentation and its arguments' names from the library's .fd file.
//!
//! Zig's functions - the SDK's helpers - are not here: they are Zig code,
//! not the system's calls.
//!
//! With --check it writes nothing and fails if <out file> is not what it
//! would write.

const std = @import("std");
const mem = std.mem;
const Type = std.builtin.Type;
const sdk = @import("sdk");

/// The chip whose types these are (sdk/hardware/hardware.zig).
pub const poweros_chip: sdk.hardware.Chip = .a64v80;

// --- What there is: the namespaces and the types, as rustgen finds them.

fn declsOf(comptime T: type) []const Type.Declaration {
    return switch (@typeInfo(T)) {
        .@"struct" => |s| s.decls,
        .@"union" => |u| u.decls,
        .@"enum" => |e| e.decls,
        .@"opaque" => |o| o.decls,
        else => &.{},
    };
}

fn isNamespace(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct" => |s| s.layout == .auto and s.fields.len == 0 and !s.is_tuple,
        else => false,
    };
}

fn outsideTree(comptime T: type) bool {
    const name = @typeName(T);
    for ([_][]const u8{ "std.", "builtin.", "hardware.", "debug.", "fmt.", "mem.", "math." }) |prefix| {
        if (mem.startsWith(u8, name, prefix)) return true;
    }
    return false;
}

fn isDefined(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct" => |s| !s.is_tuple and !(s.layout == .auto and s.fields.len == 0),
        .@"union", .@"enum" => true,
        .@"opaque" => T != anyopaque,
        else => false,
    };
}

fn isAbi(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct" => |s| s.layout != .auto and !s.is_tuple,
        .@"union" => |u| u.layout != .auto,
        .@"enum" => true,
        .@"opaque" => T != anyopaque,
        else => false,
    };
}

const Found = struct {
    namespaces: []const type,
    types: []const type,
};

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
                    .pointer, .optional, .array, .vector, .@"fn" => addInside(&types, &n_types, value),
                    else => {},
                }
            } else if (isDefined(V) and isAbi(V)) {
                addReached(&types, &n_types, V);
            }
        }
    }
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
    // The interfaces' calls name types too.
    for (namespaces[0..n_namespaces]) |N| {
        if (!isInterface(N)) continue;
        for (declsOf(N.Fn)) |d| addInside(&types, &n_types, @field(N.Fn, d.name));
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

fn addReached(comptime types: *[8192]type, comptime n: *usize, comptime T: type) void {
    if (!isDefined(T)) return;
    if (contains(types[0..n.*], T)) return;
    types[n.*] = T;
    n.* += 1;
}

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

fn isInterface(comptime N: type) bool {
    return @hasDecl(N, "LVO") and @hasDecl(N, "Fn") and @TypeOf(N.LVO) == type and @TypeOf(N.Fn) == type and isNamespace(N.LVO) and isNamespace(N.Fn);
}

const found = find();

// --- Names.

/// C's and C++'s keywords, and what the C library's headers define that
/// a name of the SDK's would meet: each gets a `_` after it.
const reserved = [_][]const u8{
    "auto",      "break",     "case",     "char",      "const",        "continue",  "default",  "do",
    "double",    "else",      "enum",     "extern",    "float",        "for",       "goto",     "if",
    "inline",    "int",       "long",     "register",  "restrict",     "return",    "short",    "signed",
    "sizeof",    "static",    "struct",   "switch",    "typedef",      "union",     "unsigned", "void",
    "volatile",  "while",     "bool",     "true",      "false",        "class",     "delete",   "new",
    "namespace", "operator",  "private",  "protected", "public",       "template",  "this",     "throw",
    "try",       "catch",     "virtual",  "friend",    "typename",     "using",     "explicit", "mutable",
    "export",    "asm",       "alignas",  "alignof",   "and",          "or",        "not",      "xor",
    "compl",     "bitand",    "bitor",    "and_eq",    "or_eq",        "xor_eq",    "not_eq",   "nullptr",
    "decltype",  "noexcept",  "constexpr", "char8_t",  "char16_t",     "char32_t",  "wchar_t",  "concept",
    "requires",  "co_await",  "co_yield", "co_return", "static_assert", "thread_local", "typeid", "dynamic_cast",
    "static_cast", "const_cast", "reinterpret_cast", "NULL", "EOF", "errno", "stdin", "stdout",
    "stderr",    "assert",    "offsetof",
};

/// A Zig name as a C identifier: anything but a letter, a digit or `_`
/// becomes `_`, and a keyword gets a `_` after it.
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
    for (reserved) |word| {
        if (mem.eql(u8, out.items, word)) try out.append(gpa, '_');
    }
    return out.items;
}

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

/// A folder's own file - `libs/dos/dos.zig` - is the folder: its parts
/// once (`libs.dos.dos.FileHandle` is `libs.dos.FileHandle`).
fn folded(gpa: mem.Allocator, parts: []const []const u8, last_too: bool) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (parts, 0..) |part, i| {
        if (i > 0 and (last_too or i < parts.len - 1) and mem.eql(u8, part, parts[i - 1])) continue;
        try out.append(gpa, part);
    }
    return out.items;
}

/// Where a name is: the library it is of (`intuition` for libs.intuition.*
/// and interface.intuition.*), its module's path joined (`libs_intuition_
/// windows`), and its own name.
const Place = struct { lib: []const u8, path: []const u8, name: []const u8 };

fn libOf(parts: []const []const u8) []const u8 {
    if (parts.len == 0) return "sdk";
    for ([_][]const u8{ "libs", "devices", "resources", "interface" }) |top| {
        if (mem.eql(u8, parts[0], top) and parts.len > 1) return parts[1];
    }
    return parts[0];
}

fn modulePlace(g: *Gen, module_parts: []const []const u8) !Place {
    const lib = try ident(g.gpa, libOf(module_parts));
    var path: std.ArrayList(u8) = .empty;
    for (module_parts, 0..) |part, i| {
        if (i > 0) try path.append(g.gpa, '_');
        try path.appendSlice(g.gpa, part);
    }
    return .{ .lib = lib, .path = if (path.items.len == 0) "sdk" else try ident(g.gpa, path.items), .name = "" };
}

/// A type's place: its module ends at the first part that is a type.
fn typePlace(g: *Gen, zig_name: []const u8) !Place {
    var parts = try folded(g.gpa, try splitName(g.gpa, zig_name), false);
    if (parts.len > 1 and mem.eql(u8, parts[0], "sdk")) parts = parts[1..];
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
    var place = try modulePlace(g, parts[0..end]);
    var name: std.ArrayList(u8) = .empty;
    for (parts[end..], 0..) |part, i| {
        if (i > 0) try name.append(g.gpa, '_');
        try name.appendSlice(g.gpa, part);
    }
    place.name = try ident(g.gpa, name.items);
    return place;
}

fn namespacePlace(g: *Gen, comptime N: type) !Place {
    if (N == sdk) return .{ .lib = "sdk", .path = "sdk", .name = "" };
    var parts = try folded(g.gpa, try splitName(g.gpa, @typeName(N)), true);
    if (parts.len > 1 and mem.eql(u8, parts[0], "sdk")) parts = parts[1..];
    return modulePlace(g, parts);
}

/// Struct and union tags are one of C's namespaces and everything else -
/// typedefs, functions, macros - the other; C++ has them as one, so names
/// meet across the two.
const Space = enum { tag, ordinary };

const Entity = struct {
    space: Space,
    place: Place,
    /// A Zig-style name (`max_line`, `last`) as a macro would meet the
    /// fields and arguments of that name: it always has its prefix.
    always_prefixed: bool = false,
    /// What it is: two entities of one name and one identity are one
    /// (a constant re-exported), of two identities two.
    identity: []const u8,
};

const Unsupported = error{Unsupported};

const Gen = struct {
    gpa: mem.Allocator,
    sdk_dir: []const u8,
    io: std.Io,
    /// Every defined type's folded Zig name, for `typePlace`.
    type_names: std.StringHashMapUnmanaged(void) = .empty,
    entities: std.ArrayList(Entity) = .empty,
    /// space + identity -> the C name.
    names: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// Each type's definition, by its Zig name, and the types it holds by
    /// value - written in the order those come first.
    definitions: std.StringArrayHashMapUnmanaged([]const u8) = .empty,
    value_deps: std.StringHashMapUnmanaged([]const []const u8) = .empty,
    forward: std.ArrayList(u8) = .empty,
    typedefs: std.ArrayList(u8) = .empty,
    constants: std.ArrayList(u8) = .empty,
    aliases: std.ArrayList(u8) = .empty,
    calls: std.ArrayList(u8) = .empty,
    emitted: std.StringHashMapUnmanaged(void) = .empty,
    /// What the C library's headers define (libc-names.txt): a name of
    /// these is the SDK's only with its library's prefix.
    libc: std.StringHashMapUnmanaged(void) = .empty,
    /// Its macros: a field or an argument of one of these names would be
    /// expanded.
    libc_macros: std.StringHashMapUnmanaged(void) = .empty,

    /// A field's or an argument's name: a `_` after one of the C
    /// library's macros.
    fn member(gen: *Gen, name: []const u8) ![]const u8 {
        const id = try ident(gen.gpa, name);
        if (gen.libc_macros.contains(id)) return std.fmt.allocPrint(gen.gpa, "{s}_", .{id});
        return id;
    }

    fn add(g: *Gen, space: Space, place: Place, identity: []const u8) !void {
        try g.entities.append(g.gpa, .{ .space = space, .place = place, .identity = identity });
    }

    /// A constant: a macro, prefixed when its name has no capital.
    fn addConstant(g: *Gen, place: Place, identity: []const u8) !void {
        var lower = true;
        for (place.name) |c| {
            if (std.ascii.isUpper(c)) lower = false;
        }
        try g.entities.append(g.gpa, .{ .space = .ordinary, .place = place, .identity = identity, .always_prefixed = lower });
    }

    fn key(g: *Gen, space: Space, identity: []const u8) ![]const u8 {
        return std.fmt.allocPrint(g.gpa, "{s}:{s}", .{ @tagName(space), identity });
    }

    fn nameOf(g: *Gen, space: Space, identity: []const u8) ![]const u8 {
        return g.names.get(try g.key(space, identity)) orelse error.Unsupported;
    }

    /// Each entity's C name: its own, unless another of another identity
    /// has it too; then its library's prefix, or where one library has it
    /// twice, its module's path.
    fn resolve(g: *Gen) !void {
        const Group = struct { space: Space, ids: std.ArrayList(usize) };
        var groups: std.StringArrayHashMapUnmanaged(Group) = .empty;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        for (g.entities.items, 0..) |e, i| {
            const k = try std.fmt.allocPrint(g.gpa, "{s}:{s}:{s}", .{ @tagName(e.space), e.place.name, e.identity });
            if ((try seen.getOrPut(g.gpa, k)).found_existing) continue;
            // One group for both spaces: C++ makes a struct's tag a type's
            // name, as a typedef's.
            const gk = e.place.name;
            const got = try groups.getOrPut(g.gpa, gk);
            if (!got.found_existing) got.value_ptr.* = .{ .space = e.space, .ids = .empty };
            try got.value_ptr.ids.append(g.gpa, i);
        }
        for (groups.values()) |group| {
            const ids = group.ids.items;
            if (ids.len == 1) {
                const e = g.entities.items[ids[0]];
                const name = if (e.always_prefixed or g.libc.contains(e.place.name)) try std.fmt.allocPrint(g.gpa, "{s}_{s}", .{ e.place.lib, e.place.name }) else e.place.name;
                try g.names.put(g.gpa, try g.key(e.space, e.identity), name);
                continue;
            }
            for (ids) |i| {
                const e = g.entities.items[i];
                var same_lib = false;
                for (ids) |j| {
                    if (j != i and mem.eql(u8, g.entities.items[j].place.lib, e.place.lib)) same_lib = true;
                }
                const prefix = if (same_lib) e.place.path else e.place.lib;
                try g.names.put(g.gpa, try g.key(e.space, e.identity), try std.fmt.allocPrint(g.gpa, "{s}_{s}", .{ prefix, e.place.name }));
            }
        }
    }
};

// --- Types as C says them.

fn intName(signedness: std.builtin.Signedness, bits: u16) Unsupported![]const u8 {
    const rounded: u16 = if (bits <= 8) 8 else if (bits <= 16) 16 else if (bits <= 32) 32 else if (bits <= 64) 64 else if (bits <= 128) 128 else return error.Unsupported;
    return switch (signedness) {
        .unsigned => switch (rounded) {
            8 => "uint8_t",
            16 => "uint16_t",
            32 => "uint32_t",
            64 => "uint64_t",
            else => "unsigned __int128",
        },
        .signed => switch (rounded) {
            8 => "int8_t",
            16 => "int16_t",
            32 => "int32_t",
            64 => "int64_t",
            else => "__int128",
        },
    };
}

/// The C name of a defined type, `struct X` for a struct.
fn definedName(g: *Gen, comptime T: type) ![]const u8 {
    if (!isDefined(T) or !contains(found.types, T)) return error.Unsupported;
    return switch (@typeInfo(T)) {
        .@"opaque" => std.fmt.allocPrint(g.gpa, "struct {s}", .{try g.nameOf(.tag, @typeName(T))}),
        .@"struct" => |s| switch (s.layout) {
            .@"packed" => g.nameOf(.ordinary, @typeName(T)),
            else => std.fmt.allocPrint(g.gpa, "struct {s}", .{try g.nameOf(.tag, @typeName(T))}),
        },
        .@"union" => |u| switch (u.layout) {
            .@"packed" => g.nameOf(.ordinary, @typeName(T)),
            .@"extern" => std.fmt.allocPrint(g.gpa, "union {s}", .{try g.nameOf(.tag, @typeName(T))}),
            .auto => std.fmt.allocPrint(g.gpa, "struct {s}", .{try g.nameOf(.tag, @typeName(T))}),
        },
        .@"enum" => g.nameOf(.ordinary, @typeName(T)),
        else => error.Unsupported,
    };
}

/// A declaration of `T` named `d` (empty for an abstract one, as a
/// parameter's type), with `const_self` when the object itself is const:
/// C's declarators, inside out.
fn decl(g: *Gen, comptime T: type, d: []const u8, const_self: bool) (Unsupported || mem.Allocator.Error)![]const u8 {
    @setEvalBranchQuota(100_000_000);
    const cq: []const u8 = if (const_self) "const " else "";
    const sep: []const u8 = if (d.len == 0) "" else " ";
    const base: ?[]const u8 = if (T == usize) "uintptr_t" else if (T == isize) "intptr_t" else if (T == c_int) "int" else if (T == c_uint) "unsigned int" else if (T == c_long) "long" else if (T == c_ulong) "unsigned long" else if (T == c_char) "char" else if (T == anyopaque) "void" else null;
    if (base) |b| return std.fmt.allocPrint(g.gpa, "{s}{s}{s}{s}", .{ cq, b, sep, d });
    switch (@typeInfo(T)) {
        .void, .noreturn => return std.fmt.allocPrint(g.gpa, "void{s}{s}", .{ sep, d }),
        .bool => return std.fmt.allocPrint(g.gpa, "{s}bool{s}{s}", .{ cq, sep, d }),
        .int => |int| return std.fmt.allocPrint(g.gpa, "{s}{s}{s}{s}", .{ cq, try intName(int.signedness, int.bits), sep, d }),
        .float => |f| return std.fmt.allocPrint(g.gpa, "{s}{s}{s}{s}", .{ cq, switch (f.bits) {
            32 => "float",
            64 => "double",
            else => return error.Unsupported,
        }, sep, d }),
        .pointer => |p| {
            if (p.size == .slice) return error.Unsupported;
            return pointerDecl(g, p.child, p.is_const, isString(p), d, const_self);
        },
        .optional => |o| switch (@typeInfo(o.child)) {
            .pointer => |p| {
                if (p.size == .slice) return error.Unsupported;
                return pointerDecl(g, p.child, p.is_const, isString(p), d, const_self);
            },
            else => return error.Unsupported,
        },
        .array => |a| {
            const len = a.len + (if (a.sentinel_ptr != null) 1 else 0);
            return decl(g, a.child, try std.fmt.allocPrint(g.gpa, "{s}[{d}]", .{ d, len }), const_self);
        },
        .vector => |v| return decl(g, v.child, try std.fmt.allocPrint(g.gpa, "{s}[{d}]", .{ d, v.len }), const_self),
        .@"fn" => |f| {
            if (!f.calling_convention.eql(std.builtin.CallingConvention.c) or f.is_generic) return error.Unsupported;
            var params: std.ArrayList(u8) = .empty;
            inline for (f.params, 0..) |p, i| {
                if (i > 0) try params.appendSlice(g.gpa, ", ");
                try params.appendSlice(g.gpa, try decl(g, p.type orelse return error.Unsupported, "", false));
            }
            if (f.is_var_args) try params.appendSlice(g.gpa, if (f.params.len > 0) ", ..." else "...");
            if (f.params.len == 0 and !f.is_var_args) try params.appendSlice(g.gpa, "void");
            return decl(g, f.return_type orelse return error.Unsupported, try std.fmt.allocPrint(g.gpa, "{s}({s})", .{ d, params.items }), false);
        },
        .@"struct", .@"union", .@"enum", .@"opaque" => return std.fmt.allocPrint(g.gpa, "{s}{s}{s}{s}", .{ cq, try definedName(g, T), sep, d }),
        else => return error.Unsupported,
    }
}

/// A pointer to bytes ended by a zero, `[*:0]const u8`: a string, C's
/// `char *`, which a literal is passed as.
fn isString(comptime p: Type.Pointer) bool {
    return p.child == u8 and p.size != .one and p.sentinel() != null and p.sentinel().? == 0;
}

fn pointerDecl(g: *Gen, comptime Child: type, comptime child_const: bool, comptime string: bool, d: []const u8, const_self: bool) (Unsupported || mem.Allocator.Error)![]const u8 {
    var inner: []const u8 = try std.fmt.allocPrint(g.gpa, "*{s}{s}", .{ if (const_self) "const " else "", d });
    if (string) return std.fmt.allocPrint(g.gpa, "{s}char {s}", .{ if (child_const) "const " else "", inner });
    switch (@typeInfo(Child)) {
        .array, .@"fn" => inner = try std.fmt.allocPrint(g.gpa, "({s})", .{inner}),
        else => {},
    }
    return decl(g, Child, inner, child_const and @typeInfo(Child) != .@"fn");
}

/// The types `T` holds by value: what has to be defined before it.
fn valueDeps(g: *Gen, comptime T: type, out: *std.ArrayList([]const u8)) !void {
    switch (@typeInfo(T)) {
        .array => |a| try valueDeps(g, a.child, out),
        .vector => |v| try valueDeps(g, v.child, out),
        .@"struct", .@"union" => if (isDefined(T) and contains(found.types, T)) try out.append(g.gpa, @typeName(T)),
        else => {},
    }
}

fn lessAligned(comptime f: Type.StructField) bool {
    return fieldAlign(f) < @alignOf(f.type);
}

fn fieldAlign(comptime f: anytype) comptime_int {
    return f.alignment orelse @alignOf(f.type);
}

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

// --- Pass 1: every name there will be.

fn registerType(g: *Gen, comptime T: type) !void {
    const place = try typePlace(g, @typeName(T));
    const space: Space = switch (@typeInfo(T)) {
        .@"enum" => .ordinary,
        .@"struct" => |s| if (s.layout == .@"packed") .ordinary else .tag,
        .@"union" => |u| if (u.layout == .@"packed") .ordinary else .tag,
        else => .tag,
    };
    try g.add(space, place, @typeName(T));
}

/// Whether a pointer constant of type `P` is an address (`@ptrFromInt`)
/// rather than a pointer to Zig's own data, which C has no value for: a
/// many-item pointer, or one to an opaque type or to a pointer.
fn isAddressType(comptime P: type) bool {
    const p = switch (@typeInfo(P)) {
        .pointer => |p| p,
        .optional => |o| switch (@typeInfo(o.child)) {
            .pointer => |p| p,
            else => return false,
        },
        else => return false,
    };
    if (p.size == .slice) return false;
    if (p.size == .many or p.size == .c) return true;
    return switch (@typeInfo(p.child)) {
        .@"opaque", .pointer => true,
        else => false,
    };
}

/// What a constant is, for telling two of one name apart: its type and
/// its value.
fn valueKey(g: *Gen, comptime V: type, comptime value: V) (Unsupported || mem.Allocator.Error)![]const u8 {
    @setEvalBranchQuota(100_000_000);
    return switch (@typeInfo(V)) {
        .comptime_int, .int => std.fmt.allocPrint(g.gpa, "int:{d}", .{value}),
        .comptime_float, .float => std.fmt.allocPrint(g.gpa, "float:{e}", .{@as(f64, value)}),
        .bool => if (value) "bool:1" else "bool:0",
        .@"enum" => |e| std.fmt.allocPrint(g.gpa, "{s}:{d}", .{ @typeName(V), @as(e.tag_type, @intFromEnum(value)) }),
        .pointer => |p| blk: {
            const child = @typeInfo(p.child);
            if (p.size == .one and child == .array and child.array.child == u8) break :blk std.fmt.allocPrint(g.gpa, "str:{s}", .{@as([]const u8, value)});
            if (p.size == .slice and p.child == u8) break :blk std.fmt.allocPrint(g.gpa, "str:{s}", .{value});
            if (comptime !isAddressType(V)) return error.Unsupported;
            break :blk std.fmt.allocPrint(g.gpa, "{s}@{d}", .{ @typeName(V), @intFromPtr(value) });
        },
        .optional => blk: {
            if (comptime !isAddressType(V)) return error.Unsupported;
            break :blk if (value) |v| std.fmt.allocPrint(g.gpa, "{s}@{d}", .{ @typeName(V), @intFromPtr(v) }) else std.fmt.allocPrint(g.gpa, "{s}@null", .{@typeName(V)});
        },
        else => error.Unsupported,
    };
}

/// A declaration's identity: its name and what it is - the same constant
/// re-exported is one, two of one value and two names two.
fn declIdentity(g: *Gen, name: []const u8, what: []const u8) ![]const u8 {
    return std.fmt.allocPrint(g.gpa, "{s}|{s}", .{ name, what });
}

/// An interface's `LVO` and `Fn`: what its calls are made of, not names
/// of their own.
fn isCallsPart(comptime N: type) bool {
    return mem.endsWith(u8, @typeName(N), ".LVO") or mem.endsWith(u8, @typeName(N), ".Fn");
}

fn registerNamespace(g: *Gen, comptime N: type) !void {
    @setEvalBranchQuota(100_000_000);
    if (comptime isCallsPart(N)) return;
    const place = try namespacePlace(g, N);
    inline for (comptime declsOf(N)) |d| {
        const value = @field(N, d.name);
        const V = @TypeOf(value);
        var p = place;
        p.name = try ident(g.gpa, d.name);
        if (V == type) {
            if (!isNamespace(value) and !(isDefined(value) and contains(found.types, value))) {
                try g.add(.ordinary, p, try declIdentity(g, d.name, "alias:" ++ @typeName(value)));
            } else if (isDefined(value) and contains(found.types, value)) {
                // A type under another name: a typedef of that name.
                const own = try typePlace(g, @typeName(value));
                if (!mem.eql(u8, own.name, p.name)) try g.add(.ordinary, p, try declIdentity(g, d.name, "alias:" ++ @typeName(value)));
            }
        } else if (valueKey(g, V, value)) |k| {
            try g.addConstant(p, try declIdentity(g, d.name, k));
        } else |err| switch (err) {
            error.Unsupported => {},
            else => |e| return e,
        }
    }
    if (comptime isInterface(N)) {
        inline for (comptime declsOf(N.Fn)) |d| {
            if (@hasDecl(N.LVO, d.name)) {
                var p = place;
                p.name = try ident(g.gpa, d.name);
                try g.add(.ordinary, p, "fn:" ++ @typeName(N) ++ "." ++ d.name);
            }
        }
    }
}

// --- Pass 2: the header.

fn emitType(g: *Gen, comptime T: type) !void {
    @setEvalBranchQuota(100_000_000);
    const zig_name = @typeName(T);
    switch (@typeInfo(T)) {
        .@"opaque" => try g.forward.print(g.gpa, "struct {s};\n", .{try g.nameOf(.tag, zig_name)}),
        .@"struct" => |s| switch (s.layout) {
            .auto => try g.forward.print(g.gpa, "struct {s};\n", .{try g.nameOf(.tag, zig_name)}),
            .@"packed" => try emitPacked(g, T),
            .@"extern" => {
                const name = try g.nameOf(.tag, zig_name);
                try g.forward.print(g.gpa, "struct {s};\n", .{name});
                try emitAggregate(g, T, "struct", name);
            },
        },
        .@"union" => |u| switch (u.layout) {
            .auto => try g.forward.print(g.gpa, "struct {s};\n", .{try g.nameOf(.tag, zig_name)}),
            .@"packed" => try g.typedefs.print(g.gpa, "/* `{s}`: a packed union, its bits. */\ntypedef {s} {s};\n", .{ zig_name, try intName(.unsigned, @bitSizeOf(T)), try g.nameOf(.ordinary, zig_name) }),
            .@"extern" => {
                const name = try g.nameOf(.tag, zig_name);
                try g.forward.print(g.gpa, "union {s};\n", .{name});
                try emitAggregate(g, T, "union", name);
            },
        },
        .@"enum" => |e| {
            const name = try g.nameOf(.ordinary, zig_name);
            const tag = try intName(@typeInfo(e.tag_type).int.signedness, @typeInfo(e.tag_type).int.bits);
            try g.typedefs.print(g.gpa, "/* `{s}`: an enum, its tag; the values Zig names are its macros. */\ntypedef {s} {s};\n", .{ zig_name, tag, name });
            inline for (e.fields) |f| try g.typedefs.print(g.gpa, "#define {s}_{s} (({s}){d})\n", .{ name, try ident(g.gpa, f.name), name, f.value });
        },
        else => unreachable,
    }
}

fn emitAggregate(g: *Gen, comptime T: type, comptime kind: []const u8, name: []const u8) !void {
    @setEvalBranchQuota(100_000_000);
    const fields = switch (@typeInfo(T)) {
        inline .@"struct", .@"union" => |s| s.fields,
        else => unreachable,
    };
    var text: std.ArrayList(u8) = .empty;
    var deps: std.ArrayList([]const u8) = .empty;
    const whole = blk: {
        var body: std.ArrayList(u8) = .empty;
        inline for (fields) |f| {
            if (comptime @hasField(@TypeOf(f), "is_comptime") and f.is_comptime) continue;
            const field_name = try g.member(f.name);
            const line = decl(g, f.type, field_name, false) catch |err| switch (err) {
                error.Unsupported => break :blk false,
                else => |e| return e,
            };
            if (comptime kind[0] == 's' and lessAligned(f)) {
                try body.print(g.gpa, "    {s} __attribute__((packed, aligned({d})));\n", .{ line, fieldAlign(f) });
            } else if (comptime kind[0] == 'u' and fieldAlign(f) < @alignOf(f.type)) {
                break :blk false;
            } else {
                try body.print(g.gpa, "    {s};\n", .{line});
            }
            try valueDeps(g, f.type, &deps);
        }
        try text.print(g.gpa, "\n/* `{s}`. */\n{s} {s} {{\n{s}}}", .{ @typeName(T), kind, name, body.items });
        break :blk true;
    };
    if (!whole) {
        text.clearRetainingCapacity();
        deps.clearRetainingCapacity();
        try text.print(g.gpa, "\n/* `{s}`: a type C cannot say field by field. */\n{s} {s} {{\n    unsigned char _bytes[{d}];\n}}", .{ @typeName(T), kind, name, @sizeOf(T) });
    }
    if (@alignOf(T) > naturalAlign(T) or !whole) {
        try text.print(g.gpa, " __attribute__((aligned({d})))", .{@alignOf(T)});
    }
    try text.appendSlice(g.gpa, ";\n");
    try text.print(g.gpa, "POWEROS_LAYOUT(sizeof({s} {s}) == {d} && POWEROS_ALIGNOF({s} {s}) == {d});\n", .{ kind, name, @sizeOf(T), kind, name, @alignOf(T) });
    if (whole and comptime kind[0] == 's') {
        inline for (fields) |f| {
            if (comptime f.is_comptime) continue;
            try text.print(g.gpa, "POWEROS_LAYOUT(offsetof(struct {s}, {s}) == {d});\n", .{ name, try g.member(f.name), @offsetOf(T, f.name) });
        }
    }
    try g.definitions.put(g.gpa, @typeName(T), text.items);
    try g.value_deps.put(g.gpa, @typeName(T), deps.items);
}

fn emitPacked(g: *Gen, comptime T: type) !void {
    @setEvalBranchQuota(100_000_000);
    const s = @typeInfo(T).@"struct";
    const backing = try intName(.unsigned, @bitSizeOf(s.backing_integer.?));
    const name = try g.nameOf(.ordinary, @typeName(T));
    try g.typedefs.print(g.gpa, "/* `{s}`: a packed struct, its {d} bits. */\ntypedef {s} {s};\n", .{ @typeName(T), @bitSizeOf(T), backing, name });
    inline for (s.fields) |f| {
        const offset = @bitOffsetOf(T, f.name);
        const bits = @bitSizeOf(f.type);
        const mask: u128 = ((@as(u128, 1) << bits) - 1) << offset;
        const field = try ident(g.gpa, f.name);
        if (bits == 1) {
            try g.typedefs.print(g.gpa, "#define {s}_{s} (({s})0x{x})\n", .{ name, field, name, mask });
        } else {
            try g.typedefs.print(g.gpa, "#define {s}_{s}_shift {d}\n#define {s}_{s}_mask (({s})0x{x})\n", .{ name, field, offset, name, field, name, mask });
        }
    }
}

/// A string as a C literal: octal escapes, which stop after three digits
/// where a hex one would run on.
const Escaped = struct {
    bytes: []const u8,

    pub fn format(e: Escaped, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (e.bytes) |c| {
            switch (c) {
                '"' => try w.writeAll("\\\""),
                '\\' => try w.writeAll("\\\\"),
                '\n' => try w.writeAll("\\n"),
                '\t' => try w.writeAll("\\t"),
                '?' => try w.writeAll("\\?"),
                0x20...0x21, 0x23...0x3E, 0x40...0x5B, 0x5D...0x7E => try w.writeByte(c),
                else => try w.print("\\{o:0>3}", .{c}),
            }
        }
    }
};

fn intLiteral(g: *Gen, v: anytype) ![]const u8 {
    const x: i128 = v;
    // Flags and tags read better in hex: from 0x10000 on.
    if (x >= 0x10000 and x <= std.math.maxInt(i32)) return std.fmt.allocPrint(g.gpa, "0x{x}", .{x});
    if (x >= std.math.minInt(i32) and x <= std.math.maxInt(i32)) {
        if (x == std.math.minInt(i32)) return "(-2147483647 - 1)";
        return std.fmt.allocPrint(g.gpa, "{d}", .{x});
    }
    if (x >= 0 and x <= std.math.maxInt(u32)) return std.fmt.allocPrint(g.gpa, "0x{x}u", .{x});
    if (x >= std.math.minInt(i64) and x < 0) return if (x == std.math.minInt(i64)) "(-9223372036854775807ll - 1)" else std.fmt.allocPrint(g.gpa, "{d}ll", .{x});
    if (x >= 0 and x <= std.math.maxInt(u64)) return std.fmt.allocPrint(g.gpa, "0x{x}ull", .{x});
    return error.Unsupported;
}

/// A constant as a C expression.
fn valueExpr(g: *Gen, comptime V: type, comptime value: V) (Unsupported || mem.Allocator.Error)![]const u8 {
    @setEvalBranchQuota(100_000_000);
    return switch (@typeInfo(V)) {
        .comptime_int, .int => intLiteral(g, value),
        .comptime_float => std.fmt.allocPrint(g.gpa, "{e}", .{@as(f64, value)}),
        .float => |f| std.fmt.allocPrint(g.gpa, "{e}{s}", .{ @as(f64, value), if (f.bits == 32) "f" else "" }),
        .bool => if (value) "1" else "0",
        .@"enum" => |e| std.fmt.allocPrint(g.gpa, "(({s}){d})", .{ try definedName(g, V), @as(e.tag_type, @intFromEnum(value)) }),
        .pointer => |p| blk: {
            const child = @typeInfo(p.child);
            if (p.size == .one and child == .array and child.array.child == u8) break :blk std.fmt.allocPrint(g.gpa, "\"{f}\"", .{Escaped{ .bytes = value }});
            if (p.size == .slice and p.child == u8) break :blk std.fmt.allocPrint(g.gpa, "\"{f}\"", .{Escaped{ .bytes = value }});
            if (comptime !isAddressType(V)) return error.Unsupported;
            break :blk std.fmt.allocPrint(g.gpa, "(({s})(uintptr_t)0x{x}ull)", .{ try decl(g, V, "", false), @intFromPtr(value) });
        },
        .optional => if (comptime !isAddressType(V)) error.Unsupported else if (value) |v| std.fmt.allocPrint(g.gpa, "(({s})(uintptr_t)0x{x}ull)", .{ try decl(g, V, "", false), @intFromPtr(v) }) else std.fmt.allocPrint(g.gpa, "(({s})0)", .{try decl(g, V, "", false)}),
        else => error.Unsupported,
    };
}

fn emitNamespace(g: *Gen, comptime N: type) !void {
    @setEvalBranchQuota(100_000_000);
    if (comptime isCallsPart(N)) return;
    inline for (comptime declsOf(N)) |d| try emitDecl(g, d.name, @field(N, d.name));
    if (comptime isInterface(N)) try emitInterface(g, N);
}

/// One declaration of a namespace's, once: a typedef, or a constant's
/// macro.
fn emitDecl(g: *Gen, comptime decl_name: []const u8, comptime value: anytype) !void {
    @setEvalBranchQuota(100_000_000);
    const V = @TypeOf(value);
    if (V == type) {
        if (comptime isNamespace(value)) return;
        const identity = try declIdentity(g, decl_name, "alias:" ++ @typeName(value));
        const name = g.nameOf(.ordinary, identity) catch return;
        if ((try g.emitted.getOrPut(g.gpa, try g.key(.ordinary, identity))).found_existing) return;
        const text = decl(g, value, name, false) catch |err| switch (err) {
            error.Unsupported => return,
            else => |e| return e,
        };
        try g.aliases.print(g.gpa, "typedef {s};\n", .{text});
    } else {
        const k = try declIdentity(g, decl_name, valueKey(g, V, value) catch |err| switch (err) {
            error.Unsupported => return,
            else => |e| return e,
        });
        const name = g.nameOf(.ordinary, k) catch return;
        if ((try g.emitted.getOrPut(g.gpa, try g.key(.ordinary, k))).found_existing) return;
        const expr = valueExpr(g, V, value) catch |err| switch (err) {
            error.Unsupported => return,
            else => |e| return e,
        };
        try g.constants.print(g.gpa, "#define {s} {s}\n", .{ name, expr });
    }
}

const FdFunction = struct {
    doc: []const []const u8,
    params: []const []const u8,
};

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

fn emitInterface(g: *Gen, comptime N: type) !void {
    @setEvalBranchQuota(100_000_000);
    const fn_decls = comptime declsOf(N.Fn);
    if (fn_decls.len == 0) return;
    const lib = comptime blk: {
        const name = @typeName(N);
        const dot = mem.lastIndexOfScalar(u8, name, '.') orelse break :blk name;
        break :blk name[dot + 1 ..];
    };
    const fd = try readFd(g, lib);
    try g.calls.print(g.gpa, "\n/* --- {s} --- */\n", .{lib});
    inline for (fn_decls) |d| {
        if (@hasDecl(N.LVO, d.name)) {
            emitCall(g, N, d.name, fd.get(d.name)) catch |err| switch (err) {
                error.Unsupported => {},
                else => |e| return e,
            };
        }
    }
}

fn emitCall(g: *Gen, comptime N: type, comptime name: []const u8, fd: ?FdFunction) !void {
    @setEvalBranchQuota(100_000_000);
    const F = @typeInfo(@field(N.Fn, name)).pointer.child;
    const info = @typeInfo(F).@"fn";
    const offset: isize = @field(N.LVO, name);
    const c_name = try g.nameOf(.ordinary, "fn:" ++ @typeName(N) ++ "." ++ name);
    // The arguments, named as the .fd file names them.
    var params: std.ArrayList(u8) = .empty;
    var args: std.ArrayList(u8) = .empty;
    inline for (info.params, 0..) |p, i| {
        const arg_name: []const u8 = if (i == 0) "_base" else blk: {
            const fd_name: ?[]const u8 = if (fd) |f| (if (i - 1 < f.params.len) f.params[i - 1] else null) else null;
            break :blk if (fd_name) |n| try g.member(n) else try std.fmt.allocPrint(g.gpa, "arg{d}", .{i});
        };
        if (i > 0) {
            try params.appendSlice(g.gpa, ", ");
            try args.appendSlice(g.gpa, ", ");
        }
        try params.appendSlice(g.gpa, try decl(g, p.type.?, arg_name, false));
        try args.appendSlice(g.gpa, arg_name);
    }
    if (info.params.len == 0) return error.Unsupported;
    const R = info.return_type.?;
    const head = try decl(g, R, try std.fmt.allocPrint(g.gpa, "{s}({s})", .{ c_name, params.items }), false);
    const cast = try decl(g, *const F, "", false);
    const returns = R != void and R != noreturn;

    var body: std.ArrayList(u8) = .empty;
    try body.appendSlice(g.gpa, "\n");
    if (fd) |f| {
        if (f.doc.len > 0) {
            try body.appendSlice(g.gpa, "/*\n");
            for (f.doc) |line| {
                // A comment's end inside the text would end it early.
                const safe = try mem.replaceOwned(u8, g.gpa, line, "*/", "* /");
                try body.print(g.gpa, " *{s}{s}\n", .{ if (safe.len > 0) " " else "", safe });
            }
            try body.appendSlice(g.gpa, " *\n");
            try body.print(g.gpa, " * Vector {d} (LVO {d}).\n */\n", .{ @divExact(-offset, @sizeOf(usize)) - 1, offset });
        } else try body.print(g.gpa, "/* Vector {d} (LVO {d}). */\n", .{ @divExact(-offset, @sizeOf(usize)) - 1, offset });
    } else try body.print(g.gpa, "/* Vector {d} (LVO {d}). */\n", .{ @divExact(-offset, @sizeOf(usize)) - 1, offset });
    try body.print(g.gpa, "static inline {s}\n{{\n    {s}(({s})POWEROS_VECTOR(_base, {d}))({s});\n", .{ head, if (returns) "return " else "", cast, offset, args.items });
    if (R == noreturn) try body.appendSlice(g.gpa, "    __builtin_unreachable();\n");
    try body.appendSlice(g.gpa, "}\n");
    try g.calls.appendSlice(g.gpa, body.items);
}

const prologue =
    \\/* SPDX-License-Identifier: MIT */
    \\/*
    \\ * <poweros/sys.h>: the SDK's types, constants and libraries' calls, for
    \\ * C and C++. Generated by sdk/tools/cgen from the SDK's Zig
    \\ * (`zig build c-sys` in sdk/): change those, not this file.
    \\ *
    \\ * The names are the SDK's; one the SDK defines in more than one
    \\ * library carries its library's (graphics_Rect, intuition_NAME). A
    \\ * library's call takes its base first:
    \\ *
    \\ *     struct IntuitionBase *ib = (struct IntuitionBase *)OpenLibrary(SysBase, INTUITIONNAME, 0);
    \\ *     struct Window *w = OpenWindowTagList(ib, tags);
    \\ *
    \\ * Every layout is checked as the header is compiled.
    \\ */
    \\#ifndef POWEROS_SYS_H
    \\#define POWEROS_SYS_H
    \\
    \\#include <stdbool.h>
    \\#include <stddef.h>
    \\#include <stdint.h>
    \\
    \\/* In C++ all of it is in `namespace poweros`, the macros aside: a C++
    \\ * program's own names - its library's in the global namespace - stay
    \\ * apart from the SDK's (`using namespace poweros;` where wanted). */
    \\#ifdef __cplusplus
    \\#define POWEROS_LAYOUT(x) static_assert(x, "the SDK's layout")
    \\#define POWEROS_ALIGNOF(t) alignof(t)
    \\namespace poweros {
    \\extern "C" {
    \\#else
    \\#define POWEROS_LAYOUT(x) _Static_assert(x, "the SDK's layout")
    \\#define POWEROS_ALIGNOF(t) _Alignof(t)
    \\#endif
    \\
    \\/* exec and dos, as the layer (sdk/c/poweros) opened them for the program. */
    \\extern struct ExecBase *SysBase;
    \\extern struct DosBase *DOSBase;
    \\
    \\/* The function at `offset` (an LVO, negative) of a library's jump table. */
    \\#define POWEROS_VECTOR(base, offset) (*(void *const *)((const char *)(base) + (offset)))
    \\
;

const epilogue =
    \\
    \\#ifdef __cplusplus
    \\}
    \\}
    \\#endif
    \\
    \\#endif
    \\
;

/// The definitions, each after those it holds by value.
fn writeDefinitions(g: *Gen, out: *std.ArrayList(u8)) !void {
    var done: std.StringHashMapUnmanaged(void) = .empty;
    const Walk = struct {
        fn visit(gen: *Gen, o: *std.ArrayList(u8), seen: *std.StringHashMapUnmanaged(void), name: []const u8) !void {
            if ((try seen.getOrPut(gen.gpa, name)).found_existing) return;
            if (gen.value_deps.get(name)) |deps| {
                for (deps) |dep| try visit(gen, o, seen, dep);
            }
            if (gen.definitions.get(name)) |text| try o.appendSlice(gen.gpa, text);
        }
    };
    for (g.definitions.keys()) |name| try Walk.visit(g, out, &done, name);
}

pub fn main(init: std.process.Init) !void {
    @setEvalBranchQuota(100_000_000);
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const check = args.len == 4 and mem.eql(u8, args[1], "--check");
    if (args.len != 3 and !check) {
        std.debug.print("usage: cgen [--check] <sdk dir> <out file>\n", .{});
        std.process.exit(1);
    }
    const sdk_dir = args[args.len - 2];
    const out_file = args[args.len - 1];

    var g: Gen = .{ .gpa = arena, .sdk_dir = sdk_dir, .io = io };
    const libc_path = try std.fmt.allocPrint(arena, "{s}/tools/cgen/libc-names.txt", .{sdk_dir});
    const libc_names = try std.Io.Dir.cwd().readFileAlloc(io, libc_path, arena, .unlimited);
    var libc_lines = mem.tokenizeAny(u8, libc_names, "\r\n");
    while (libc_lines.next()) |line| {
        if (line[0] == '#') {
            try g.libc_macros.put(arena, line[1..], {});
            try g.libc.put(arena, line[1..], {});
        } else try g.libc.put(arena, line, {});
    }
    inline for (found.types) |T| {
        var parts = try folded(arena, try splitName(arena, @typeName(T)), false);
        if (parts.len > 1 and mem.eql(u8, parts[0], "sdk")) parts = parts[1..];
        try g.type_names.put(arena, try mem.join(arena, ".", parts), {});
    }
    inline for (found.types) |T| try registerType(&g, T);
    inline for (found.namespaces) |N| try registerNamespace(&g, N);
    try g.resolve();
    inline for (found.types) |T| try emitType(&g, T);
    inline for (found.namespaces) |N| try emitNamespace(&g, N);

    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, prologue);
    try out.appendSlice(arena, "\n/* --- The structs and unions, declared. --- */\n");
    try out.appendSlice(arena, g.forward.items);
    try out.appendSlice(arena, "\n/* --- Enums and packed structs: their integers. --- */\n");
    try out.appendSlice(arena, g.typedefs.items);
    try out.appendSlice(arena, "\n/* --- The structs and unions. --- */\n");
    try writeDefinitions(&g, &out);
    try out.appendSlice(arena, "\n/* --- Types under other names. --- */\n");
    try out.appendSlice(arena, g.aliases.items);
    try out.appendSlice(arena, "\n/* --- Constants. --- */\n");
    try out.appendSlice(arena, g.constants.items);
    try out.appendSlice(arena, "\n/* --- The libraries' calls. --- */\n");
    try out.appendSlice(arena, g.calls.items);
    try out.appendSlice(arena, epilogue);

    const cwd = std.Io.Dir.cwd();
    if (check) {
        const current = cwd.readFileAlloc(io, out_file, arena, .unlimited) catch "";
        if (!mem.eql(u8, current, out.items)) {
            std.debug.print("cgen: {s} is out of date with the SDK: run `zig build c-sys` in sdk/\n", .{out_file});
            std.process.exit(1);
        }
        return;
    }
    if (std.fs.path.dirname(out_file)) |dir| try cwd.createDirPath(io, dir);
    try cwd.writeFile(io, .{ .sub_path = out_file, .data = out.items });
    std.debug.print("cgen: {d} types, {d} namespaces, {d} bytes\n", .{ found.types.len, found.namespaces.len, out.items.len });
}
