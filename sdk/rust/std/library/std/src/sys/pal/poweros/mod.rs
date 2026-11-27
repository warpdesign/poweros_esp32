//! std on PowerOS: the program's entry and its end.
//!
//! **The entry.** dos starts a program at `_program_entry(SysBase,
//! args, len)` (sdk/docs/guides/programs.md). Here that is a few lines of
//! assembly that save the caller's registers and its stack pointer, and
//! call [`start`]: it keeps exec's base, opens dos.library, makes the
//! program's memory pool and runs the `main` rustc writes, which runs the
//! program's own `main` through std. What `main` returns is the command's
//! return code.
//!
//! **The end.** Whether `main` returns or the program calls
//! `std::process::exit`, the same code ends it: [`finish`] ends the
//! threads still running and waits until none runs the program's code
//! (`threads::end_all`), deletes the memory pool - and with it every
//! block the program still held, which nothing else would give back - and
//! closes the libraries. `exit` gets there from wherever the main task
//! calls it by putting the stack back where the entry left it: the
//! program's frames are not unwound (nothing is, on this target), as a C
//! program's are not by `exit`. From another thread it cannot reach that
//! stack, and aborts.
//!
//! **Threads** are dos processes (`threads`), their locks futexes made of
//! exec's waitables (`futex`), their thread-locals tables std keeps
//! (`sys::thread_local::key`). A task the `poweros` crate starts may take
//! std's locks, but has no thread-locals: `println!` and
//! `thread::current` are not for it.
//!
//! **An abort** - a panic, this target having no unwinding - is a
//! dead-end Guru, `AN_ProgramPanic`, after std has written the panic's
//! message to the error output.

#![deny(unsafe_op_in_unsafe_fn)]

pub mod abi;
pub mod futex;
pub mod threads;

#[expect(dead_code)]
#[path = "../unsupported/common.rs"]
mod unsupported_common;

use core::sync::atomic::{AtomicPtr, AtomicUsize, Ordering};

pub use unsupported_common::{init, unsupported, unsupported_err};

use crate::arch::global_asm;
use crate::ffi::c_void;
use crate::ptr;

/// Where `_program_entry`'s frame is, for `exit` to go back to.
static mut __poweros_entry_frame: usize = 0;

/// The main task: the one the entry runs in.
static MAIN_TASK: AtomicPtr<c_void> = AtomicPtr::new(ptr::null_mut());

/// The command line as dos handed it: where, and how long.
pub static ARGS: AtomicPtr<u8> = AtomicPtr::new(ptr::null_mut());
pub static ARGS_LEN: AtomicUsize = AtomicUsize::new(0);

// The entry. The callee-saved registers and the return address go in a
// frame of the entry's own, whose address is kept: `start` runs on it,
// and `__poweros_exit` comes back to it from anywhere in the program.
// Either way the program ends at .Lpoweros_end, which runs `finish` and
// returns the code to dos.
global_asm!(
    r#"
    .section .text._program_entry, "ax"
    .global _program_entry
    .type _program_entry, %function
    .p2align 2
_program_entry:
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
    mov     x29, sp
    adrp    x9, {frame}
    mov     x10, sp
    str     x10, [x9, :lo12:{frame}]
    bl      {start}
.Lpoweros_end:
    mov     w19, w0
    bl      {finish}
    mov     w0, w19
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
    .size _program_entry, . - _program_entry

    .section .text.__poweros_exit, "ax"
    .global __poweros_exit
    .type __poweros_exit, %function
    .p2align 2
__poweros_exit:
    adrp    x9, {frame}
    ldr     x10, [x9, :lo12:{frame}]
    mov     sp, x10
    b       .Lpoweros_end
    .size __poweros_exit, . - __poweros_exit
    "#,
    frame = sym __poweros_entry_frame,
    start = sym start,
    finish = sym finish,
);

unsafe extern "C" {
    /// What rustc writes for the program's `main`: std's runtime around it.
    fn main(argc: i32, argv: *const *const u8) -> i32;
    /// Back to the entry's frame, the program ending with `code`.
    fn __poweros_exit(code: i32) -> !;
}

/// What a program returns when std cannot start it: dos's RETURN_FAIL.
const RETURN_FAIL: i32 = 20;

/// The program's start, on the entry's frame: what it keeps, then `main`.
unsafe extern "C" fn start(sys: abi::Base, args: *const u8, len: usize) -> i32 {
    abi::SYS.store(sys, Ordering::Release);
    ARGS.store(args.cast_mut(), Ordering::Release);
    ARGS_LEN.store(len, Ordering::Release);
    MAIN_TASK.store(abi::find_self(), Ordering::Release);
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
    futex::init();
    if !threads::init(MAIN_TASK.load(Ordering::Relaxed)) {
        return RETURN_FAIL;
    }
    take_argument_line(args, len);
    // SAFETY: rustc's main, which std's runtime starts from; its arguments
    // are read from ARGS instead (sys::args).
    unsafe { main(0, ptr::null()) }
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

/// The program's end, whichever way it came: the pool with all the
/// program still had, and the libraries, given back.
unsafe extern "C" fn finish() {
    threads::end_all();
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
    let dos = abi::DOS.swap(ptr::null_mut(), Ordering::AcqRel);
    if !dos.is_null() {
        // SAFETY: what start opened.
        unsafe { abi::close_library(dos) };
    }
}

// SAFETY: must be called only once during runtime cleanup.
// NOTE: this is not guaranteed to run, for example when the program aborts.
pub unsafe fn cleanup() {}

/// `std::process::exit`: the program ends with `code`, from the main
/// task.
pub fn exit(code: i32) -> ! {
    if abi::find_self() != MAIN_TASK.load(Ordering::Acquire) {
        rtabort!("std::process::exit from a thread other than the main one");
    }
    // SAFETY: the entry's frame is below every frame of the main task's.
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
