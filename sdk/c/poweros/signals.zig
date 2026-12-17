// SPDX-License-Identifier: MIT
//! Signals, as far as a program sends them to itself: raise, abort, kill
//! of its own pid. The handlers sigaction sets are kept, and a signal is
//! handled as it is sent - or, while it is blocked, as soon as
//! sigprocmask unblocks it, as musl's raise and abort count on.
//!
//! A signal whose action is the default ends the program, as the kernel
//! would - without atexit's functions or stdio's flush, which `exit` would
//! have - and the command returns 128 and the signal's number; the ones
//! whose default is to be ignored (SIGCHLD, SIGCONT, SIGURG, SIGWINCH, and
//! the stops) are.
//!
//! **The CPU's exceptions** in the program's own code are its signals, as
//! Linux's kernel makes them: a data or instruction abort SIGSEGV (or
//! SIGBUS, misaligned or an external abort), an undefined instruction
//! SIGILL, a floating-point trap SIGFPE, a `brk` (__builtin_trap) SIGTRAP
//! - which the kernel offers the trap code before the ROM debugger. The
//! layer is each of its tasks' trap code (SetTrapCode); in the exception
//! it keeps the kernel's frame in the task's slot and sends the task on,
//! from right below that frame, to make a siginfo_t and a ucontext_t of it
//! on its stack and run the handler - with sigreturn's way back: the
//! kernel resumes the registers the context has when the handler returns,
//! so a handler may move the program on. Without a handler (or with the
//! signal blocked or ignored, which would only fault again) the program
//! ends with the signal, and the system log says where. A fault in the
//! system's code - exec's, a library's - or on a stack with no room left
//! is the Guru it was.
//!
//! **A signal from elsewhere** - another program's kill, Ctrl-C typed at
//! the shell - comes as one of the main task's break signals: Ctrl-C is
//! SIGINT, Ctrl-D SIGTERM and Ctrl-F SIGKILL (process.zig's kill sends
//! them so). The main task's exception code takes them wherever it is
//! (`onBreak`): SIGKILL, or a signal whose action is the default, ends
//! the program as a thread's exit would - at the main task's next call
//! into the layer, or at once if it waits there - with 128 and the
//! signal's number; one that is ignored is; one with a handler is
//! delivered at the main task's next call into the layer
//! (`deliverFromElsewhere`), or when it is unblocked. A program busy in
//! its own code that makes no call at all does not end until it does.
//!
//! Not yet had: signals to other threads, and sigaltstack's stacks.

const std = @import("std");
const rt = @import("poweros.zig");
const errno = @import("errno.zig");
const start = @import("start.zig");
const E = errno.E;

const nsig = 64;

/// Linux's struct sigaction, as musl hands it (ksigaction.h).
pub const KSigaction = extern struct {
    handler: usize,
    flags: u64,
    restorer: usize,
    mask: u64,
};

const SIG_DFL = 0;
const SIG_IGN = 1;
const SA_SIGINFO = 4;
const SA_NODEFER = 0x40000000;
const SA_RESETHAND = 0x80000000;

const SIGKILL = 9;
const SIGABRT = 6;
const SIGSTOP = 19;

var actions: [nsig + 1]KSigaction = @splat(.{ .handler = SIG_DFL, .flags = 0, .restorer = 0, .mask = 0 });
var blocked: u64 = 0;
var pending: u64 = 0;

fn bit(sig: usize) u64 {
    return @as(u64, 1) << @intCast(sig - 1);
}

pub fn sigaction(sig: usize, act: ?*const KSigaction, old: ?*KSigaction) isize {
    if (sig < 1 or sig > nsig) return -E.INVAL;
    if (old) |o| o.* = actions[sig];
    if (act) |a| {
        if (sig == SIGKILL or sig == SIGSTOP) return -E.INVAL;
        actions[sig] = a.*;
    }
    return 0;
}

