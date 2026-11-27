//! std's threads on PowerOS: each a dos process (`sys::pal::threads`
//! starts it and waits for its end), on whichever core is free.
//!
//! Sleeping is exec's `WaitForAny` with a time limit and nothing to wait
//! for - the core is given away - then the system counter for what is
//! left of the last tick. The main task's sleep ends early for a thread's
//! exit (`sys::pal::exit`).

use crate::ffi::CStr;
use crate::io;
use crate::num::NonZero;
use crate::sys::pal::{abi, exit, threads};
use crate::thread::ThreadInit;
use crate::time::{Duration, Instant};

pub struct Thread(threads::Handle);

/// Rust's frames are wide; 128 KiB is what a thread gets unless told
/// otherwise (dos's own default is 8 KiB).
pub const DEFAULT_MIN_STACK_SIZE: usize = 128 * 1024;

impl Thread {
    // unsafe: see thread::Builder::spawn_unchecked for safety requirements
    pub unsafe fn new(stack: usize, init: Box<ThreadInit>) -> io::Result<Thread> {
        // dos copies the name; the process is called what the thread is.
        let name = init.handle.cname().map(|name| name.to_owned());
        let name: &CStr = name.as_deref().unwrap_or(c"Rust thread");
        let run = Box::new(move || {
            let rust_start = init.init();
            rust_start();
        });
        threads::spawn(stack, name, run).map(Thread)
    }

    pub fn join(self) {
        self.0.join()
    }
}

/// The process's number (`Task.id`), unique since the system started.
pub fn current_os_id() -> Option<u64> {
    // SAFETY: the caller's own Task.
    Some(unsafe { abi::task_id(abi::find_self()) } as u64)
}

pub fn set_name(_name: &CStr) {
    // The process was given the thread's name when it was started.
}

pub fn sleep(dur: Duration) {
    let deadline = Instant::now() + dur;
    let on_main = threads::on_main();
    if dur >= Duration::from_millis(1) {
        let mut never = abi::Waitable::new();
        let us = dur.as_micros().min((abi::WAIT_FOREVER - 1) as u128) as u64;
        // A waitable of its own, which nobody signals: the time limit is
        // what ends the wait - or, on the main task, a thread's exit.
        let waitables = [&raw mut never, exit::waitable()];
        // SAFETY: both there for the wait.
        unsafe { abi::wait_for_any(&waitables[..if on_main { 2 } else { 1 }], us) };
        if on_main {
            exit::if_asked();
        }
    }
    while Instant::now() < deadline {
        crate::hint::spin_loop();
    }
}

pub fn yield_now() {
    abi::delay(0);
}

pub fn available_parallelism() -> io::Result<NonZero<usize>> {
    NonZero::new(abi::core_count() as usize).ok_or(io::Error::UNSUPPORTED_PLATFORM)
}
