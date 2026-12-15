// SPDX-License-Identifier: MIT
//! Threads, the thread pointer, and thread-locals.
//!
//! **A thread** - musl's pthread_create's clone - is a dos process of its
//! own, as a Rust std thread is (sdk/rust/std/.../poweros/threads.rs): it
//! starts on a small stack of its own (`home_stack`) and runs musl's start
//! on the stack musl made for it (StackRun, which has the task's bounds
//! follow); when it ends - SYS_exit, or __unmapself for a detached
//! thread, which gives back the stack it runs on - it comes back to its
//! own stack, clears and wakes its tid
//! word (musl's thread list lock, held through the end), and its process
//! ends. Each process is started with an end message (NP_EndMsg), which
//! exec sends back once nothing runs on its stack; the program's end
//! (`endAll`) waits for every one, ending with KillTask a thread still
//! running, so that the program's code is not unloaded under one.
//! exit_group on a thread asks the main task to end the program
//! (`exitElsewhere`).
//!
//! **The thread pointer** is where musl keeps a thread's state - its
//! `struct pthread`, errno among it - and Linux has it in TPIDR_EL0. On
//! PowerOS that register is the exception vectors' scratch, so the layer
//! keeps it instead (`__poweros_get_tp`, `__poweros_set_tp`): the main
//! task's in `main_tp`, another task's in its `tc_UserData`, which only a
//! thread the layer starts has as its own.
//!
//! **Thread-locals** (`_Thread_local`, C++'s `thread_local`) are
//! emulated, as -femulated-tls has the compiler ask for one:
//! `__emutls_get_address(control)` answers where the calling thread's
//! copy is. Each variable is given a number the first time it is asked
//! for; each thread has an array of its copies by number, kept by a
//! pthread key, whose destructor frees them as the thread ends. A copy is
//! made the first time its thread asks for it, from the variable's
//! initial value, or cleared.

const std = @import("std");
const sdk = @import("sdk");
const rt = @import("poweros.zig");
const errno = @import("errno.zig");
const futex = @import("futex.zig");
const exec = sdk.exec;
const dos = sdk.dos;
const ExecBase = sdk.interface.exec.ExecBase;
const E = errno.E;

var main_tp: usize = 0;

export fn __poweros_get_tp() callconv(.c) usize {
    const me = rt.me();
    if (me == rt.main_task) return main_tp;
    return @intFromPtr(me.user_data);
}

export fn __poweros_set_tp(tp: ?*anyopaque) callconv(.c) c_int {
    const me = rt.me();
    if (me == rt.main_task) {
        main_tp = @intFromPtr(tp);
    } else {
        me.user_data = tp;
    }
    return 0;
}

// --- Threads ---

/// What a thread the layer started has, from its clone to its end: what
/// it runs and on what, where its end is told, and its process.
const Thread = struct {
    func: *const fn (?*anyopaque) callconv(.c) c_int,
    arg: ?*anyopaque,
    /// musl's stack for it, and its thread pointer.
    stack: usize,
    tls: usize,
    /// CLONE_CHILD_CLEARTID's word (set_tid_address may change it): 0 is
    /// written there and woken once the thread is off musl's stack.
    ctid: ?*u32,
    /// 1 once the parent has written the thread's number: the thread
    /// waits for it before it begins.
    ready: u32 = 0,
    state: u32 = starting,
    /// The process's own stack, while the thread runs on musl's.
    home_sp: usize = 0,
    /// What __unmapself asked to be given back, once off it.
    unmap_base: usize = 0,
    unmap_len: usize = 0,
    task: ?*exec.Task = null,
    end_msg: exec.Message = .{},
    next: ?*Thread = null,
    prev: ?*Thread = null,
};

const starting = 0;
const running = 1;
const ending = 2;
const killed = 3;

/// Every thread started and not yet reaped - its end message not back -
/// under `live_lock`; and the port the end messages come back to, the
/// main task's.
var live: ?*Thread = null;
var live_count: usize = 0;
var live_lock: exec.Lock = undefined;
var reaper: ?*exec.MsgPort = null;
var program_ending = false;
/// Set as the main task begins the program's end (`beginEnd`): from then
/// on a thread's exit does not send it back to the start of it.
var main_ending = false;

/// The program's end begun, on the main task.
pub fn beginEnd() void {
    main_ending = true;
}
/// How long the program's end waits for its threads to leave, in
/// fiftieths of a second: 2 s.
const grace_ticks = 100;

/// The process stack a thread starts on: the layer's own code runs there
/// - the start, the end - and the thread's on musl's stack.
const home_stack = 16 * 1024;