/// rt_sigprocmask(how, set, old): the sets as addresses, read and written
/// a byte at a time - a set need not be aligned - and EFAULT for one where
/// nothing is, before `how` is looked at, as Linux copies the set first.
/// libunwind counts on that order: it asks whether an address can be read
/// with an invalid `how` and the address as the set (isReadableAddr).
pub fn sigprocmask(how: usize, set_at: usize, old_at: usize) isize {
    var set: u64 = 0;
    if (set_at != 0) {
        if (!@import("memory.zig").readable(set_at, 8)) return -E.FAULT;
        set = std.mem.readInt(u64, @as(*const [8]u8, @ptrFromInt(set_at)), .little);
    }
    if (old_at != 0) {
        if (!@import("memory.zig").readable(old_at, 8)) return -E.FAULT;
        std.mem.writeInt(u64, @as(*[8]u8, @ptrFromInt(old_at)), blocked, .little);
    }
    if (set_at != 0) {
        const never = bit(SIGKILL) | bit(SIGSTOP);
        switch (how) {
            0 => blocked |= set & ~never, // SIG_BLOCK
            1 => blocked &= ~set, // SIG_UNBLOCK
            2 => blocked = set & ~never, // SIG_SETMASK
            else => return -E.INVAL,
        }
        deliverPending();
    }
    return 0;
}

pub fn pendingSet(set: *u64) isize {
    set.* = pending;
    return 0;
}

/// `sig` sent to the program itself.
pub fn raise(sig: usize) isize {
    if (sig == 0) return 0;
    if (sig < 1 or sig > nsig) return -E.INVAL;
    pending |= bit(sig);
    deliverPending();
    return 0;
}

// --- Signals from elsewhere --------------------------------------------------

const SIGINT = 2;
const SIGTERM = 15;

/// The break signals each signal from elsewhere comes as.
pub const BREAK_SIGINT = exec.SIGBREAKF_CTRL_C;
pub const BREAK_SIGTERM = exec.SIGBREAKF_CTRL_D;
pub const BREAK_SIGKILL = exec.SIGBREAKF_CTRL_F;
/// No signal: Ctrl-E (`Break <task> E`) has the program write what its
/// memory is to the system log (memory.zig's report), with CMEM set.
const BREAK_REPORT = exec.SIGBREAKF_CTRL_E;
const breaks = BREAK_SIGINT | BREAK_SIGTERM | BREAK_SIGKILL | BREAK_REPORT;
/// Ctrl-E came: the report written at the next call of any thread's.
var report_wanted = false;

/// The signals with handlers that came from elsewhere and are still to be
/// delivered, set by `onBreak`.
var from_elsewhere: u64 = 0;

var old_except: ?exec.ExceptFn = null;
var old_except_data: ?*anyopaque = null;
var old_except_set: u32 = 0;
var breaks_taken = false;

/// The program's start: the main task's break signals its exception's,
/// any already there dropped - they were sent to whatever ran before.
pub fn initBreaks() void {
    const me = rt.me();
    _ = rt.sys.SetSignal(0, breaks);
    old_except = me.except_code;
    old_except_data = me.except_data;
    me.except_data = null;
    me.except_code = &onBreak;
    old_except_set = rt.sys.SetExcept(breaks, breaks);
    breaks_taken = true;
}

/// The program's end: the task's exception as it was, before the code
/// `onBreak` is in goes.
pub fn endBreaks() void {
    if (!breaks_taken) return;
    breaks_taken = false;
    const me = rt.me();
    _ = rt.sys.SetExcept(old_except_set & breaks, breaks);
    me.except_code = old_except;
    me.except_data = old_except_data;
}

/// The main task's exception code: a signal from elsewhere arrived. It
/// runs wherever the task was, so it only marks what is to happen.
fn onBreak(signals: u32, data: ?*anyopaque) callconv(.c) u32 {
    _ = data;
    if (signals & BREAK_SIGKILL != 0) @import("thread.zig").askExit(128 + 9);
    if (signals & BREAK_REPORT != 0) @atomicStore(bool, &report_wanted, true, .release);
    inline for (.{ .{ BREAK_SIGINT, SIGINT }, .{ BREAK_SIGTERM, SIGTERM } }) |pair| {
        if (signals & pair[0] != 0) switch (actions[pair[1]].handler) {
            SIG_IGN => {},
            SIG_DFL => @import("thread.zig").askExit(128 + pair[1]),
            else => _ = @atomicRmw(u64, &from_elsewhere, .Or, bit(pair[1]), .acq_rel),
        };
    }
    return breaks;
}

