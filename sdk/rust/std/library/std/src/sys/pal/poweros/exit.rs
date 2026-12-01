//! `std::process::exit` from a thread other than the main one.
//!
//! The program ends in the main frame, on the main task (`mod.rs`), so a
//! thread that exits has the main task go there: it keeps the code,
//! signals a waitable the main task's waits include, and raises the main
//! task's exception, again and again until the main task has gone - each
//! is a chance for the main task to leave from where it is. The thread
//! itself goes no further: the program's end ends it, as every thread
//! still running. A task std did not start that exits is ended at once,
//! by a thread of std's that asks in its place ([`end_asker`]): the main
//! task may be waiting for it in a library - its end message, at a
//! `poweros` crate join, which answers then. One that calls `exit` while
//! another task is ending the program waits forever.
//!
//! **Where the main task may leave.** Leaving is putting the stack back
//! where the main frame left it, so whatever the main task was doing is
//! dropped. That is right in the program's own code - `exit` on the main
//! task does no more - and wrong in a library's: a semaphore it holds, a
//! request it waits on, a record of its own on exec's lists would be left
//! behind. So it leaves from two places only:
//!
//! - **std's own waits** (a futex's, `sleep`'s): they wait on the exit
//!   waitable too, and once the wait is over - nothing of it left on any
//!   list - they leave ([`if_asked`]).
//! - **the exception**, when it interrupted the program's own code: where
//!   the main task was, the return address it holds and every return
//!   address up its frames to the main frame are the program's
//!   (`eh::code`), and no thread is being started. Anywhere else - in
//!   `Wait`, which runs exceptions itself, or in a library's code - the
//!   exception does nothing, and the next one may find the task back in
//!   its own code.
//!
//! A main task waiting in a library - reading the console, say - leaves
//! once that call has returned. So does one waiting for a call it handed
//! to another task, which writes to its stack until it answers - std's
//! network calls ([`stay`]): it has the call given up, and leaves once it
//! is answered.
//!
//! **Where the main task was.** exec runs a task's exception on the
//! task's stack, right below the frame the interrupt saved there
//! (src/arch/a64psci/context.zig's `pushException`), with a chain of frame
//! records of its own that starts at zero. So the exception code walks its
//! own records up to that zero, and above it finds the saved frame
//! (trap.zig's `Frame`: the 32 registers, then the return address and the
//! saved state; 816 bytes), known by what it holds: its stack pointer is
//! the address just past it, and the state is EL1's. In `Wait` the chain
//! goes on up to the main frame, without a zero, and nothing is found.

use crate::boxed::Box;
use crate::cell::UnsafeCell;
use crate::ffi::c_void;
use crate::ptr;
use crate::sync::atomic::{AtomicI32, AtomicPtr, AtomicU32, Ordering};
use crate::sys::pal::{abi, eh, threads};

/// Where the program is: running; asked to end by a thread, with
/// [`CODE`]; ending in the main frame, which nothing changes any more.
const RUNNING: u32 = 0;
const ASKED: u32 = 1;
const ENDING: u32 = 2;

static STATE: AtomicU32 = AtomicU32::new(RUNNING);
static CODE: AtomicI32 = AtomicI32::new(0);
/// The task that asked, when it is not a thread std started: the
/// program's end ends it ([`end_asker`]), as `threads::end_all` ends
/// those.
static ASKER: AtomicPtr<c_void> = AtomicPtr::new(ptr::null_mut());

/// The waitable std's waits on the main task include: signalled once,
/// when a thread asks the program to end, and never reset.
struct ExitWaitable(UnsafeCell<abi::Waitable>);
// SAFETY: exec's, signalled and read by exec.
unsafe impl Sync for ExitWaitable {}
static EXIT: ExitWaitable = ExitWaitable(UnsafeCell::new(abi::Waitable::new()));

/// The main task's exception: its signal's mask (0 for none), and the
/// exception code and data it had before, to hand other signals to and to
/// put back.
static MASK: AtomicU32 = AtomicU32::new(0);
struct Previous(UnsafeCell<(Option<abi::ExceptFn>, *mut c_void)>);
// SAFETY: written by the main task before its exception is on, and after
// it is off; read by that exception.
unsafe impl Sync for Previous {}
static PREVIOUS: Previous = Previous(UnsafeCell::new((None, ptr::null_mut())));