/// How deep a stack musl did not map is taken to be.
const foreign_stack = 64 * 1024;

pub fn initThreads() bool {
    rt.sys.InitLock(&live_lock, "C threads", exec.LOCKORDER_DRIVER, 0);
    reaper = rt.sys.CreateMsgPort();
    return reaper != null;
}

/// How many threads the program runs: the main one, and those started
/// and not yet reaped.
pub fn threadCount() usize {
    rt.sys.AcquireLock(&live_lock);
    defer rt.sys.ReleaseLock(&live_lock);
    return 1 + live_count;
}

fn link(t: *Thread) void {
    t.next = live;
    t.prev = null;
    if (live) |h| h.prev = t;
    live = t;
}

fn unlinkThread(t: *Thread) void {
    if (t.prev) |p| p.next = t.next else live = t.next;
    if (t.next) |n| n.prev = t.prev;
}

/// Whether `task` is one of the program's threads.
pub fn isThread(task: *exec.Task) bool {
    return threadOf(task) != null;
}

/// The thread whose process `task` is.
fn threadOf(task: *exec.Task) ?*Thread {
    rt.sys.AcquireLock(&live_lock);
    defer rt.sys.ReleaseLock(&live_lock);
    var at = live;
    while (at) |t| : (at = t.next) {
        if (t.task == task) return t;
    }
    return null;
}

/// The end messages back since the last look: those threads' processes
/// have gone, and their blocks with them.
fn reap() void {
    const port = reaper orelse return;
    while (rt.sys.GetMsg(port)) |msg| {
        const t: *Thread = @fieldParentPtr("end_msg", msg);
        rt.sys.AcquireLock(&live_lock);
        unlinkThread(t);
        live_count -= 1;
        rt.sys.ReleaseLock(&live_lock);
        rt.free(@ptrCast(t), @sizeOf(Thread));
    }
}

const CLONE_CHILD_CLEARTID = 0x00200000;
const CLONE_PARENT_SETTID = 0x00100000;

/// clone, as musl's pthread_create asks for a thread: `func(arg)` on
/// `stack`, with `tls` for its thread pointer, in a dos process of its own
/// that shares everything else with the program. Its number, the
/// process's task's.
export fn __poweros_clone(func: *const fn (?*anyopaque) callconv(.c) c_int, stack: usize, flags: c_int, arg: ?*anyopaque, ptid: ?*u32, tls: usize, ctid: ?*u32) callconv(.c) c_int {
    const f: u32 = @bitCast(flags);
    if (program_ending) return -E.AGAIN;
    reap();
    const block = rt.alloc(@sizeOf(Thread)) orelse return -E.AGAIN;
    const t: *Thread = @ptrCast(@alignCast(block));
    t.* = .{
        .func = func,
        .arg = arg,
        .stack = stack,
        .tls = tls,
        .ctid = if (f & CLONE_CHILD_CLEARTID != 0) ctid else null,
    };
    t.end_msg.reply_port = reaper;
    t.end_msg.length = @sizeOf(exec.Message);
    const input = rt.dos.Input();
    const output = rt.dos.Output();
    const errors = rt.dos.ErrorOutput();
    const Tag = sdk.utility.TagItem;
    const tags = [_]Tag{
        .{ .tag = dos.NP_Entry, .data = @intFromPtr(&threadEntry) },
        .{ .tag = dos.NP_Name, .data = @intFromPtr("C thread") },
        .{ .tag = dos.NP_StackSize, .data = home_stack },
        .{ .tag = dos.NP_UserData, .data = @intFromPtr(t) },
        .{ .tag = dos.NP_EndMsg, .data = @intFromPtr(&t.end_msg) },
        .{ .tag = dos.NP_Input, .data = @intFromPtr(input) },
        .{ .tag = dos.NP_CloseInput, .data = 0 },
        .{ .tag = dos.NP_Output, .data = @intFromPtr(output) },
        .{ .tag = dos.NP_CloseOutput, .data = 0 },
        if (errors) |e| .{ .tag = dos.NP_Error, .data = @intFromPtr(e) } else .{ .tag = sdk.utility.TAG_IGNORE, .data = 0 },
        .{ .tag = dos.NP_CloseError, .data = 0 },
        .{ .tag = sdk.utility.TAG_DONE, .data = 0 },
    };
    rt.sys.AcquireLock(&live_lock);
    live_count += 1;
    link(t);
    rt.sys.ReleaseLock(&live_lock);
    const process = rt.dos.CreateNewProc(&tags) orelse {
        rt.sys.AcquireLock(&live_lock);
        unlinkThread(t);
        live_count -= 1;
        rt.sys.ReleaseLock(&live_lock);
        rt.free(block, @sizeOf(Thread));
        return -E.AGAIN;
    };
    const task: *exec.Task = @ptrCast(process);
    @atomicStore(?*exec.Task, &t.task, task, .release);
    if (f & CLONE_PARENT_SETTID != 0) if (ptid) |p| @atomicStore(u32, p, task.id, .release);
    @atomicStore(u32, &t.ready, 1, .release);
    _ = futex.wake(&t.ready, 1);
    return @intCast(task.id);
}