/// The signals with handlers that came from elsewhere, delivered on the
/// main task at its call into the layer.
pub fn deliverFromElsewhere() void {
    // By whichever of its threads calls first: the main task may be
    // waiting for a while (an event loop's poll).
    if (@atomicLoad(bool, &report_wanted, .acquire) and @cmpxchgStrong(bool, &report_wanted, true, false, .acq_rel, .acquire) == null)
        @import("memory.zig").report();
    if (@atomicLoad(u64, &from_elsewhere, .acquire) == 0 or rt.me() != rt.main_task) return;
    pending |= @atomicRmw(u64, &from_elsewhere, .Xchg, 0, .acq_rel);
    deliverPending();
}

fn deliverPending() void {
    while (pending & ~blocked != 0) {
        const sig: usize = @as(usize, @ctz(pending & ~blocked)) + 1;
        pending &= ~bit(sig);
        deliver(sig);
    }
}

/// Linux's siginfo_t, as much of it as a handler of a signal sent by
/// tkill is told: the number, and SI_TKILL.
const Siginfo = extern struct {
    signo: i32,
    errno: i32 = 0,
    code: i32 = -6,
    pad: [128 - 12]u8 = @splat(0),
};

fn deliver(sig: usize) void {
    const action = actions[sig];
    switch (action.handler) {
        SIG_IGN => return,
        SIG_DFL => return defaultAction(sig),
        else => {},
    }
    if (action.flags & SA_RESETHAND != 0) actions[sig].handler = SIG_DFL;
    const was = blocked;
    blocked |= action.mask;
    if (action.flags & SA_NODEFER == 0) blocked |= bit(sig);
    if (action.flags & SA_SIGINFO != 0) {
        var info: Siginfo = .{ .signo = @intCast(sig) };
        // A ucontext of zeros: nothing interrupted, nothing to see.
        var context: [1024]u8 align(16) = @splat(0);
        const handler: *const fn (c_int, *Siginfo, *anyopaque) callconv(.c) void = @ptrFromInt(action.handler);
        handler(@intCast(sig), &info, &context);
    } else {
        const handler: *const fn (c_int) callconv(.c) void = @ptrFromInt(action.handler);
        handler(@intCast(sig));
    }
    blocked = was;
}

fn defaultAction(sig: usize) void {
    switch (sig) {
        17, 18, 23, 28, 19, 20, 21, 22 => return, // CHLD CONT URG WINCH, the stops
        else => {},
    }
    const name: []const u8 = switch (sig) {
        SIGABRT => "Aborted\n",
        SIGSEGV => "Segmentation fault\n",
        SIGBUS => "Bus error\n",
        SIGILL => "Illegal instruction\n",
        SIGTRAP => "Trace/breakpoint trap\n",
        SIGFPE => "Floating point exception\n",
        else => "Killed by a signal\n",
    };
    if (rt.dos.ErrorOutput() orelse rt.dos.Output()) |out| _ = rt.dos.Write(out, name.ptr, @intCast(name.len));
    // On a thread, the program ends as on Linux - its main task asked to,
    // the thread gone - not the machine.
    if (rt.me() != rt.main_task) @import("thread.zig").exitElsewhere(@intCast(128 + sig));
    start.__poweros_exit(@intCast(128 + sig));
}

/// The return from a handler: handlers are called, so return as calls do.
export fn __poweros_sigreturn() callconv(.c) noreturn {
    rt.sys.AlertAt(@import("sdk").exec.alerts.AT_DeadEnd | @import("sdk").exec.alerts.AN_ProgramPanic, @intFromPtr(&__poweros_sigreturn), "a C program's signal handler returned through sigreturn");
    unreachable;
}

// --- The CPU's exceptions: SIGSEGV, SIGBUS, SIGILL, SIGFPE --------------------

const sdk = @import("sdk");
const exec = sdk.exec;

const SIGILL = 4;
const SIGTRAP = 5;
const SIGBUS = 7;
const SIGFPE = 8;
const SIGSEGV = 11;

/// The kernel's saved state of the interrupted code (a64psci's trap.zig
/// `Frame`, which start.S lays out): x0 to x30 and the stack pointer, the
/// exception's registers, the FPU's.
const Frame = extern struct {
    x: [32]u64,
    elr: u64,
    spsr: u64,
    esr: u64,
    far: u64,
    fpcr: u64,
    fpsr: u64,
    q: [32]u128 align(16),
};

comptime {
    std.debug.assert(@sizeOf(Frame) == 816);
}

