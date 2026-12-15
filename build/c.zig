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
    .{ .name = "unix", .sources = &.{"sdk/c/examples/unix/unix.c"}, .disk = "c/test/CUnix" },
    .{ .name = "stack", .sources = &.{"sdk/c/examples/stack/stack.c"}, .disk = "c/test/CStack" },
    .{ .name = "vm", .sources = &.{"sdk/c/examples/vm/vm.c"}, .disk = "c/test/CVm" },
    .{ .name = "sig", .sources = &.{"sdk/c/examples/sig/sig.c"}, .disk = "c/test/CSig" },
    .{ .name = "window", .sources = &.{"sdk/c/examples/window/window.c"}, .disk = "c/test/CWindow" },
    .{ .name = "toolbar", .sources = &.{"sdk/c/examples/toolbar/toolbar.c"}, .disk = "c/test/CToolbar" },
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

/// Where scripts/build-c-ports.sh installs what it builds.
const built_dir = "toolchain/c-ports";

/// A program of a port built with its own build system
/// (scripts/build-c-ports.sh): its ELF file, made a load file here.
pub const Built = struct {
    name: []const u8,
    elf: []const u8,
    disk: []const u8,
    /// Only on the virt machines' SSD (build/rust.zig's `Entry.ssd_only`).
    ssd_only: bool = false,
};

/// The programs scripts/build-c-ports.sh builds, and those of
/// sdk/c/rust/build.sh and scripts/build-ladybird.sh, on the disks when
/// they have been built.
pub const built = [_]Built{
    .{ .name = "curl", .elf = built_dir ++ "/bin/curl", .disk = "c/net/curl" },
    .{ .name = "openssl", .elf = built_dir ++ "/bin/openssl", .disk = "c/net/openssl" },
    .{ .name = "brotli", .elf = built_dir ++ "/bin/brotli", .disk = "c/brotli" },
    .{ .name = "zstd", .elf = built_dir ++ "/bin/zstd", .disk = "c/zstd" },
    // Rust's std on musl and the layer (sdk/c/rust/build.sh crust).
    .{ .name = "crust", .elf = "sdk/c/rust/crust/target/aarch64-poweros-linux-musl/release/crust", .disk = "c/test/CRust" },
    // Ladybird's (scripts/build-ladybird.sh).
    // Ladybird's JavaScript shell, 43 MB: on the virt machines' SSD alone,
    // since with it the files are more than the boards' RAM disk holds.
    .{ .name = "js", .elf = "toolchain/c-ladybird/bin/js", .disk = "c/js", .ssd_only = true },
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

    const step = b.step("c", "Build the C and C++ programs (sdk/c, the ports scripts/fetch-c-ports.sh fetched and those scripts/build-c-ports.sh built) and install their load files in zig-out/bin/c/ (needs the sysroot of scripts/build-c-toolchain.sh, and Homebrew's llvm and lld)");
    var all: std.ArrayList(Program) = .empty;
    all.appendSlice(b.allocator, &programs) catch @panic("OOM");
    for (ports) |port| {
        std.Io.Dir.cwd().access(b.graph.io, b.pathFromRoot(port.dir), .{}) catch {
            std.log.info("no {s} sources (scripts/fetch-c-ports.sh): the AArch64 disks have no {s}", .{ port.name, port.disk });
            continue;
        };
        all.append(b.allocator, port) catch @panic("OOM");
    }
    var entries: std.ArrayList(build_rust.Entry) = .empty;
    for (all.items) |program| {
        const elf = addProgram(b, program, layer, optimize);
        entries.append(b.allocator, loadFile(b, sdk_dep, step, program.name, elf, program.disk)) catch @panic("OOM");
    }
    for (built) |program| {
        std.Io.Dir.cwd().access(b.graph.io, b.pathFromRoot(program.elf), .{}) catch {
            std.log.info("no {s} (scripts/build-c-ports.sh): the AArch64 disks have no {s}", .{ program.elf, program.disk });
            continue;
        };
        var entry = loadFile(b, sdk_dep, step, program.name, b.path(program.elf), program.disk);
        entry.ssd_only = program.ssd_only;
        entries.append(b.allocator, entry) catch @panic("OOM");
    }
    return .{ .entries = entries.items };
}

/// `elf` made a load file, installed in zig-out/bin/c/ by `step`, as the
/// disk's `disk`.
fn loadFile(b: *std.Build, sdk_dep: *std.Build.Dependency, step: *std.Build.Step, name: []const u8, elf: std.Build.LazyPath, disk: []const u8) build_rust.Entry {
    const convert = b.addRunArtifact(sdk_dep.artifact("elf2seg"));
    // A C program's code shared by its running copies: its data is in
    // exec's reservations then, where its heap is already.
    convert.addArg("--share");
    convert.addFileArg(elf);
    const seg = convert.addOutputFileArg(b.fmt("{s}.seg", .{name}));
    step.dependOn(&b.addInstallBinFile(seg, b.fmt("c/{s}.seg", .{std.fs.path.basename(disk)})).step);
    return .{ .disk = disk, .seg = seg };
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
