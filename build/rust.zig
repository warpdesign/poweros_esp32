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

/// The load files, in `programs`' order.
pub const Built = struct {
    segs: [programs.len]std.Build.LazyPath,
};

/// cargo's build of the workspace and elf2seg's load file of each
/// program, with the `rust` step that installs them.
pub fn addRustPrograms(b: *std.Build, sdk_dep: *std.Build.Dependency) Built {
    const cargo = b.addSystemCommand(&.{ "cargo", "build", "--release", "--locked" });
    // cargo takes .cargo/config.toml - the target, the CPU and the
    // linker's script - from the directory it runs in.
    cargo.setCwd(b.path("sdk/rust"));
    // A RUSTFLAGS from the shell would stand in for the config's flags,
    // and the program would be built for the host's idea of a target.
    cargo.removeEnvironmentVariable("RUSTFLAGS");
    cargo.removeEnvironmentVariable("CARGO_BUILD_RUSTFLAGS");
    cargo.has_side_effects = true;

    const step = b.step("rust", "Build the Rust programs (sdk/rust) and install their load files in zig-out/bin/rust/ (needs cargo and rustup's aarch64-unknown-none)");
    var built: Built = undefined;
    for (programs, 0..) |program, i| {
        const convert = b.addRunArtifact(sdk_dep.artifact("elf2seg"));
        convert.step.dependOn(&cargo.step);
        convert.addFileArg(b.path(b.fmt("sdk/rust/target/aarch64-unknown-none/release/{s}", .{program.bin})));
        built.segs[i] = convert.addOutputFileArg(b.fmt("{s}.seg", .{program.bin}));
        const name = std.fs.path.basename(program.disk);
        step.dependOn(&b.addInstallBinFile(built.segs[i], b.fmt("rust/{s}.seg", .{name})).step);
    }
    return built;
}
