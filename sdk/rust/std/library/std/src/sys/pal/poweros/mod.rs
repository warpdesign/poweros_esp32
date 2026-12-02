//! std on PowerOS: the program's entry and its end.
//!
//! **The entry.** dos starts a program at `_program_entry(SysBase,
//! args, len)` (sdk/docs/guides/programs.md), on the command's stack -
//! 32 KiB, unless the shell's `Stack` says more. [`start`] keeps exec's
//! base, opens dos.library, makes the program's memory pool and tells the
//! unwinder where the program's tables are (`eh`); then it runs `main` -
//! rustc's, which runs the program's own through std - on a stack of its
//! own (NewStackRun), as big as a thread's twice over: a panic's unwinding
//! needs more than the command's. `main` runs in the main frame
//! (`__poweros_main_frame`), a few lines of assembly that keep the
//! callee-saved registers. What `main` returns is the command's return
//! code.
//!
//! **The end.** Whether `main` returns or the program calls
//! `std::process::exit`, the program ends in the main frame: `exit` gets
//! there from wherever the main task calls it by putting the stack back
//! where the frame left it - the program's frames are not unwound, as a
//! C program's are not by `exit`. There `main_ended` ends std's net task
//! (sys/net/connection/poweros), closing the sockets left, then the threads
//! still running, and waits until none runs the program's code
//! (`threads::end_all`), while the stack a scoped thread may borrow from
//! is still there; the frame returns, NewStackRun gives the stack back,
//! and [`finish`] deletes the memory pool - and with it every block the
//! program still held, which nothing else would give back - and closes the
//! libraries. `exit` on another thread has the main task go there, once
//! it is somewhere it may leave from (`exit`).
//!
//! **Threads** are dos processes (`threads`), their locks futexes made of
//! exec's waitables (`futex`), their thread-locals tables std keeps
//! (`sys::thread_local::key`). A task the program starts some other way -
//! the `poweros` crate's `task::spawn` - may use std as a thread does
//! (`std::os::poweros`).
//!
//! **A panic** unwinds the stack, as on other systems: a thread's comes
//! back from its join as an `Err`, `catch_unwind` catches one, and a panic
//! on main that nothing catches ends the program with 101, after std has
//! written its message to the error output. **An abort** - a panic while
//! panicking, or one that would unwind past a library's frames - is a
//! dead-end Guru, `AN_ProgramPanic`.

#![deny(unsafe_op_in_unsafe_fn)]

pub mod abi;
pub mod eh;
pub mod exit;
pub mod futex;
pub mod open;
pub mod threads;

pub use open::set_current_dir;

#[expect(dead_code)]
#[path = "../unsupported/common.rs"]
mod unsupported_common;

use core::sync::atomic::{AtomicBool, AtomicPtr, AtomicUsize, Ordering};

pub use unsupported_common::{init, unsupported, unsupported_err};

use crate::arch::global_asm;
use crate::ffi::c_void;
use crate::ptr;

/// Where the main frame is (`__poweros_main_frame`), for `exit` to come
/// back to: the stack pointer it left, its frame record 80 bytes above.
static mut __poweros_main_sp: usize = 0;

/// The main task: the one the entry runs in.
static MAIN_TASK: AtomicPtr<c_void> = AtomicPtr::new(ptr::null_mut());

/// The command line as dos handed it: where, and how long.
pub static ARGS: AtomicPtr<u8> = AtomicPtr::new(ptr::null_mut());
pub static ARGS_LEN: AtomicUsize = AtomicUsize::new(0);

/// The stack `main` runs on, unless the shell gives a command more: what
/// a thread gets twice over, since a panic's unwinding takes some.
const MAIN_STACK: usize = 2 * crate::sys::thread::DEFAULT_MIN_STACK_SIZE;