/// Linux's siginfo_t for a fault: the number, the code, and the address.
const FaultInfo = extern struct {
    signo: i32,
    errno: i32 = 0,
    code: i32,
    pad0: i32 = 0,
    addr: u64,
    pad: [128 - 24]u8 = @splat(0),
};

/// Linux's struct sigcontext (musl's mcontext_t) on AArch64.
const Mcontext = extern struct {
    fault_address: u64,
    regs: [31]u64,
    sp: u64,
    pc: u64,
    pstate: u64,
    reserved: [4096]u8 align(16),
};

/// Linux's ucontext_t on AArch64: the mask is the kernel's 8 bytes in
/// glibc's and musl's 128.
const Ucontext = extern struct {
    flags: u64 = 0,
    link: u64 = 0,
    ss_sp: u64 = 0,
    ss_flags: i32 = 2, // SS_DISABLE: no alternate stack
    ss_pad: i32 = 0,
    ss_size: u64 = 0,
    sigmask: u64,
    sigmask_rest: [120]u8 = @splat(0),
    mcontext: Mcontext,
};

comptime {
    std.debug.assert(@sizeOf(FaultInfo) == 128);
    std.debug.assert(@offsetOf(Mcontext, "reserved") == 288);
    std.debug.assert(@offsetOf(Ucontext, "mcontext") == 176);
}

/// The records of `Mcontext.reserved` a handler may read: the FPU's
/// registers, and the syndrome, as Linux has them; a zero header ends them.
const FPSIMD_MAGIC: u32 = 0x46508001;
const ESR_MAGIC: u32 = 0x45535201;
const FpsimdContext = extern struct {
    magic: u32 = FPSIMD_MAGIC,
    size: u32 = @sizeOf(FpsimdContext),
    fpsr: u32,
    fpcr: u32,
    vregs: [32]u128 align(16),
};
const EsrContext = extern struct {
    magic: u32 = ESR_MAGIC,
    size: u32 = @sizeOf(EsrContext),
    esr: u64,
};

comptime {
    std.debug.assert(@sizeOf(FpsimdContext) == 528);
}

/// What the handler is handed, on the stack of the task that faulted.
const SigFrame = extern struct {
    info: FaultInfo,
    uc: Ucontext align(16),
};

/// What the trap code keeps of a fault for the task to make its SigFrame
/// of: each task's own, its trap data. The exception runs on the task's
/// stack, right below the kernel's frame, so nothing is put there until
/// the task runs again - it would be written over the kernel's own frames.
pub const FaultSlot = struct {
    frame: Frame,
    sig: usize,
    code: i32,
};

/// The main task's; a thread's is in its process's entry (thread.zig).
var main_slot: FaultSlot = undefined;

/// A handler's room below its frame, at the least: a fault with less than
/// this left of its stack is the Guru it was - the stack has run out.
const room = 16 * 1024 + @sizeOf(SigFrame);

/// The program's code: its code segments, where they run. A fault
/// elsewhere - in exec's code, in a library's - is the system's, and its
/// Guru stays; one in the program's own code (musl and the layer among
/// it) is the program's signal.
var code_ranges: [8][2]usize = undefined;
var n_code_ranges: usize = 0;
/// The program's name, for a fault's line: a thread has no command of its
/// own to ask.
var program_name: [32]u8 = @splat(0);

fn inProgram(pc: usize) bool {
    if (n_code_ranges == 0) return true; // no segments known: Linux's way
    for (code_ranges[0..n_code_ranges]) |r| {
        if (pc >= r[0] and pc < r[1]) return true;
    }
    return false;
}

/// Where the program's first code segment runs (0 when none is known).
pub fn codeBase() usize {
    return if (n_code_ranges == 0) 0 else code_ranges[0][0];
}

var old_trap: ?exec.TrapFn = null;
var old_trap_data: ?*anyopaque = null;

