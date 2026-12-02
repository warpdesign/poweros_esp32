//! The net task: the one task std's socket calls are made on.
//!
//! A bsdsocket.library base is the task's that opened it: its descriptor
//! table, its error number, and a signal of that task's that its waits
//! use. A Rust socket goes from thread to thread and is used by several
//! at once, so std opens the library once, on a task of its own - "std
//! net", started by the first call - and makes every socket call there.
//! Its sockets never wait (FIONBIO): a call that would is kept, with the
//! socket and what it waits for, and made again when WaitSelect says the
//! socket is ready - or given up when its time is up. The task waits on
//! every socket and on its own signal, which a thread sends with a call,
//! in the one WaitSelect.
//!
//! **A call** is a job on the caller's stack, which the caller waits for:
//! the net task runs it with the base and why ([`Event`]), and it says
//! whether it is done or what it waits for ([`Step`]) - one socket, or
//! any of several (a poll, `std::os::poweros::net::Poller`); its answer
//! it keeps itself, where the caller finds it. A call may have a flag
//! another thread sets to have it run again ([`run_woken`]): a poll's
//! wake.
//!
//! **The program's end** ([`end`]) ends the task before the threads are
//! ended: the calls it still has are given up (`Event::Ending`), and the
//! library closed - every socket left with it. The main task does not
//! leave while it waits for a call (exit's `stay`), since the call writes
//! to its stack: a thread's `exit` has the call given up, and the main
//! task leaves once it is answered.

use crate::ffi::c_void;
use crate::io;
use crate::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use crate::sync::{Condvar, Mutex, MutexGuard};
use crate::sys::pal::futex::{futex_wait, futex_wake_at};
use crate::sys::pal::{abi, exit};
use crate::thread::{self, JoinHandle};
use crate::{mem, ptr};

/// Why the net task runs a job: its first time; its socket is ready for
/// what it waits for; its time is up; or the program is ending, or the
/// caller gave it up.
#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Event {
    First,
    Ready,
    TimedOut,
    Ending,
}

/// What a socket is waited for.
#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Interest {
    Read,
    Write,
}

/// What a job says when it has run: done, or waiting until socket `fd` is
/// ready, or until any of these is - a list the job keeps while it waits.
/// After `TimedOut` or `Ending` it is done whatever it says.
pub enum Step {
    Done,
    Wait(i32, Interest),
    WaitAny(*const [(i32, Interest)]),
}

pub type Job<'a> = dyn FnMut(abi::Base, Event) -> Step + Send + 'a;

/// A call: its job, when it is given up (uptime, µs), and whether it is
/// done - 1, a futex its caller waits on; and the flag that has it run
/// again, if it has one.
struct Call {
    job: *mut Job<'static>,
    deadline: Option<u64>,
    done: AtomicU32,
    give_up: AtomicBool,
    woken: *const AtomicBool,
}

#[derive(Clone, Copy)]
struct CallRef(*const Call);

// SAFETY: a call is the caller's, which waits until it is done; the net
// task alone runs its job meanwhile.
unsafe impl Send for CallRef {}

enum State {
    /// Not started yet.
    Idle,
    /// Being started; its starter tells the others when it is up.
    Starting,
    /// Up, on `task`, woken with `mask`.
    Running { task: usize, mask: u32 },
    /// It could not open the library.
    Failed,
    /// The program is ending, and the task has ended or is ending.
    Ended,
}

struct Shared {
    state: State,
    /// The calls handed in and not yet taken.
    queue: Vec<CallRef>,
    /// The program's end asks the task to end.
    stop: bool,
}

static SHARED: Mutex<Shared> = Mutex::new(Shared { state: State::Idle, queue: Vec::new(), stop: false });
static CHANGED: Condvar = Condvar::new();
static TASK: Mutex<Option<JoinHandle<()>>> = Mutex::new(None);

fn shared() -> MutexGuard<'static, Shared> {
    SHARED.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

/// What a call answers once the program is ending.
pub fn ending() -> io::Error {
    io::const_error!(io::ErrorKind::ConnectionAborted, "the program is ending")
}

fn no_library() -> io::Error {
    io::const_error!(io::ErrorKind::Unsupported, "bsdsocket.library could not be opened")
}

/// `job` run on the net task until it is done, given up at `deadline`.
pub fn run(deadline: Option<u64>, job: &mut Job<'_>) -> io::Result<()> {
    run_call(deadline, ptr::null(), job)
}

/// `job` run as [`run`] does, and run again (`Event::Ready`) while it
/// waits once `woken` is set and [`wake`] called: the job looks at the
/// flag itself.
pub fn run_woken(deadline: Option<u64>, woken: &AtomicBool, job: &mut Job<'_>) -> io::Result<()> {
    run_call(deadline, woken, job)
}