// The thread's run, StackRun's code on musl's stack: the callee-saved
// registers and the stack pointer kept (in `home_sp`), then `func(arg)`,
// the block kept in x19 through it; by the function's return, or from
// `__poweros_thread_leave` anywhere in it, the frame is put back and
// StackRun returns - to the process's own stack, its bounds the task's
// again.
comptime {
    const offsets = std.fmt.comptimePrint(
        \\    .set THREAD_FUNC, {d}
        \\    .set THREAD_ARG, {d}
        \\    .set THREAD_HOME_SP, {d}
        \\
    , .{ @offsetOf(Thread, "func"), @offsetOf(Thread, "arg"), @offsetOf(Thread, "home_sp") });
    asm (offsets ++
            \\    .section .text.__poweros_thread_run, "ax"
            \\    .global __poweros_thread_run
            \\    .type __poweros_thread_run, %function
            \\    .p2align 2
            \\__poweros_thread_run:
            \\    sub     sp, sp, #176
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
            \\    mov     x19, x0
            \\    mov     x9, sp
            \\    str     x9, [x0, #THREAD_HOME_SP]
            \\    ldr     x10, [x0, #THREAD_FUNC]
            \\    ldr     x0, [x0, #THREAD_ARG]
            \\    blr     x10
            \\    mov     x0, x19
            \\    b       __poweros_thread_leave
            \\    .size __poweros_thread_run, . - __poweros_thread_run
            \\
            \\    .section .text.__poweros_thread_leave, "ax"
            \\    .global __poweros_thread_leave
            \\    .type __poweros_thread_leave, %function
            \\    .p2align 2
            \\__poweros_thread_leave:
            \\    ldr     x9, [x0, #THREAD_HOME_SP]
            \\    mov     sp, x9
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
            \\    add     sp, sp, #176
            \\    mov     w0, #0
            \\    ret
            \\    .size __poweros_thread_leave, . - __poweros_thread_leave
        );
}

extern fn __poweros_thread_run(t: ?*anyopaque) callconv(.c) i32;
extern fn __poweros_thread_leave(t: *Thread) callconv(.c) noreturn;

/// A thread's process starts here, on its own stack.
fn threadEntry(sys: *ExecBase) callconv(.c) void {
    _ = sys;
    const me = rt.me();
    const t: *Thread = @ptrCast(@alignCast(me.user_data.?));
    while (@atomicLoad(u32, &t.ready, .acquire) == 0) _ = futex.wait(&t.ready, 0, null);
    if (@cmpxchgStrong(u32, &t.state, starting, running, .acq_rel, .acquire) != null) return;
    me.user_data = @ptrFromInt(t.tls);
    // Its faults kept here, on the process's own stack, which lasts as
    // long as the thread does.
    var fault_slot: @import("signals.zig").FaultSlot = undefined;
    @import("signals.zig").takeTraps(&fault_slot);
    // musl's stack, as far down as its mapping goes - its guard page,
    // where StackRun writes its own guard - or, where it is a reservation
    // whose guard page is one, from just above that; a stack the program
    // gave pthread_attr_setstack is taken to be `foreign_stack` deep.
    const lower = @import("memory.zig").stackBase(t.stack - 1) orelse t.stack -| foreign_stack;
    _ = rt.sys.StackRun(&__poweros_thread_run, t, @ptrFromInt(lower), @intCast(t.stack - lower));
    t.home_sp = 0; // nothing to leave to any more
    // Off musl's stack: what __unmapself gave back may go, and the
    // thread's end is told - its tid word cleared and woken, which
    // musl's thread list lock is.
    if (t.unmap_len != 0) _ = @import("memory.zig").munmap(t.unmap_base, t.unmap_len);
    if (@cmpxchgStrong(u32, &t.state, running, ending, .acq_rel, .acquire) != null) {
        // Killed as the program ends: it ends here, before the program.
        var never: exec.Waitable = .{};
        const w = [1]*exec.Waitable{&never};
        while (true) _ = rt.sys.WaitForAny(&w, 1, exec.WAIT_FOREVER);
    }
    if (t.ctid) |c| {
        @atomicStore(u32, c, 0, .release);
        _ = futex.wake(c, std.math.maxInt(u32));
    }
}

/// SYS_exit on a thread the layer started: off musl's stack, to its end.
/// Null for any other task.
pub fn exitThread() void {
    const t = threadOf(rt.me()) orelse return;
    // Not on musl's stack yet - still waiting to start, where there is no
    // frame to leave to: it does not start (the program's end has it
    // `killed`).
    if (t.home_sp == 0) return;
    __poweros_thread_leave(t);
}

/// set_tid_address on a thread: its tid word from now on.
pub fn setTidAddress(addr: ?*u32) void {
    if (threadOf(rt.me())) |t| t.ctid = addr;
}

export fn __poweros_unmapself(base: usize, size: usize) callconv(.c) noreturn {
    const t = threadOf(rt.me()) orelse {
        rt.sys.AlertAt(exec.alerts.AT_DeadEnd | exec.alerts.AN_ProgramPanic, @intFromPtr(&__poweros_unmapself), "a C program's thread ended, which the layer never started");
        unreachable;
    };
    t.unmap_base = base;
    t.unmap_len = size;
    __poweros_thread_leave(t);
}

/// The code an exit on a thread asked the program to end with.
var exit_code: i32 = 0;
var exit_asked: u32 = 0;

/// exit_group on a thread: the main task is asked to end the program -
/// at its next call into the layer, or at once if it waits on a futex -
/// and the thread itself ends.
pub fn exitElsewhere(code: i32) void {
    askExit(code);
    exitThread();
}

/// The program asked to end with `code`, as a thread's exit asks it, by
/// whatever task: the main task leaves at its next call into the layer,
/// or at once if it waits on a futex. The first ask's code is the one.
/// It neither waits nor allocates, so a task's exception code may call it
/// (signals.zig's, for a signal another program sent).
pub fn askExit(code: i32) void {
    if (@cmpxchgStrong(u32, &exit_asked, 0, 1, .acq_rel, .acquire) == null) {
        exit_code = code;
        rt.sys.SignalWaitable(&futex.exit_waitable);
    }
}

/// The program's end, if it is asked for: on the main task, the end
/// itself, which a thread's exit asked for; on a thread, its own end, when
/// an exit was asked for or the program is ending - at a point of the
/// layer's, where no call of dos's is in flight (`endAll`).
pub fn leaveIfAsked() void {
    const asked = @atomicLoad(u32, &exit_asked, .acquire) != 0;
    if (rt.me() == rt.main_task) {
        // Ending already: its waits go on to their ends.
        if (asked and !main_ending) @import("start.zig").__poweros_exit(exit_code);
        return;
    }
    if (asked or @atomicLoad(bool, &program_ending, .acquire)) exitThread();
}

/// The program's end, on the main task: every thread's process gone once
/// this returns. Each is asked to leave first: every wait of the layer's
/// wakes on `exit_waitable`, and a thread that sees the program ending
/// leaves at its next call into the layer (`leaveIfAsked`) - where no
/// packet of dos's is in flight. KillTask, which starts a task again from
/// its entry and reuses its stack, would leave a handler to answer a
/// packet on it, and write over what the stack holds by then. One still
/// running after `grace_ticks` is ended with it all the same, and said.
pub fn endAll() void {
    const port = reaper orelse return;
    @atomicStore(bool, &program_ending, true, .seq_cst);
    rt.sys.SignalWaitable(&futex.exit_waitable);
    var waited: u32 = 0;
    while (waited < grace_ticks) : (waited += 1) {
        reap();
        rt.sys.AcquireLock(&live_lock);
        const left = live_count;
        rt.sys.ReleaseLock(&live_lock);
        if (left == 0) break;
        rt.dos.Delay(1);
    }
    while (true) {
        var victim: ?*exec.Task = null;
        rt.sys.AcquireLock(&live_lock);
        var at = live;
        while (at) |t| : (at = t.next) {
            const was = @atomicRmw(u32, &t.state, .Xchg, killed, .acq_rel);
            if (was == running) {
                victim = t.task;
                break;
            }
            if (was == ending) @atomicStore(u32, &t.state, ending, .release);
        }
        rt.sys.ReleaseLock(&live_lock);
        const task = victim orelse break;
        rt.log("a thread did not leave as the program ended: \"{s}\" ({d}) ended with KillTask", .{ task.name(), task.id });
        _ = rt.sys.KillTask(task);
    }
    while (true) {
        rt.sys.AcquireLock(&live_lock);
        const left = live_count;
        rt.sys.ReleaseLock(&live_lock);
        if (left == 0) break;
        _ = rt.sys.WaitPort(port);
        reap();
    }
    rt.sys.DeleteMsgPort(port);
    reaper = null;
}

// --- Thread-locals ---

/// What the compiler makes of each thread-local: compiler-rt's
/// `__emutls_control`.
const Control = extern struct {
    size: usize,
    alignment: usize,
    /// 0 until the variable is given its number, then that number.
    index: usize,
    /// The initial value's bytes, or null for zeros.
    value: ?[*]const u8,
};

/// A thread's copies, by number less one.
const Array = struct {
    len: usize,
    /// How many more rounds of pthread's destructors the array waits out:
    /// a C++ thread_local's destructor, run by one of them, may still use
    /// another's copy.
    rounds: usize,
    slots: [*]?*anyopaque,
};

const pthread_key_t = c_uint;
extern fn pthread_key_create(key: *pthread_key_t, destructor: ?*const fn (?*anyopaque) callconv(.c) void) c_int;
extern fn pthread_getspecific(key: pthread_key_t) ?*anyopaque;
extern fn pthread_setspecific(key: pthread_key_t, value: ?*const anyopaque) c_int;
extern fn malloc(size: usize) ?*anyopaque;
extern fn calloc(n: usize, size: usize) ?*anyopaque;
extern fn realloc(p: ?*anyopaque, size: usize) ?*anyopaque;
extern fn free(p: ?*anyopaque) void;
extern fn posix_memalign(out: *?*anyopaque, alignment: usize, size: usize) c_int;
extern fn abort() noreturn;

var key: pthread_key_t = 0;
var key_made = false;
var count: usize = 0;
var lock: sdk.exec.SignalSemaphore = .{};

pub fn init() bool {
    rt.sys.InitSemaphore(&lock);
    return initThreads();
}

fn destroy(p: ?*anyopaque) callconv(.c) void {
    const array: *Array = @ptrCast(@alignCast(p orelse return));
    if (array.rounds > 0) {
        array.rounds -= 1;
        _ = pthread_setspecific(key, array);
        return;
    }
    for (array.slots[0..array.len]) |slot| free(slot);
    if (array.len > 0) free(@ptrCast(array.slots));
    free(@ptrCast(array));
}

/// The variable's number, given it now if it has none.
fn indexOf(control: *Control) usize {
    const index = @atomicLoad(usize, &control.index, .acquire);
    if (index != 0) return index;
    rt.sys.ObtainSemaphore(&lock);
    defer rt.sys.ReleaseSemaphore(&lock);
    if (!key_made) {
        if (pthread_key_create(&key, &destroy) != 0) abort();
        key_made = true;
    }
    if (control.index == 0) {
        count += 1;
        @atomicStore(usize, &control.index, count, .release);
    }
    return control.index;
}

export fn __emutls_get_address(control: *Control) callconv(.c) *anyopaque {
    const index = indexOf(control);
    const array: *Array = if (pthread_getspecific(key)) |p| @ptrCast(@alignCast(p)) else blk: {
        const a: *Array = @ptrCast(@alignCast(calloc(1, @sizeOf(Array)) orelse abort()));
        a.rounds = 1;
        if (pthread_setspecific(key, a) != 0) abort();
        break :blk a;
    };
    if (index > array.len) {
        const len = @max(index, @max(16, array.len * 2));
        const slots: [*]?*anyopaque = @ptrCast(@alignCast(realloc(if (array.len > 0) @ptrCast(array.slots) else null, len * @sizeOf(?*anyopaque)) orelse abort()));
        @memset(slots[array.len..len], null);
        array.slots = slots;
        array.len = len;
    }
    if (array.slots[index - 1]) |copy| return copy;
    var copy: ?*anyopaque = null;
    const alignment = @max(control.alignment, @sizeOf(usize));
    if (posix_memalign(&copy, alignment, @max(control.size, 1)) != 0) abort();
    const bytes: [*]u8 = @ptrCast(copy.?);
    if (control.value) |value| {
        @memcpy(bytes[0..control.size], value[0..control.size]);
    } else {
        @memset(bytes[0..control.size], 0);
    }
    array.slots[index - 1] = copy;
    return copy.?;
}