/// The program's start: its code found, and its main task's exceptions
/// taken (`endTraps` gives the task's own back).
pub fn initTraps() void {
    if (rt.dos.Cli()) |cli| {
        var at: ?*sdk.dos.SegList = @ptrCast(@alignCast(cli.module));
        while (at) |s| : (at = s.next) {
            if (s.kind != .code or n_code_ranges == code_ranges.len) continue;
            const start_at = @intFromPtr(s.run_address orelse s.data orelse continue);
            code_ranges[n_code_ranges] = .{ start_at, start_at + s.mem_size };
            n_code_ranges += 1;
        }
    }
    var program: [256]u8 = undefined;
    if (rt.dos.GetProgramName(&program, program.len)) {
        const name = std.mem.span(rt.dos.FilePart(@ptrCast(&program)));
        const n = @min(name.len, program_name.len - 1);
        @memcpy(program_name[0..n], name[0..n]);
    }
    const me = rt.me();
    old_trap_data = me.trap_data;
    old_trap = rt.sys.SetTrapCode(&onTrap, &main_slot);
}

pub fn endTraps() void {
    _ = rt.sys.SetTrapCode(old_trap, old_trap_data);
}

/// A thread's start: its exceptions taken, kept in `slot` - which lasts
/// as long as the thread.
pub fn takeTraps(slot: *FaultSlot) void {
    _ = rt.sys.SetTrapCode(&onTrap, slot);
}

/// The trap code, in the exception: the signal the exception is, the
/// fault kept in the task's slot, and the task sent to `faultEntry`, on
/// its stack from right below the kernel's frame. It does not wait or
/// lock - it runs where no task does - nor writes the stack.
fn onTrap(info: *exec.TrapInfo, data: ?*anyopaque) callconv(.c) i32 {
    const slot: *FaultSlot = @ptrCast(@alignCast(data orelse return 0));
    const frame: *Frame = @ptrCast(@alignCast(info.frame orelse return 0));
    const class = (frame.esr >> 26) & 0x3f;
    const status = frame.esr & 0x3f;
    var code: i32 = 1;
    const sig: usize = switch (class) {
        // Data and instruction aborts: a translation fault is an address
        // with nothing there, an access or permission fault one that may
        // not be used so; an alignment fault is SIGBUS's.
        0x20, 0x21, 0x24, 0x25 => blk: {
            if (status == 0x21) break :blk SIGBUS;
            if (status & 0x3c == 0x04) break :blk SIGSEGV; // SEGV_MAPERR
            if (status & 0x38 == 0x08) { // access flag, permission
                code = 2; // SEGV_ACCERR
                break :blk SIGSEGV;
            }
            code = 3; // BUS_OBJERR: an external abort, a parity error
            break :blk SIGBUS;
        },
        0x22, 0x26 => SIGBUS, // pc or sp misaligned: BUS_ADRALN
        0x00 => SIGILL, // undefined instruction: ILL_ILLOPC
        0x3C => SIGTRAP, // brk (__builtin_trap): TRAP_BRKPT
        0x2C => blk: {
            code = 8; // FPE_FLTINV for want of a better one
            break :blk SIGFPE;
        },
        else => return 0,
    };
    if (!inProgram(info.pc)) return 0;
    const me = rt.me();
    const top = @intFromPtr(frame);
    if (top < me.sp_lower + room or top > me.sp_upper) return 0;
    slot.frame = frame.*;
    slot.frame.elr = info.pc;
    slot.sig = sig;
    slot.code = code;
    // faultEntry(slot), its frame record the faulting code's: a
    // backtrace goes on from where it was.
    frame.x[0] = @intFromPtr(slot);
    frame.x[30] = info.pc;
    frame.x[31] = top;
    info.pc = @intFromPtr(&faultEntry);
    return 1;
}