fn run_call(deadline: Option<u64>, woken: *const AtomicBool, job: &mut Job<'_>) -> io::Result<()> {
    let _stay = exit::stay();
    // SAFETY: only the lifetime goes - this waits until the job is done,
    // and the net task does not touch it after.
    let job: *mut Job<'static> = unsafe { mem::transmute::<*mut Job<'_>, *mut Job<'static>>(job) };
    let call = Call { job, deadline, done: AtomicU32::new(0), give_up: AtomicBool::new(false), woken };
    hand(&call)?;
    // The futex's wait on the main task ends at a thread's exit too (a
    // parker's would wait again): then the call is given up, and waited
    // for a tick at a time, since that wait now ends at once.
    let mut gave_up = false;
    while call.done.load(Ordering::Acquire) == 0 {
        if !gave_up && exit::asked() {
            gave_up = true;
            call.give_up.store(true, Ordering::Release);
            wake();
        }
        if gave_up {
            abi::delay(1);
        } else {
            futex_wait(&call.done, 0, None);
        }
    }
    Ok(())
}

/// The call queued on the net task, started first if it is not yet.
fn hand(call: &Call) -> io::Result<()> {
    let mut held = shared();
    loop {
        match held.state {
            State::Running { task, mask } => {
                held.queue.push(CallRef(call));
                // SAFETY: the net task, which is there while the state
                // says it runs - it says it has ended under the lock.
                unsafe { abi::signal(task as *mut c_void, mask) };
                return Ok(());
            }
            State::Idle => {
                held.state = State::Starting;
                drop(held);
                let started = thread::Builder::new().name("std net".into()).stack_size(64 * 1024).spawn(serve);
                held = shared();
                match started {
                    Ok(handle) => *TASK.lock().unwrap_or_else(|poisoned| poisoned.into_inner()) = Some(handle),
                    Err(error) => {
                        held.state = State::Idle;
                        CHANGED.notify_all();
                        return Err(error);
                    }
                }
            }
            State::Starting => held = CHANGED.wait(held).unwrap_or_else(|poisoned| poisoned.into_inner()),
            State::Failed => return Err(no_library()),
            State::Ended => return Err(ending()),
        }
    }
}

/// The net task woken, to look at its calls again.
pub fn wake() {
    let held = shared();
    if let State::Running { task, mask } = held.state {
        // SAFETY: as in `hand`.
        unsafe { abi::signal(task as *mut c_void, mask) };
    }
}

/// The program's end, on the main task, before the threads are ended: the
/// net task's calls given up, its library closed, and the task ended.
pub fn end() {
    let mut held = shared();
    loop {
        match held.state {
            State::Starting => held = CHANGED.wait(held).unwrap_or_else(|poisoned| poisoned.into_inner()),
            State::Running { task, mask } => {
                held.stop = true;
                // SAFETY: as in `hand`.
                unsafe { abi::signal(task as *mut c_void, mask) };
                break;
            }
            _ => break,
        }
    }
    drop(held);
    let task = TASK.lock().unwrap_or_else(|poisoned| poisoned.into_inner()).take();
    if let Some(task) = task {
        let _ = task.join();
    }
    shared().state = State::Ended;
}

/// A call that waits for its socket (`one`), or for any of its sockets
/// (`any`, the job's list).
#[derive(Clone, Copy)]
struct Pending {
    call: CallRef,
    one: [(i32, Interest); 1],
    any: Option<*const [(i32, Interest)]>,
}

impl Pending {
    /// The sockets it waits for.
    fn each(&self) -> &[(i32, Interest)] {
        match self.any {
            // SAFETY: the job's list, which it keeps while it waits.
            Some(list) => unsafe { &*list },
            None => &self.one,
        }
    }
}

/// The net task: the library opened on it, and its signal.
fn serve() {
    // SAFETY: a library, by its name.
    let base = unsafe { abi::open_library(abi::BSDSOCKET_NAME, 1) };
    let signal = if base.is_null() { -1 } else { abi::alloc_signal() };
    if signal < 0 {
        if !base.is_null() {
            // SAFETY: opened above.
            unsafe { abi::close_library(base) };
        }
        shared().state = State::Failed;
        CHANGED.notify_all();
        return;
    }
    // Ctrl-C is the program's to take, not the net task's waits'; and as
    // many sockets as a set holds.
    let tags = [
        abi::TagItem { tag: abi::sbtm_setval(abi::SBTC_BREAKMASK), data: 0 },
        abi::TagItem { tag: abi::sbtm_setval(abi::SBTC_DTABLESIZE), data: abi::FD_SETSIZE },
        abi::TagItem { tag: abi::TAG_DONE, data: 0 },
    ];
    // SAFETY: the base, and tags ending in TAG_DONE.
    unsafe { abi::socket_base_tag_list(base, tags.as_ptr()) };
    let mask = 1u32 << signal;
    shared().state = State::Running { task: abi::find_self() as usize, mask };
    CHANGED.notify_all();
    let mut net = Net { base, mask, pending: Vec::new() };
    net.serve();
    // SAFETY: opened above; every socket still open closes with it.
    unsafe { abi::close_library(base) };
    abi::free_signal(signal);
}

struct Net {
    base: abi::Base,
    mask: u32,
    pending: Vec<Pending>,
}

