// SPDX-License-Identifier: MPL-2.0
//! The programs written in C and C++ (sdk/c), compiled by clang with
//! sdk/c/bin/poweros-cc against musl and the PowerOS layer, and made into
//! load files by elf2seg, as a Zig program is.
//!
//! The layer (sdk/c/poweros) is Zig, built here as libpoweros.a for the
//! AArch64 boards; each program is linked with the one just built, so a
//! change to it is in the next `./zig build c`. `./zig build c-sysroot`
//! copies it into the sysroot too (toolchain/c-poweros/lib), for
//! poweros-cc used on its own - from make, CMake or by hand.
//!
//! The sysroot's musl, compiler-rt and C++ libraries come from
//! scripts/build-c-toolchain.sh, with Homebrew's clang and lld, so C is
//! asked for: `./zig build c` installs the load files in zig-out/bin/c/,
//! and `-Dc` puts the programs on the AArch64 disk images. One load file
//! serves both AArch64 disks, as a Rust program's does: the code is the
//! Raspberry Pi 4's Cortex-A72's, which the A76 boards run as it is.

const std = @import("std");
const poweros_sdk = @import("poweros_sdk");
const build_rust = @import("rust.zig");

/// One C or C++ program: its sources, and its path on the disk.
pub const Program = struct {
    name: []const u8,
    /// Where `sources` are: the repository's root, or a port's folder.
    dir: []const u8 = "",
    sources: []const []const u8,
    disk: []const u8,
    /// Compiled with poweros-c++ rather than poweros-cc.
    cxx: bool = false,
    flags: []const []const u8 = &.{},
};

/// The C programs of the SDK's own, on the disks.
pub const programs = [_]Program{
    .{ .name = "hello", .sources = &.{"sdk/c/examples/hello/hello.c"}, .disk = "c/test/CHello" },
    .{ .name = "ctest", .sources = &.{"sdk/c/examples/ctest/ctest.c"}, .disk = "c/test/CTest" },
    .{ .name = "spawn", .sources = &.{"sdk/c/examples/spawn/spawn.c"}, .disk = "c/test/CSpawn" },
    .{ .name = "net", .sources = &.{"sdk/c/examples/net/net.c"}, .disk = "c/test/CNet" },
    .{ .name = "cxxhello", .sources = &.{"sdk/c/examples/cxxhello/cxxhello.cpp"}, .disk = "c/test/CXXHello", .cxx = true, .flags = &.{"-std=c++23"} },
    .{ .name = "threads", .sources = &.{"sdk/c/examples/threads/threads.cpp"}, .disk = "c/test/CThreads", .cxx = true, .flags = &.{"-std=c++23"} },
};

/// Where scripts/fetch-c-ports.sh unpacks the ports' sources.
const ports_dir = "toolchain/c-src/ports";

/// Programs ported to PowerOS as their releases are, built from their own
/// sources when scripts/fetch-c-ports.sh fetched them.
pub const ports = [_]Program{
    .{
        .name = "lua",
        .dir = ports_dir ++ "/lua-5.5.1/src",
        .sources = &.{
            "lapi.c",    "lcode.c",    "lctype.c",   "ldebug.c", "ldo.c",     "ldump.c",   "lfunc.c",
            "lgc.c",     "llex.c",     "lmem.c",     "lobject.c", "lopcodes.c", "lparser.c", "lstate.c",
            "lstring.c", "ltable.c",   "ltm.c",      "lundump.c", "lvm.c",     "lzio.c",    "lauxlib.c",
            "lbaselib.c", "lcorolib.c", "ldblib.c",  "liolib.c", "lmathlib.c", "loadlib.c", "loslib.c",
            "lstrlib.c", "ltablib.c",  "lutf8lib.c", "linit.c",  "lua.c",
        },
        .flags = &.{ "-std=gnu99", "-DLUA_USE_POSIX", "-DLUA_COMPAT_5_4", "-Wno-string-plus-int" },
        .disk = "c/Lua",
    },
    .{
        .name = "sqlite3",
        .dir = ports_dir ++ "/sqlite-3540100",
        .sources = &.{ "sqlite3.c", "shell.c" },
        .flags = &.{ "-DSQLITE_THREADSAFE=1", "-DSQLITE_OMIT_LOAD_EXTENSION", "-DHAVE_USLEEP=1", "-DSQLITE_DQS=0", "-Wno-unused" },
        .disk = "c/SQLite3",
    },
};

/// The PowerOS layer, libpoweros.a.
pub fn addLayer(b: *std.Build, sdk_dep: *std.Build.Dependency, optimize: std.builtin.OptimizeMode) std.Build.LazyPath {
    const module = b.createModule(.{
        .root_source_file = b.path("sdk/c/poweros/poweros.zig"),
        .target = b.resolveTargetQuery(poweros_sdk.a64v80_target_query),
        .optimize = optimize,
        .single_threaded = true,
        .unwind_tables = .none,
        .code_model = .small,
        .pic = false,
        .omit_frame_pointer = false,
    });
    module.addImport("sdk", sdk_dep.module("sdk"));
    const lib = b.addLibrary(.{ .name = "poweros", .linkage = .static, .root_module = module });
    lib.bundle_compiler_rt = false;
    lib.link_function_sections = true;
    return lib.getEmittedBin();
}