// The main frame: `main` runs here, on a stack of its own, and the
// program ends here, whether `main` returns or `exit` comes back from
// anywhere in it. The callee-saved registers and the return address are
// kept in the frame, its record 80 bytes up, as AAPCS64 has it, and the
// stack pointer in `__poweros_main_sp`; `main_ended` - the threads ended,
// while the stack they may borrow from is still there - gets the code and
// answers the one the program returns.
global_asm!(
    r#"
    .section .text.__poweros_main_frame, "ax"
    .global __poweros_main_frame
    .type __poweros_main_frame, %function
    .p2align 2
__poweros_main_frame:
    sub     sp, sp, #160
    stp     x19, x20, [sp, #0]
    stp     x21, x22, [sp, #16]
    stp     x23, x24, [sp, #32]
    stp     x25, x26, [sp, #48]
    stp     x27, x28, [sp, #64]
    stp     x29, x30, [sp, #80]
    stp     d8, d9, [sp, #96]
    stp     d10, d11, [sp, #112]
    stp     d12, d13, [sp, #128]
    stp     d14, d15, [sp, #144]
    add     x29, sp, #80
    adrp    x9, {main_sp}
    mov     x10, sp
    str     x10, [x9, :lo12:{main_sp}]
    bl      {run_main}
.Lpoweros_main_end:
    bl      {main_ended}
    ldp     d14, d15, [sp, #144]
    ldp     d12, d13, [sp, #128]
    ldp     d10, d11, [sp, #112]
    ldp     d8, d9, [sp, #96]
    ldp     x29, x30, [sp, #80]
    ldp     x27, x28, [sp, #64]
    ldp     x25, x26, [sp, #48]
    ldp     x23, x24, [sp, #32]
    ldp     x21, x22, [sp, #16]
    ldp     x19, x20, [sp, #0]
    add     sp, sp, #160
    ret
    .size __poweros_main_frame, . - __poweros_main_frame

    .section .text.__poweros_exit, "ax"
    .global __poweros_exit
    .type __poweros_exit, %function
    .p2align 2
__poweros_exit:
    adrp    x9, {main_sp}
    ldr     x10, [x9, :lo12:{main_sp}]
    mov     sp, x10
    add     x29, sp, #80
    b       .Lpoweros_main_end
    .size __poweros_exit, . - __poweros_exit
    "#,
    main_sp = sym __poweros_main_sp,
    run_main = sym run_main,
    main_ended = sym main_ended,
);

unsafe extern "C" {
    /// What rustc writes for the program's `main`: std's runtime around it.
    fn main(argc: i32, argv: *const *const u8) -> i32;
    /// The main frame: `run_main`, then `main_ended`, on the stack it is
    /// called on - NewStackRun's code.
    fn __poweros_main_frame(arg: *mut c_void) -> i32;
    /// Back to the main frame, the program ending with `code`.
    fn __poweros_exit(code: i32) -> !;
}

/// What a program returns when std cannot start it: dos's RETURN_FAIL.
const RETURN_FAIL: i32 = 20;

/// Whether `main` has been started: NewStackRun's -1 is its own only if
/// not.
static MAIN_RAN: AtomicBool = AtomicBool::new(false);

/// Where dos starts the program: what it keeps, `main` on a stack of its
/// own, and the program's end.
#[unsafe(no_mangle)]
unsafe extern "C" fn _program_entry(sys: abi::Base, args: *const u8, len: usize) -> i32 {
    // SAFETY: what dos handed the entry.
    let code = unsafe { start(sys, args, len) };
    // SAFETY: once, at the end, nothing of the program running any more.
    unsafe { finish() };
    code
}

/// What the program keeps, then `main`.
unsafe fn start(sys: abi::Base, args: *const u8, len: usize) -> i32 {
    abi::SYS.store(sys, Ordering::Release);
    ARGS.store(args.cast_mut(), Ordering::Release);
    ARGS_LEN.store(len, Ordering::Release);
    let me = abi::find_self();
    MAIN_TASK.store(me, Ordering::Release);
    // SAFETY: exec's own library, by its name.
    let dos = unsafe { abi::open_library(c"dos.library", 0) };
    if dos.is_null() {
        return RETURN_FAIL;
    }
    abi::DOS.store(dos, Ordering::Release);
    // Puddles of 64 KiB; a block of 16 KiB or more is memory of its own.
    // SAFETY: MEMF_ANY and two sizes.
    let pool = unsafe { abi::create_pool(0, 64 * 1024, 16 * 1024) };
    if pool.is_null() {
        return RETURN_FAIL;
    }
    abi::POOL.store(pool, Ordering::Release);
    eh::init();
    futex::init();
    if !threads::init(me) {
        return RETURN_FAIL;
    }
    exit::init(me);
    take_argument_line(args, len);
    // As much stack as the shell gave the command (its `Stack`), if that
    // is more.
    // SAFETY: the caller's own Task.
    let (lower, upper) = unsafe { abi::task_stack(me) };
    let size = MAIN_STACK.max(upper - lower).min(u32::MAX as usize) as u32;
    // SAFETY: the main frame, NewStackRun's code, with nothing for its
    // argument.
    let code = unsafe { abi::new_stack_run(__poweros_main_frame, ptr::null_mut(), size) };
    if MAIN_RAN.load(Ordering::Acquire) {
        return code;
    }
    // No memory for the stack: `main` on the command's own, then.
    // SAFETY: as above.
    unsafe { __poweros_main_frame(ptr::null_mut()) }
}

/// `main`, in the main frame.
unsafe extern "C" fn run_main() -> i32 {
    MAIN_RAN.store(true, Ordering::Release);
    // SAFETY: rustc's main, which std's runtime starts from; its arguments
    // are read from ARGS instead (sys::args).
    unsafe { main(0, ptr::null()) }
}

/// The end of `main`, in the main frame: whether it returned or `exit`
/// came back here, every thread std started ended - before the stack goes,
/// since a scoped thread may borrow from it.
unsafe extern "C" fn main_ended(code: i32) -> i32 {
    let code = exit::ending(code);
    // The net task's calls given up and its sockets closed while the
    // threads that wait for them still run.
    crate::sys::net::end();
    threads::end_all();
    exit::end_asker();
    open::close_all();
    crate::sys::env::restore_main();
    exit::restore(MAIN_TASK.load(Ordering::Relaxed));
    code
}

/// Where the main frame's record is: the top of the chain of frames
/// `main` runs in.
pub fn main_frame_record() -> usize {
    // SAFETY: written once, by the main frame, before `main` runs.
    unsafe { (&raw const __poweros_main_sp).read() + 80 }
}

/// Back to the main frame, the program ending with `code`.
///
/// # Safety
///
/// On the main task, in `main`, at a point it may leave from: whatever it
/// was doing is dropped.
pub unsafe fn leave(code: i32) -> ! {
    // SAFETY: the caller's.
    unsafe { __poweros_exit(code) }
}

/// The shell lends a command its argument line as the first bytes of its
/// input (RunCommand), for ReadArgs to read there. std reads its
/// arguments from the line itself (sys::args), so the line is taken off
/// the input first: stdin starts with what comes after it. Only when the
/// input's read-ahead is that line - a program started some other way has
/// its input as it is.
fn take_argument_line(args: *const u8, len: usize) {
    let input = abi::input();
    if input.is_null() || args.is_null() || len == 0 {
        return;
    }
    // SAFETY: the line dos handed the entry, and the process's own input,
    // which nothing has read yet.
    let (line, ahead) = unsafe { (crate::slice::from_raw_parts(args, len), abi::read_ahead(input)) };
    if !ahead.starts_with(line) {
        return;
    }
    let mut sink = [0u8; 128];
    let mut left = len;
    while left > 0 {
        let take = left.min(sink.len());
        // SAFETY: the input, and a buffer of `take` bytes; read-ahead
        // holds them, so this waits for nothing.
        let got = unsafe { abi::read(input, sink.as_mut_ptr(), take as isize) };
        if got <= 0 {
            break;
        }
        left -= got as usize;
    }
}

/// The program's end, whichever way it came, after `main_ended`: the
/// pool with all the program still had, and the libraries, given back.
unsafe fn finish() {
    let pool = abi::POOL.swap(ptr::null_mut(), Ordering::AcqRel);
    if !pool.is_null() {
        // SAFETY: the pool start made; nothing runs that uses it now.
        unsafe { abi::delete_pool(pool) };
    }
    let crypto = abi::CRYPTO.swap(ptr::null_mut(), Ordering::AcqRel);
    if !crypto.is_null() {
        // SAFETY: what random bytes opened.
        unsafe { abi::close_library(crypto) };
    }
    let utility = abi::UTILITY.swap(ptr::null_mut(), Ordering::AcqRel);
    if !utility.is_null() && utility != abi::NO_LIBRARY {
        // SAFETY: what the first date in UTC opened.
        unsafe { abi::close_library(utility) };
    }
    let dos = abi::DOS.swap(ptr::null_mut(), Ordering::AcqRel);
    if !dos.is_null() {
        // SAFETY: what start opened.
        unsafe { abi::close_library(dos) };
    }
}

// SAFETY: must be called only once during runtime cleanup.
// NOTE: this is not guaranteed to run, for example when the program aborts.
pub unsafe fn cleanup() {}

/// `std::process::exit`: the program ends with `code`, from wherever the
/// main task is; from another task, once the main task gets there
/// (`exit`).
pub fn exit(code: i32) -> ! {
    if abi::find_self() != MAIN_TASK.load(Ordering::Acquire) {
        exit::exit_elsewhere(code);
    }
    // SAFETY: the main task, in `main`: the main frame holds every frame
    // it has.
    unsafe { __poweros_exit(code) }
}

/// The end of a program that cannot go on: a dead-end Guru.
pub fn abort_internal() -> ! {
    let sys = abi::sys();
    if !sys.is_null() {
        // SAFETY: a dead end, named for this function, which is in the
        // program's own load file.
        unsafe {
            abi::alert_at(
                abi::AT_DEAD_END | abi::AN_PROGRAM_PANIC,
                abort_internal as usize,
                c"a Rust program aborted: its panic is on its error output".as_ptr().cast(),
            )
        };
    }
    core::intrinsics::abort_immediate()
}
