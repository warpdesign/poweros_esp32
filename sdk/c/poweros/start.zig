// SPDX-License-Identifier: MIT
//! A C program's entry and its end.
//!
//! **The entry.** dos starts a program at `_program_entry(SysBase, args,
//! len)` on the command's stack. The entry keeps exec's base, opens
//! dos.library, makes the memory pool and the descriptor table, and makes
//! the argument line into what a C program's `main` is handed: argv - the
//! command's name, then the line's words, split as ReadArgs splits them
//! (`split`) - the environment, dos's variables (`env.zig`), and the auxiliary vector musl reads at its
//! start (`AT_PAGESZ`, `AT_RANDOM`). Then `main` runs on a stack of its
//! own (NewStackRun, or StackRun on a reservation where the machine has
//! a window: memory.zig's `reserveMainStack`), as big as the shell's `Stack` gives the command, or
//! `main_stack` if that is less - or what the program asks for, if more,
//! by defining `const size_t __poweros_stack_size` (Linux gives a
//! program's main thread 8 MiB, which a deep recursion counts on) - in the
//! main frame
//! (`__poweros_main_frame`), which calls musl's `__libc_start_main`: it
//! sets musl up, runs the constructors and `main`, and `exit` with what
//! `main` returns.
//!
//! **The end.** `exit` - from `main` returning, or called anywhere - runs
//! the atexit functions and the destructors and flushes stdio, as musl
//! does, then makes the exit_group call, which comes back to the main
//! frame (`__poweros_exit`) by putting the stack back where the frame left
//! it. There `mainEnded` closes the files the program left open and puts
//! the current directory back; the stack goes, and `finish` deletes the
//! pool with all the program still had, and closes dos. The exit code is
//! the command's return code, as it is: `exit(1)` is a return code of 1,
//! which a script's `If WARN` does not see.

const std = @import("std");
const sdk = @import("sdk");
const rt = @import("poweros.zig");
const files = @import("files.zig");
const paths = @import("paths.zig");
const exec = sdk.exec;
const dos = sdk.dos;
const ExecBase = sdk.interface.exec.ExecBase;

/// The stack `main` runs on, unless the shell gives the command more.
const main_stack: usize = 256 * 1024;

/// The program's own `main`, as musl calls it.
const MainFn = *const fn (c_int, [*]?[*:0]u8, [*]?[*:0]u8) callconv(.c) c_int;
extern fn main(c_int, [*]?[*:0]u8, [*]?[*:0]u8) c_int;
extern fn __libc_start_main(main: MainFn, argc: c_int, argv: [*]?[*:0]u8, init: ?*const anyopaque, fini: ?*const anyopaque, ldso: ?*const anyopaque) c_int;

/// Where the main frame left the stack pointer, for `__poweros_exit`.
export var __poweros_main_sp: usize = 0;

/// What `main` is started with: argc, and the vector musl reads argv, the
/// environment and the auxiliary vector from, one after the other.
var argc: c_int = 0;
var vector: [*]?[*:0]u8 = undefined;
/// AT_RANDOM's 16 bytes.
var random: [16]u8 = undefined;

/// Whether `main` was started: NewStackRun's -1 is its own only if not.
var main_ran = false;

// The auxiliary vector's keys (Linux's AT_*).
const AT_NULL = 0;
const AT_PAGESZ = 6;
const AT_HWCAP = 16;
const AT_HWCAP2 = 26;
const AT_RANDOM = 25;

/// dos's RETURN_FAIL: what the program returns when it cannot start.
const RETURN_FAIL: i32 = 20;

