// SPDX-License-Identifier: MPL-2.0
//! The programs written in Rust (sdk/rust), built by cargo for the
//! AArch64 boards and made into load files by elf2seg, as a Zig program
//! is.
//!
//! cargo builds the workspace in `sdk/rust/target`, the same place a
//! `cargo build --release` there would, so that the two share what was
//! built and cargo's own dependency tracking decides what to build again.
//! zig cannot know the Rust sources, so the cargo step runs every time;
//! when nothing changed it is cargo's no-op, and elf2seg and the disk
//! images that follow see the same ELF file and stay cached.
//!
//! One load file serves both AArch64 disks: the code is built for the
//! Raspberry Pi 4's Cortex-A72 (sdk/rust/.cargo/config.toml), which the
//! A76 boards run as it is.
//!
//! Building Rust needs `cargo` and the `aarch64-unknown-none` target
//! (`rustup target add aarch64-unknown-none`), so it is asked for:
//! `./zig build rust` installs the load files in zig-out/bin/rust/, and
//! `-Drust` puts the programs on the AArch64 disk images.

const std = @import("std");
const build_boards = @import("boards.zig");

const Chip = build_boards.Chip;

/// One Rust program: its binary in the workspace, and its path on the
/// disk.
pub const Program = struct {
    bin: []const u8,
    disk: []const u8,
};

/// Every Rust program on the disks, as `cargo build` makes them
/// (sdk/rust/Cargo.toml's members).
pub const programs = [_]Program{
    .{ .bin = "hello", .disk = "c/test/RustHello" },
    .{ .bin = "panic", .disk = "c/test/RustPanic" },
    .{ .bin = "heap", .disk = "c/test/RustHeap" },
    .{ .bin = "window", .disk = "c/test/RustWindow" },
    .{ .bin = "files", .disk = "c/test/RustFiles" },
    .{ .bin = "tasks", .disk = "c/test/RustTasks" },
    .{ .bin = "draw", .disk = "c/test/RustDraw" },
};

/// The chips whose disks take them.
pub fn builtFor(chip: Chip) bool {
    return chip == .a64psci or chip == .a64v80;
}

/// The std programs (sdk/rust/std/Cargo.toml's members), built with the
/// `poweros` toolchain.
pub const std_programs = [_]Program{
    .{ .bin = "hello-std", .disk = "c/test/RustStd" },
    .{ .bin = "threads-std", .disk = "c/test/RustThreads" },
    .{ .bin = "stress-std", .disk = "c/test/RustStress" },
    .{ .bin = "files-std", .disk = "c/test/RustStdFiles" },
    .{ .bin = "command-std", .disk = "c/test/RustCommand" },
    .{ .bin = "env-std", .disk = "c/test/RustEnv" },
    .{ .bin = "net-std", .disk = "c/test/RustNet" },
    .{ .bin = "crates-std", .disk = "c/test/RustCrates" },
    .{ .bin = "https-std", .disk = "c/test/RustHttps" },
    .{ .bin = "tokio-std", .disk = "c/test/RustTokio" },
};

/// A program's load file, and its place on the disk.
pub const Entry = struct {
    disk: []const u8,
    seg: std.Build.LazyPath,
    /// Only on QEMU's virt machines' system disk, the SSD (mkfs's
    /// `--gpt-file`): too large for the disk a board's loader puts in RAM
    /// beside the system that disk shares its files with.
    ssd_only: bool = false,
};

/// The load files of one workspace, or of both.
pub const Built = struct {
    entries: []const Entry,

    /// Both lists in one; either may be none.
    pub fn join(b: *std.Build, one: ?Built, other: ?Built) ?Built {
        const first = one orelse return other;
        const second = other orelse return first;
        return .{ .entries = std.mem.concat(b.allocator, Entry, &.{ first.entries, second.entries }) catch @panic("OOM") };
    }
};

/// A cargo workspace of programs: where it is, the folder under its
/// target/ its ELF files land in, and the step that installs them.
const Workspace = struct {
    dir: []const u8,
    target: []const u8,
    programs: []const Program,
    step: []const u8,
    description: []const u8,
};

/// cargo's build of the no_std workspace and elf2seg's load file of each
/// program, with the `rust` step that installs them.
pub fn addRustPrograms(b: *std.Build, sdk_dep: *std.Build.Dependency) Built {
    return addWorkspace(b, sdk_dep, .{
        .dir = "sdk/rust",
        .target = "aarch64-unknown-none",
        .programs = &programs,
        .step = "rust",
        .description = "Build the Rust programs (sdk/rust) and install their load files in zig-out/bin/rust/ (needs cargo and rustup's aarch64-unknown-none)",
    });
}

/// The same for the std workspace, with the `rust-std` step. It needs the
/// `poweros` toolchain, which scripts/fetch-rust-std.sh makes; the
/// workspace's rust-toolchain.toml names it.
pub fn addRustStdPrograms(b: *std.Build, sdk_dep: *std.Build.Dependency) Built {
    return addWorkspace(b, sdk_dep, .{
        .dir = "sdk/rust/std",
        .target = "aarch64-unknown-poweros",
        .programs = &std_programs,
        .step = "rust-std",
        .description = "Build the Rust programs written with std (sdk/rust/std) and install their load files in zig-out/bin/rust/ (needs the poweros toolchain: scripts/fetch-rust-std.sh)",
    });
}

fn addWorkspace(b: *std.Build, sdk_dep: *std.Build.Dependency, ws: Workspace) Built {
    const cargo = b.addSystemCommand(&.{ "cargo", "build", "--release", "--locked" });
    // cargo takes .cargo/config.toml - the target, the CPU and the
    // linker's script - and rust-toolchain.toml from the directory it
    // runs in.
    cargo.setCwd(b.path(ws.dir));
    // A RUSTFLAGS from the shell would stand in for the config's flags,
    // and the program would be built for the host's idea of a target; a
    // RUSTUP_TOOLCHAIN for the workspace's toolchain.
    cargo.removeEnvironmentVariable("RUSTFLAGS");
    cargo.removeEnvironmentVariable("CARGO_BUILD_RUSTFLAGS");
    cargo.removeEnvironmentVariable("RUSTUP_TOOLCHAIN");
    cargo.has_side_effects = true;

    const step = b.step(ws.step, ws.description);
    const entries = b.allocator.alloc(Entry, ws.programs.len) catch @panic("OOM");
    for (ws.programs, entries) |program, *entry| {
        const convert = b.addRunArtifact(sdk_dep.artifact("elf2seg"));
        convert.step.dependOn(&cargo.step);
        convert.addFileArg(b.path(b.fmt("{s}/target/{s}/release/{s}", .{ ws.dir, ws.target, program.bin })));
        entry.* = .{ .disk = program.disk, .seg = convert.addOutputFileArg(b.fmt("{s}.seg", .{program.bin})) };
        const name = std.fs.path.basename(program.disk);
        step.dependOn(&b.addInstallBinFile(entry.seg, b.fmt("rust/{s}.seg", .{name})).step);
    }
    return .{ .entries = entries };
}