/// The main task's exception made ready, on the main task, before `main`.
/// Without a signal free for it, a thread's exit waits for the main task
/// in std's waits only.
pub fn init(main_task: *mut c_void) {
    let signal = abi::alloc_signal();
    if signal < 0 {
        return;
    }
    let mask = 1u32 << signal;
    // SAFETY: the main task's own Task and exception, its signal not yet
    // one that raises it.
    unsafe {
        *PREVIOUS.0.get() = abi::task_except(main_task);
        abi::set_task_except(main_task, Some(on_exception), ptr::null_mut());
        MASK.store(mask, Ordering::Release);
        abi::set_except(mask, mask);
    }
}

/// The main task's exception put back as it was, its signal given back:
/// in the main frame, at the program's end.
pub fn restore(main_task: *mut c_void) {
    let mask = MASK.swap(0, Ordering::AcqRel);
    if mask == 0 {
        return;
    }
    // SAFETY: the main task's own, as init set it; its signal off first,
    // so the exception code is not run while it changes.
    unsafe {
        abi::set_except(0, mask);
        let (code, data) = *PREVIOUS.0.get();
        abi::set_task_except(main_task, code, data);
    }
    abi::set_signal(0, mask);
    abi::free_signal(mask.trailing_zeros() as i8);
}

/// The program's end has begun, in the main frame, with `code`: the code
/// it ends with - a thread's, if one asked first.
pub fn ending(code: i32) -> i32 {
    match STATE.swap(ENDING, Ordering::AcqRel) {
        ASKED => CODE.load(Ordering::Acquire),
        _ => code,
    }
}

/// The task that asked the program to end ended, if it is one std did not
/// start and it has not been: by the thread asking in its place, or in
/// the main frame, at the program's end, after the threads.
pub fn end_asker() {
    let asker = ASKER.swap(ptr::null_mut(), Ordering::AcqRel);
    if !asker.is_null() {
        // SAFETY: a task that asked, which goes no further than waiting
        // for this: its Task is there.
        unsafe { abi::kill_task(asker) };
    }
}

/// The exit waitable, for a wait on the main task to include.
pub fn waitable() -> *mut abi::Waitable {
    EXIT.0.get()
}

/// Whether a thread has asked the program to end.
pub fn asked() -> bool {
    STATE.load(Ordering::Acquire) == ASKED
}

/// How many calls the main task waits for that another task answers, on
/// its stack: it leaves from nowhere until they are.
static STAYING: AtomicU32 = AtomicU32::new(0);

/// A call the caller hands to another task, which writes to the caller's
/// stack until it answers: on the main task, it does not leave until the
/// guard goes - and then does, if it was asked to meanwhile.
pub struct Stay(bool);

pub fn stay() -> Stay {
    let on_main = threads::on_main();
    if on_main {
        STAYING.fetch_add(1, Ordering::AcqRel);
    }
    Stay(on_main)
}

impl Drop for Stay {
    fn drop(&mut self) {
        if self.0 && STAYING.fetch_sub(1, Ordering::AcqRel) == 1 {
            if_asked();
        }
    }
}

/// On the main task, at a point it may leave from: the program ends here,
/// if a thread has asked it to.
pub fn if_asked() {
    if STATE.load(Ordering::Acquire) == ASKED && threads::on_main() && STAYING.load(Ordering::Acquire) == 0 {
        // SAFETY: the main task, in its own code, holding nothing.
        unsafe { super::leave(CODE.load(Ordering::Acquire)) }
    }
}

/// `std::process::exit` on any task but the main one.
pub fn exit_elsewhere(code: i32) -> ! {
    if STATE.compare_exchange(RUNNING, ASKED, Ordering::AcqRel, Ordering::Acquire).is_ok() {
        CODE.store(code, Ordering::Release);
        // SAFETY: exec's waitable, there as long as the program.
        unsafe { abi::signal_waitable(waitable()) };
        let me = abi::find_self();
        if threads::is_thread(me) {
            ask_main();
        } else {
            // A task std did not start may be what the main task waits for
            // in a library - its end message, at a `poweros` crate join -
            // where it cannot leave: a thread of std's asks in its place,
            // and ends this task first.
            ASKER.store(me, Ordering::Release);
            let stand_in = Box::new(|| {
                end_asker();
                ask_main();
            });
            if threads::spawn(16 * 1024, c"std exit", stand_in).is_err() {
                ask_main();
            }
        }
    }
    // Another task is ending the program, or the program is ending: this
    // one waits to be ended with it.
    loop {
        pause(abi::WAIT_FOREVER);
    }
}