impl Net {
    fn serve(&mut self) {
        loop {
            let new = {
                let mut held = shared();
                if held.stop {
                    held.state = State::Ended;
                    let left = mem::take(&mut held.queue);
                    drop(held);
                    for call in left {
                        self.finish(call, Event::Ending);
                    }
                    for pending in mem::take(&mut self.pending) {
                        self.finish(pending.call, Event::Ending);
                    }
                    return;
                }
                mem::take(&mut held.queue)
            };
            for call in new {
                self.step(call, Event::First);
            }
            // The calls given up, and the ones out of time.
            let now = abi::uptime_us();
            let mut at = 0;
            while at < self.pending.len() {
                let pending = self.pending[at];
                // SAFETY: a call not done yet, its caller waiting.
                let call = unsafe { &*pending.call.0 };
                // SAFETY: the caller's flag, there while its call is.
                let woken = !call.woken.is_null() && unsafe { (*call.woken).load(Ordering::Acquire) };
                let event = if call.give_up.load(Ordering::Acquire) {
                    Some(Event::Ending)
                } else if call.deadline.is_some_and(|deadline| deadline <= now) {
                    Some(Event::TimedOut)
                } else if woken {
                    Some(Event::Ready)
                } else {
                    None
                };
                match event {
                    Some(Event::Ready) => {
                        self.pending.swap_remove(at);
                        self.step(pending.call, Event::Ready);
                    }
                    Some(event) => {
                        self.pending.swap_remove(at);
                        self.finish(pending.call, event);
                    }
                    None => at += 1,
                }
            }
            // One wait on every socket waited for, the first deadline and
            // the task's signal.
            let mut read = abi::FdSet::new();
            let mut write = abi::FdSet::new();
            let mut count = 0;
            let mut until: Option<u64> = None;
            for pending in &self.pending {
                for &(fd, interest) in pending.each() {
                    match interest {
                        Interest::Read => read.set(fd),
                        Interest::Write => write.set(fd),
                    }
                    count = count.max(fd + 1);
                }
                // SAFETY: as above.
                if let Some(deadline) = unsafe { (*pending.call.0).deadline } {
                    until = Some(until.map_or(deadline, |until| until.min(deadline)));
                }
            }
            let mut time = until.map(|deadline| {
                let us = deadline.saturating_sub(now);
                abi::TimeVal { secs: (us / 1_000_000).min(u32::MAX as u64) as u32, micro: (us % 1_000_000) as u32 }
            });
            let timeout = time.as_mut().map_or(ptr::null_mut(), |time| time as *mut abi::TimeVal);
            let mut signals = self.mask;
            // SAFETY: the base, its sets and its time.
            let ready = unsafe { abi::wait_select(self.base, count, &mut read, &mut write, timeout, &mut signals) };
            if ready == 0 {
                continue;
            }
            // The calls whose socket is ready - every one, if the sets
            // were refused, each to find out why by itself.
            let mut at = 0;
            let mut again = Vec::new();
            while at < self.pending.len() {
                let pending = self.pending[at];
                let is_ready = |&(fd, interest): &(i32, Interest)| if interest == Interest::Read { read.has(fd) } else { write.has(fd) };
                if ready < 0 || pending.each().iter().any(is_ready) {
                    again.push(self.pending.swap_remove(at));
                } else {
                    at += 1;
                }
            }
            for pending in again {
                self.step(pending.call, Event::Ready);
            }
        }
    }

    /// `call`'s job run for `event`: done, or kept until its socket is
    /// ready.
    fn step(&mut self, call: CallRef, event: Event) {
        // SAFETY: a call not done yet, its caller waiting.
        let given_up = unsafe { (*call.0).give_up.load(Ordering::Acquire) };
        if given_up {
            return self.finish(call, Event::Ending);
        }
        // SAFETY: as above; only the net task runs the job.
        let job = unsafe { &mut *(*call.0).job };
        let in_set = |fd: i32| (0..abi::FD_SETSIZE as i32).contains(&fd);
        match job(self.base, event) {
            Step::Wait(fd, interest) if in_set(fd) => {
                self.pending.push(Pending { call, one: [(fd, interest)], any: None });
            }
            // SAFETY: the job's list, which it keeps while it waits.
            Step::WaitAny(list) if unsafe { &*list }.iter().all(|&(fd, _)| in_set(fd)) => {
                self.pending.push(Pending { call, one: [(-1, Interest::Read)], any: Some(list) });
            }
            Step::Wait(..) | Step::WaitAny(..) => self.finish(call, Event::Ending),
            Step::Done => done(call),
        }
    }

    /// `call`'s job run a last time, for `event`, and the call done.
    fn finish(&mut self, call: CallRef, event: Event) {
        // SAFETY: as in `step`.
        let job = unsafe { &mut *(*call.0).job };
        let _ = job(self.base, event);
        done(call);
    }
}

/// `call` done, and its caller woken - the last the net task does with it:
/// once `done` is set the call may be gone, so the wake is by its
/// futex's address alone.
fn done(call: CallRef) {
    // SAFETY: a call not done yet, its caller waiting until `done` is set.
    let done = unsafe { &(*call.0).done };
    let address = done.as_ptr().addr();
    done.store(1, Ordering::Release);
    futex_wake_at(address);
}