/// The signal of a fault, in the task that took it: its SigFrame made of
/// the slot, its handler run, or the program ended; then on from where the
/// handler leaves the context.
fn faultEntry(slot: *FaultSlot) callconv(.c) noreturn {
    const f = &slot.frame;
    const sig = slot.sig;
    var sf: SigFrame = .{
        .info = .{ .signo = @intCast(sig), .code = slot.code, .addr = if (sig == SIGSEGV or sig == SIGBUS) f.far else f.elr },
        .uc = .{
            .sigmask = blocked,
            .mcontext = .{
                .fault_address = f.far,
                .regs = f.x[0..31].*,
                .sp = f.x[31],
                .pc = f.elr,
                .pstate = f.spsr,
                .reserved = @splat(0),
            },
        },
    };
    const fp: *FpsimdContext = @ptrCast(@alignCast(&sf.uc.mcontext.reserved));
    fp.* = .{ .fpsr = @truncate(f.fpsr), .fpcr = @truncate(f.fpcr), .vregs = f.q };
    const esr: *EsrContext = @ptrCast(@alignCast(sf.uc.mcontext.reserved[@sizeOf(FpsimdContext)..]));
    esr.* = .{ .esr = f.esr };
    const info = &sf.info;
    const uc = &sf.uc;
    const action = actions[sig];
    // Linux's way with a fault's signal blocked or ignored: the default,
    // as the instruction would only fault again.
    if (action.handler == SIG_DFL or action.handler == SIG_IGN or blocked & bit(sig) != 0) {
        const mc = &uc.mcontext;
        // The program and where its code runs: the pc less that is the
        // address in the program as linked, for its symbols.
        rt.log("{s} at 0x{x}, pc 0x{x}, lr 0x{x}, sp 0x{x} (syndrome 0x{x}) ({s} at 0x{x})", .{ faultName(sig), info.addr, mc.pc, mc.regs[30], mc.sp, esrOf(uc), std.mem.sliceTo(&program_name, 0), codeBase() });
        actions[sig].handler = SIG_DFL;
        defaultAction(sig);
        unreachable;
    }
    if (action.flags & SA_RESETHAND != 0) actions[sig].handler = SIG_DFL;
    blocked |= action.mask;
    if (action.flags & SA_NODEFER == 0) blocked |= bit(sig);
    if (action.flags & SA_SIGINFO != 0) {
        const handler: *const fn (c_int, *FaultInfo, *Ucontext) callconv(.c) void = @ptrFromInt(action.handler);
        handler(@intCast(sig), info, uc);
    } else {
        const handler: *const fn (c_int) callconv(.c) void = @ptrFromInt(action.handler);
        handler(@intCast(sig));
    }
    blocked = uc.sigmask & ~(bit(SIGKILL) | bit(SIGSTOP));
    returnTo(uc);
}

fn faultName(sig: usize) []const u8 {
    return switch (sig) {
        SIGSEGV => "SIGSEGV",
        SIGBUS => "SIGBUS",
        SIGILL => "SIGILL",
        SIGTRAP => "SIGTRAP",
        else => "SIGFPE",
    };
}

/// SPSR's DAIF and M bits for the code running now: its interrupts' mask,
/// its level and which stack pointer it is on.
fn currentState() u64 {
    var daif: u64 = undefined;
    var el: u64 = undefined;
    var spsel: u64 = undefined;
    asm volatile (
        \\mrs %[d], daif
        \\mrs %[e], CurrentEL
        \\mrs %[s], SPSel
        : [d] "=r" (daif),
          [e] "=r" (el),
          [s] "=r" (spsel),
    );
    return (daif & 0x3C0) | (el & 0xC) | (spsel & 1);
}

fn esrOf(uc: *const Ucontext) u64 {
    const esr: *const EsrContext = @ptrCast(@alignCast(uc.mcontext.reserved[@sizeOf(FpsimdContext)..]));
    return if (esr.magic == ESR_MAGIC) esr.esr else 0;
}

/// Back to where the context says, with all its registers - as Linux's
/// rt_sigreturn: the kernel resumes a frame made of it (the syscall
/// a64psci's exec ends a task exception with).
fn returnTo(uc: *const Ucontext) noreturn {
    const mc = &uc.mcontext;
    var f: Frame = undefined;
    f.x[0..31].* = mc.regs;
    f.x[31] = mc.sp;
    f.elr = mc.pc;
    // The flags from the context; the level, its stack and the interrupts'
    // mask as the task has them now - which a handler does not change.
    f.spsr = (mc.pstate & ~@as(u64, 0x3CF)) | currentState();
    const fp: *const FpsimdContext = @ptrCast(@alignCast(&mc.reserved));
    if (fp.magic == FPSIMD_MAGIC) {
        f.fpsr = fp.fpsr;
        f.fpcr = fp.fpcr;
        f.q = fp.vregs;
    } else {
        f.fpsr = 0;
        f.fpcr = 0;
        f.q = @splat(0);
    }
    f.esr = 0;
    f.far = 0;
    asm volatile ("svc #0"
        :
        : [nr] "{x0}" (@as(usize, 4)), // leave_exception
          [arg] "{x1}" (@intFromPtr(&f)),
        : .{ .memory = true });
    unreachable;
}