/// The main task's exception raised, until the program is ending: each one
/// finds it somewhere, and the first that finds it in its own code ends
/// the program.
fn ask_main() {
    let main = threads::main_task();
    let mut pause_us = 1_000;
    while STATE.load(Ordering::Acquire) == ASKED {
        let mask = MASK.load(Ordering::Acquire);
        if mask != 0 {
            // SAFETY: the main task, which is there until the program has
            // ended.
            unsafe { abi::signal(main, mask) };
        }
        pause(pause_us);
        pause_us = (pause_us * 2).min(16_000);
    }
}

/// `us` microseconds of waiting for nothing.
fn pause(us: u64) {
    let mut never = abi::Waitable::new();
    // SAFETY: a waitable of its own, which nobody signals.
    unsafe { abi::wait_for(&mut never, us) };
}

/// The main task's exception code: for its own signal, the program ends
/// if it is asked to and the task was in its own code; other signals go to
/// the code that was there before.
unsafe extern "C" fn on_exception(signals: u32, _data: *mut c_void) -> u32 {
    let mask = MASK.load(Ordering::Acquire);
    let mut enable = 0;
    let others = signals & !mask;
    if others != 0 {
        // SAFETY: what the task had, with its own data.
        let (code, data) = unsafe { *PREVIOUS.0.get() };
        if let Some(code) = code {
            // SAFETY: the task's own exception code, for its signals.
            enable |= unsafe { code(others, data) };
        }
    }
    if signals & mask != 0 {
        if STATE.load(Ordering::Acquire) == ASKED && may_leave() {
            // SAFETY: the main task, interrupted in its own code: what it
            // was doing is dropped, as `exit` there would drop it.
            unsafe { super::leave(CODE.load(Ordering::Acquire)) }
        }
        enable |= mask;
    }
    enable
}

/// The saved frame's size, and where it keeps x29, x30, the stack
/// pointer, the return address and the saved state (trap.zig's `Frame`).
const FRAME_SIZE: usize = 816;
const FRAME_X29: usize = 29 * 8;
const FRAME_X30: usize = 30 * 8;
const FRAME_SP: usize = 31 * 8;
const FRAME_ELR: usize = 32 * 8;
const FRAME_SPSR: usize = 33 * 8;
/// The saved state's mode: EL1, on its own stack pointer.
const SPSR_EL1H: usize = 0b0101;

/// Whether the main task, its exception running, was interrupted in the
/// program's own code - in no library, starting no thread and waiting
/// for no call another task answers.
#[inline(never)]
fn may_leave() -> bool {
    if threads::spawning() || STAYING.load(Ordering::Acquire) != 0 {
        return false;
    }
    let Some(frame) = interrupted() else { return false };
    let code = eh::code();
    let main = super::main_frame_record();
    // SAFETY: a frame `interrupted` found below the main frame, on the
    // main task's stack.
    let word = |at: usize| unsafe { (at as *const usize).read() };
    if !code.contains(&word(frame + FRAME_ELR)) || !code.contains(&word(frame + FRAME_X30)) {
        return false;
    }
    // Every frame record above it, up to the main frame's, the program's.
    let mut record = word(frame + FRAME_X29);
    let low = word(frame + FRAME_SP);
    for _ in 0..4096 {
        if record == main {
            return true;
        }
        if record < low || record > main || record % 8 != 0 || !code.contains(&word(record + 8)) {
            return false;
        }
        let next = word(record);
        if next <= record {
            return false;
        }
        record = next;
    }
    false
}

/// The frame the interrupt saved, from the exception code's own frames;
/// none when the exception runs in `Wait`, or nothing is found that is
/// one.
#[inline(always)]
fn interrupted() -> Option<usize> {
    let main = super::main_frame_record();
    let mut record: usize;
    // SAFETY: the frame pointer, read.
    unsafe { crate::arch::asm!("mov {}, x29", out(reg) record, options(nomem, nostack, preserves_flags)) };
    // SAFETY: frame records of the exception's, on the main task's stack,
    // below the main frame.
    let word = |at: usize| unsafe { (at as *const usize).read() };
    // The exception's records, up to the first, which exec started at 0.
    let mut depth = 0;
    loop {
        if record == 0 || record % 8 != 0 || record >= main || depth == 16 {
            return None;
        }
        let next = word(record);
        if next == 0 {
            break;
        }
        if next <= record {
            return None;
        }
        record = next;
        depth += 1;
    }
    // The saved frame, a little above it: its stack pointer is the address
    // just past it.
    let mut at = (record + 16).next_multiple_of(16);
    while at < record + 2048 && at + FRAME_SIZE <= main {
        if word(at + FRAME_SP) == at + FRAME_SIZE && word(at + FRAME_SPSR) & 0xF == SPSR_EL1H {
            return Some(at);
        }
        at += 16;
    }
    None
}