// The main frame: `__poweros_run_main`, then `__poweros_main_ended`, on
// the stack it is called on - NewStackRun's code. The callee-saved
// registers and the return address are kept in it, its frame record 80
// bytes up as AAPCS64 has it, and the stack pointer in
// `__poweros_main_sp`, for `__poweros_exit` to come back to from anywhere
// in `main`.
comptime {
    asm (
        \\    .section .text.__poweros_main_frame, "ax"
        \\    .global __poweros_main_frame
        \\    .type __poweros_main_frame, %function
        \\    .p2align 2
        \\__poweros_main_frame:
        \\    sub     sp, sp, #160
        \\    stp     x19, x20, [sp, #0]
        \\    stp     x21, x22, [sp, #16]
        \\    stp     x23, x24, [sp, #32]
        \\    stp     x25, x26, [sp, #48]
        \\    stp     x27, x28, [sp, #64]
        \\    stp     x29, x30, [sp, #80]
        \\    stp     d8, d9, [sp, #96]
        \\    stp     d10, d11, [sp, #112]
        \\    stp     d12, d13, [sp, #128]
        \\    stp     d14, d15, [sp, #144]
        \\    add     x29, sp, #80
        \\    adrp    x9, __poweros_main_sp
        \\    mov     x10, sp
        \\    str     x10, [x9, :lo12:__poweros_main_sp]
        \\    bl      __poweros_run_main
        \\.Lpoweros_main_end:
        \\    bl      __poweros_main_ended
        \\    ldp     d14, d15, [sp, #144]
        \\    ldp     d12, d13, [sp, #128]
        \\    ldp     d10, d11, [sp, #112]
        \\    ldp     d8, d9, [sp, #96]
        \\    ldp     x29, x30, [sp, #80]
        \\    ldp     x27, x28, [sp, #64]
        \\    ldp     x25, x26, [sp, #48]
        \\    ldp     x23, x24, [sp, #32]
        \\    ldp     x21, x22, [sp, #16]
        \\    ldp     x19, x20, [sp, #0]
        \\    add     sp, sp, #160
        \\    ret
        \\    .size __poweros_main_frame, . - __poweros_main_frame
        \\
        \\    .section .text.__poweros_exit, "ax"
        \\    .global __poweros_exit
        \\    .type __poweros_exit, %function
        \\    .p2align 2
        \\__poweros_exit:
        \\    adrp    x9, __poweros_main_sp
        \\    ldr     x10, [x9, :lo12:__poweros_main_sp]
        \\    mov     sp, x10
        \\    add     x29, sp, #80
        \\    b       .Lpoweros_main_end
        \\    .size __poweros_exit, . - __poweros_exit
    );
}

extern fn __poweros_main_frame(arg: ?*anyopaque) callconv(.c) i32;
/// Back to the main frame, the program ending with `code`: on the main
/// task only, from within `main`.
pub extern fn __poweros_exit(code: i32) callconv(.c) noreturn;

export fn _program_entry(sys: *ExecBase, args: ?[*]const u8, len: usize) callconv(.c) i32 {
    const code = start(sys, args, len);
    @import("signals.zig").endBreaks();
    @import("signals.zig").endTraps();
    finish();
    return code;
}

fn start(sys: *ExecBase, args: ?[*]const u8, len: usize) i32 {
    rt.sys = sys;
    rt.main_task = rt.me();
    @import("syscall.zig").noteStart();
    const lib = sys.OpenLibrary(dos.DOSNAME, 0) orelse return RETURN_FAIL;
    rt.dos = @ptrCast(lib);
    rt.SysBase = sys;
    rt.DOSBase = rt.dos;
    @import("syscall.zig").initTrace();
    if (!rt.initPool()) return RETURN_FAIL;
    @import("memory.zig").init();
    @import("futex.zig").init();
    if (!@import("thread.zig").init()) return RETURN_FAIL;
    if (!@import("process.zig").init()) return RETURN_FAIL;
    @import("sockets.zig").init();
    files.init();
    @import("signals.zig").initTraps();
    @import("signals.zig").initBreaks();
    const line: []const u8 = if (args) |a| a[0..len] else &.{};
    takeArgumentLine(line);
    if (!makeVector(line)) return RETURN_FAIL;
    const task = rt.main_task;
    const size = @min(@max(main_stack, __poweros_stack_size, task.sp_upper - task.sp_lower), std.math.maxInt(u32));
    // Where the machine has a window, a reservation (memory.zig): memory
    // only for what `main` touches. Else, or if there is none to have,
    // RAM, all of it.
    const memory = @import("memory.zig");
    const code = if (memory.reserveMainStack(size)) |lower| blk: {
        const c = sys.StackRun(&__poweros_main_frame, null, @ptrFromInt(lower), @intCast(std.mem.alignForward(usize, size, memory.page)));
        memory.releaseMainStack();
        break :blk c;
    } else sys.NewStackRun(&__poweros_main_frame, null, @intCast(size));
    if (main_ran) return code;
    // No memory for the stack: `main` on the command's own, then.
    return __poweros_main_frame(null);
}

/// `main`, through musl, in the main frame. musl's start ends in `exit`,
/// which comes back to the frame; it does not return here.
export fn __poweros_run_main() callconv(.c) i32 {
    main_ran = true;
    // The stack NewStackRun runs `main` on: the task's bounds while it does.
    const me = rt.me();
    main_lower = me.sp_lower;
    main_upper = me.sp_upper;
    return __libc_start_main(&main, argc, vector, null, null, null);
}

/// The main stack a program asks for: its own definition, or libc.a's 0
/// (sdk/c/musl/src/poweros/stack_size.c), which the linker takes only when
/// the program has none. (A weak symbol would not do: the code reaches it
/// relative to where it runs, and a program does not run at 0.)
extern const __poweros_stack_size: usize;

/// The main thread's stack, which musl's pthread_getattr_np asks for
/// (sdk/c/musl/src/thread/pthread_getattr_np.c): a Linux process's is
/// found from the auxiliary vector at its top, which this one's is not.
var main_lower: usize = 0;
var main_upper: usize = 0;

export fn __poweros_main_stack(lower: *usize, upper: *usize) callconv(.c) void {
    lower.* = main_lower;
    upper.* = main_upper;
}

/// The end of `main`, in the main frame, whether it returned or `exit`
/// came back here.
export fn __poweros_main_ended(code: i32) callconv(.c) i32 {
    @import("thread.zig").beginEnd();
    @import("process.zig").endAll();
    @import("sockets.zig").end();
    // Before the threads are ended: none of them may stay a waiter of
    // the AF_UNIX sockets', which other programs signal.
    @import("unix.zig").endProgram();
    @import("thread.zig").endAll();
    @import("window.zig").endAll();
    files.closeAll();
    @import("memory.zig").endAll();
    paths.restoreCurrentDir();
    return code;
}

/// The program's end, after the main frame: the pool with all the program
/// still had, and dos.
fn finish() void {
    rt.deletePool();
    @import("syscall.zig").closeLibraries();
    rt.sys.CloseLibrary(@ptrCast(@alignCast(rt.dos)));
}

/// The shell lends a command its argument line as the first bytes of its
/// input (RunCommand), for ReadArgs to read there. argv is made from the
/// line itself, so the line is taken off the input first: stdin starts
/// with what comes after it. Only when the input's read-ahead is that
/// line - a program started some other way has its input as it is.
fn takeArgumentLine(line: []const u8) void {
    if (line.len == 0) return;
    const input = rt.dos.Input() orelse return;
    const buf = input.buf orelse return;
    if (input.end < input.pos) return;
    const ahead = buf[input.pos..input.end];
    if (!std.mem.startsWith(u8, ahead, line)) return;
    var sink: [128]u8 = undefined;
    var left = line.len;
    while (left > 0) {
        const take = @min(left, sink.len);
        const got = rt.dos.Read(input, &sink, @intCast(take));
        if (got <= 0) break;
        left -= @intCast(got);
    }
}

/// The vector `main` is started from: argv, its null, the environment
/// (`env.zig`), its null, then the auxiliary vector's pairs. The words
/// are copied out of the line, their quotes and escapes taken out, into
/// one block of the pool, which lives as long as the program.
fn makeVector(line: []const u8) bool {
    var name: [256]u8 = undefined;
    const name_len: usize = if (rt.dos.GetProgramName(&name, name.len))
        std.mem.indexOfScalar(u8, &name, 0) orelse name.len - 1
    else
        0;
    const words = split(line, null);
    const environment = @import("env.zig").collect();
    const aux_words = 5 * 2;
    const slots = 1 + words + 1 + environment.len + 1 + aux_words;
    const text = name_len + 1 + line.len + words;
    const bytes = slots * @sizeOf(usize) + text;
    const block = rt.alloc(bytes) orelse return false;
    const vec: [*]?[*:0]u8 = @ptrCast(@alignCast(block));
    const strings = block + slots * @sizeOf(usize);
    @memcpy(strings[0..name_len], name[0..name_len]);
    strings[name_len] = 0;
    vec[0] = @ptrCast(strings);
    _ = split(line, .{ .vec = vec + 1, .text = strings + name_len + 1 });
    var at: usize = 1 + words;
    vec[at] = null; // argv's end
    at += 1;
    for (environment) |e| {
        vec[at] = e;
        at += 1;
    }
    vec[at] = null; // the environment's
    at += 1;
    seedRandom();
    const aux: [*]usize = @ptrCast(vec + at);
    aux[0..aux_words].* = .{
        AT_PAGESZ, 4096,
        AT_RANDOM, @intFromPtr(&random),
        AT_HWCAP,  hwcap(),
        AT_HWCAP2, 0,
        AT_NULL,   0,
    };
    argc = @intCast(1 + words);
    vector = vec;
    return true;
}

/// AT_HWCAP: what the cores have, in Linux's bits for AArch64, which a
/// program reads with getauxval to pick its code (libvpx, opus, OpenSSL,
/// zlib's CRC). FP and Advanced SIMD are every AArch64 core's; the rest is
/// what platform.resource says every core has and the system keeps across
/// a task switch (CpuFeature). Nought besides the two where it is not had.
fn hwcap() usize {
    const HWCAP_FP = 1 << 0;
    const HWCAP_ASIMD = 1 << 1;
    var bits: usize = HWCAP_FP | HWCAP_ASIMD;
    const pf = sdk.interface.platform;
    const base: *pf.PlatformBase = @ptrCast(rt.sys.OpenResource(pf.NAME) orelse return bits);
    const features = sdk.resources.platform;
    const map = [_]struct { u32, usize }{
        .{ features.CPUF_AES, 1 << 3 }, // HWCAP_AES
        .{ features.CPUF_CLMUL, 1 << 4 }, // HWCAP_PMULL
        .{ features.CPUF_SHA1, 1 << 5 }, // HWCAP_SHA1
        .{ features.CPUF_SHA256, 1 << 6 }, // HWCAP_SHA2
        .{ features.CPUF_CRC32, 1 << 7 }, // HWCAP_CRC32
        .{ features.CPUF_SHA512, 1 << 21 }, // HWCAP_SHA512
    };
    for (map) |m| {
        if (base.CpuFeature(m[0])) bits |= m[1];
    }
    return bits;
}

/// The AArch64 ABI's `__arm_sme_state`: whether the thread has SME (bit 63
/// of x0) and its TPIDR2 (x1). compiler-rt's builtins, built for bare
/// metal, leave it to the C runtime, and ask it as a program starts which
/// versions of a function built for many (target_clones) to take. No: no
/// core PowerOS runs on has SME, and its kernel keeps no SME state - so
/// both are nought, and the default versions are taken. Its convention
/// keeps every register but x0, x1, x16 and x17.
export fn __arm_sme_state() callconv(.naked) void {
    asm volatile (
        \\mov x0, xzr
        \\mov x1, xzr
        \\ret
    );
}

/// Where `split` puts the words: their pointers, and their bytes.
const Out = struct { vec: [*]?[*:0]u8, text: [*]u8 };

/// The line's words, as ReadArgs reads them: spaces, tabs and line ends
/// between them, a word in double quotes as one, its `*N` a line end, its
/// `*E` an escape and `*x` an `x`. How many; with `out`, each written
/// there, NUL-terminated.
fn split(line: []const u8, out: ?Out) usize {
    var count: usize = 0;
    var text: [*]u8 = if (out) |o| o.text else undefined;
    var at: usize = 0;
    while (at < line.len) {
        switch (line[at]) {
            ' ', '\t', '\n', '\r' => {
                at += 1;
                continue;
            },
            else => {},
        }
        const word = text;
        if (line[at] == '"') {
            at += 1;
            while (at < line.len and line[at] != '"') : (at += 1) {
                var c = line[at];
                if (c == '*' and at + 1 < line.len) {
                    at += 1;
                    c = switch (line[at]) {
                        'N', 'n' => '\n',
                        'E', 'e' => 0x1B,
                        else => |other| other,
                    };
                }
                if (out != null) {
                    text[0] = c;
                    text += 1;
                }
            }
            at += 1;
        } else {
            while (at < line.len) : (at += 1) {
                switch (line[at]) {
                    ' ', '\t', '\n', '\r' => break,
                    else => |c| if (out != null) {
                        text[0] = c;
                        text += 1;
                    },
                }
            }
        }
        if (out) |o| {
            text[0] = 0;
            text += 1;
            o.vec[count] = @ptrCast(word);
        }
        count += 1;
    }
    return count;
}

/// AT_RANDOM's bytes - the stack protector's canary, malloc's secret -
/// from the system counter: not secret from anyone who could read the
/// counter, but different every run.
fn seedRandom() void {
    var state = rt.counter().count ^ @intFromPtr(&random) ^ @intFromPtr(rt.main_task);
    for (0..2) |i| {
        // splitmix64
        state +%= 0x9E37_79B9_7F4A_7C15;
        var z = state;
        z = (z ^ (z >> 30)) *% 0xBF58_476D_1CE4_E5B9;
        z = (z ^ (z >> 27)) *% 0x94D0_49BB_1331_11EB;
        z ^= z >> 31;
        std.mem.writeInt(u64, random[i * 8 ..][0..8], z, .little);
    }
}