/// The layer, the programs' load files, the `c` step that installs them
/// and the `c-sysroot` step.
pub fn addCPrograms(b: *std.Build, sdk_dep: *std.Build.Dependency, optimize: std.builtin.OptimizeMode) build_rust.Built {
    const layer = addLayer(b, sdk_dep, optimize);

    const sysroot_step = b.step("c-sysroot", "Build the PowerOS layer of C programs (sdk/c/poweros) and copy it into the sysroot, toolchain/c-poweros/lib/libpoweros.a, for poweros-cc used on its own");
    const copy = b.addUpdateSourceFiles();
    copy.addCopyFileToSource(layer, "toolchain/c-poweros/lib/libpoweros.a");
    sysroot_step.dependOn(&copy.step);

    const step = b.step("c", "Build the C and C++ programs (sdk/c, and the ports scripts/fetch-c-ports.sh fetched) and install their load files in zig-out/bin/c/ (needs the sysroot of scripts/build-c-toolchain.sh, and Homebrew's llvm and lld)");
    var all: std.ArrayList(Program) = .empty;
    all.appendSlice(b.allocator, &programs) catch @panic("OOM");
    for (ports) |port| {
        std.Io.Dir.cwd().access(b.graph.io, b.pathFromRoot(port.dir), .{}) catch {
            std.log.info("no {s} sources (scripts/fetch-c-ports.sh): the AArch64 disks have no {s}", .{ port.name, port.disk });
            continue;
        };
        all.append(b.allocator, port) catch @panic("OOM");
    }
    const entries = b.allocator.alloc(build_rust.Entry, all.items.len) catch @panic("OOM");
    for (all.items, entries) |program, *entry| {
        const elf = addProgram(b, program, layer, optimize);
        const convert = b.addRunArtifact(sdk_dep.artifact("elf2seg"));
        convert.addFileArg(elf);
        entry.* = .{ .disk = program.disk, .seg = convert.addOutputFileArg(b.fmt("{s}.seg", .{program.name})) };
        const name = std.fs.path.basename(program.disk);
        step.dependOn(&b.addInstallBinFile(entry.seg, b.fmt("c/{s}.seg", .{name})).step);
    }
    return .{ .entries = entries };
}

fn optimizeFlag(optimize: std.builtin.OptimizeMode) []const u8 {
    return switch (optimize) {
        .Debug => "-O0",
        .ReleaseSafe, .ReleaseFast => "-O2",
        .ReleaseSmall => "-Os",
    };
}

/// One program's ELF file: each source compiled on its own, with its
/// headers followed (a depfile), then linked.
fn addProgram(b: *std.Build, program: Program, layer: std.Build.LazyPath, optimize: std.builtin.OptimizeMode) std.Build.LazyPath {
    const driver = b.path(if (program.cxx) "sdk/c/bin/poweros-c++" else "sdk/c/bin/poweros-cc");
    const objects = b.allocator.alloc(std.Build.LazyPath, program.sources.len) catch @panic("OOM");
    for (program.sources, objects) |source, *object| {
        const cc = std.Build.Step.Run.create(b, b.fmt("compile {s}", .{source}));
        cc.addFileArg(driver);
        cc.addArgs(&.{ optimizeFlag(optimize), "-g", "-Wall", "-c" });
        cc.addArgs(program.flags);
        cc.addFileArg(b.path(if (program.dir.len == 0) source else b.pathJoin(&.{ program.dir, source })));
        cc.addArg("-o");
        object.* = cc.addOutputFileArg(b.fmt("{s}.o", .{std.fs.path.stem(source)}));
        cc.addArg("-MD");
        cc.addArg("-MF");
        _ = cc.addDepFileOutputArg(b.fmt("{s}.d", .{std.fs.path.stem(source)}));
    }
    const link = std.Build.Step.Run.create(b, b.fmt("link {s}", .{program.name}));
    link.addFileArg(driver);
    link.addPrefixedFileArg("--poweros-layer=", layer);
    for (objects) |object| link.addFileArg(object);
    link.addArg("-o");
    const elf = link.addOutputFileArg(program.name);
    // The sysroot's libraries, which the driver links: a new build of
    // them is a new link.
    for ([_][]const u8{ "libc.a", "libclang_rt.builtins.a" }) |lib| {
        link.addFileInput(b.path(b.fmt("toolchain/c-poweros/lib/{s}", .{lib})));
    }
    if (program.cxx) for ([_][]const u8{ "libc++.a", "libc++abi.a", "libunwind.a" }) |lib| {
        link.addFileInput(b.path(b.fmt("toolchain/c-poweros/lib/{s}", .{lib})));
    };
    link.addFileInput(b.path("sdk/c/program_c.ld"));
    return elf;
}
