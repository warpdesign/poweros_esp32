//! The threads std starts: each a dos process of its own, and what std
//! keeps for it.
//!
//! **A thread's block.** Every thread std knows has a block: its
//! thread-locals' table (`sys::thread_local::key`), the node it waits on a
//! futex with (`sys::sync::futex`), and for a thread std started, what it
//! runs and how its end is told. The main task's block is a static; a
//! started thread's is allocated, and its process's `tc_UserData` points
//! at it. The block names its task first: a task whose `tc_UserData`
//! points at a block that does not name it is not std's ([`current`]).
//!
//! **Starting** ([`spawn`]) is dos's `CreateNewProc`, with the program's
//! input, output and error output lent, not closed by the thread. The
//! process starts at [`entry`], which runs the closure, then the
//! thread-locals' destructors, and says it has ended (`ended`, a futex a
//! join waits on).
//!
//! **The program's end.** A thread's process still runs the program's
//! code for a few instructions after it has ended, so every process is
//! started with an end message (`NP_EndMsg`), which exec replies to the
//! main task's port ([`REAPER`]) once nothing runs on its stack. The
//! program's end ([`end_all`]) waits for every one: only then may its code
//! be unloaded. A thread still running then is ended with `KillTask`, as a
//! process's end ends its threads elsewhere.
//!
//! **A block's life.** A block is held by the thread's handle and by its
//! end message: whichever lets go last frees it. A join waits for
//! `ended`, then lets go; the end message is taken off the port
//! ([`reap`]) when the next thread is started, or at the program's end.
//!
//! **A task std did not start** - one the `poweros` crate started, say -
//! gets a block the first time it takes a thread-local: one made for it,
//! on a list of its own, known by the task and its number (`Task.id`,
//! never given to another task), since its `tc_UserData` is not std's to
//! use. Its thread-locals' destructors are not run, as the main task's
//! are not: std does not see it end. A block whose task has gone is freed
//! when the next such task's is made, the values in it left to the
//! program's memory, which goes when the program ends.

use crate::alloc::{GlobalAlloc, Layout, System};
use crate::cell::UnsafeCell;
use crate::ffi::{CStr, c_void};
use crate::io;
use crate::ptr;
use crate::sync::atomic::{AtomicBool, AtomicPtr, AtomicU32, AtomicUsize, Ordering};
use crate::sys::pal::abi;
use crate::sys::pal::futex::{Waiter, futex_wait, futex_wake_all};

/// A thread's thread-locals: a value for each key, `len` of them, the
/// rest null. Only its own thread reads and writes it.
pub struct Tls {
    pub slots: *mut *mut u8,
    pub len: usize,
}

/// Where a thread started by std is.
const STARTING: u32 = 0;
const RUNNING: u32 = 1;
const ENDING: u32 = 2;
const KILLED: u32 = 3;

/// What std keeps for a thread.
#[repr(C)]
pub struct Block {
    /// The task, once it runs: written first thing by the thread itself.
    owner: AtomicPtr<c_void>,
    pub tls: UnsafeCell<Tls>,
    pub waiter: UnsafeCell<Waiter>,

    // A started thread's only.
    end_msg: abi::Message,
    run: UnsafeCell<Option<Box<dyn FnOnce() + Send>>>,
    /// Its process, written once CreateNewProc has answered.
    task: UnsafeCell<*mut c_void>,
    state: AtomicU32,
    /// 1 once its code - the closure and the thread-locals' destructors -
    /// has run: the futex a join waits on.
    ended: AtomicU32,
    /// The handle's hold and the end message's.
    holds: AtomicUsize,
    /// On the list of threads still running, under `LIVE`.
    next: UnsafeCell<*mut Block>,
    prev: UnsafeCell<*mut Block>,
    linked: UnsafeCell<bool>,
    reaped: UnsafeCell<bool>,
}

// SAFETY: what is shared is atomic or under `LIVE`'s lock; the rest is the
// owner's.
unsafe impl Sync for Block {}

impl Block {
    const fn new() -> Block {
        Block {
            owner: AtomicPtr::new(ptr::null_mut()),
            tls: UnsafeCell::new(Tls { slots: ptr::null_mut(), len: 0 }),
            waiter: UnsafeCell::new(Waiter::new()),
            end_msg: abi::Message { node: [0; 4], reply_port: ptr::null_mut(), length: 0, pad: [0; 6] },
            run: UnsafeCell::new(None),
            task: UnsafeCell::new(ptr::null_mut()),
            state: AtomicU32::new(STARTING),
            ended: AtomicU32::new(0),
            holds: AtomicUsize::new(2),
            next: UnsafeCell::new(ptr::null_mut()),
            prev: UnsafeCell::new(ptr::null_mut()),
            linked: UnsafeCell::new(false),
            reaped: UnsafeCell::new(false),
        }
    }
}

/// The main task's block.
static MAIN: Block = Block::new();

/// The port the end messages come back to: the main task's.
pub static REAPER: AtomicPtr<c_void> = AtomicPtr::new(ptr::null_mut());

/// The threads started and not yet reaped, and the list of them, under
/// one lock.
struct Live {
    lock: UnsafeCell<abi::Lock>,
    head: UnsafeCell<*mut Block>,
}
// SAFETY: under its lock.
unsafe impl Sync for Live {}
static LIVE: Live = Live { lock: UnsafeCell::new(abi::Lock([0; 56])), head: UnsafeCell::new(ptr::null_mut()) };
static LIVE_COUNT: AtomicUsize = AtomicUsize::new(0);
/// Threads being started now, and whether the program is ending: no
/// thread starts once it is.
static SPAWNING: AtomicUsize = AtomicUsize::new(0);
static PROGRAM_ENDING: AtomicBool = AtomicBool::new(false);

/// The blocks of tasks std did not start, under their lock.
struct Foreign {
    lock: UnsafeCell<abi::Lock>,
    head: UnsafeCell<*mut Stranger>,
}
// SAFETY: under its lock.
unsafe impl Sync for Foreign {}
static FOREIGN: Foreign = Foreign { lock: UnsafeCell::new(abi::Lock([0; 56])), head: UnsafeCell::new(ptr::null_mut()) };

/// A task std did not start: its block, and which task it is.
struct Stranger {
    block: Block,
    task: *mut c_void,
    id: u32,
    next: *mut Stranger,
}

/// Made ready by the entry, on the main task, before `main`: false when
/// there is no port for the end messages.
pub fn init(main_task: *mut c_void) -> bool {
    MAIN.owner.store(main_task, Ordering::Release);
    // SAFETY: the locks' own memory, once, before any thread.
    unsafe {
        abi::init_lock(LIVE.lock.get(), c"std threads", abi::LOCKORDER_DRIVER);
        abi::init_lock(FOREIGN.lock.get(), c"std tasks", abi::LOCKORDER_DRIVER);
    }
    let port = abi::create_msg_port();
    REAPER.store(port, Ordering::Release);
    !port.is_null()
}

/// Whether the caller is the main task.
pub fn on_main() -> bool {
    MAIN.owner.load(Ordering::Relaxed) == abi::find_self()
}

/// The main task.
pub fn main_task() -> *mut c_void {
    MAIN.owner.load(Ordering::Relaxed)
}

/// Whether a thread is being started now, by any task.
pub fn spawning() -> bool {
    SPAWNING.load(Ordering::SeqCst) != 0
}

/// The calling task's block if std started it, or it is the main task's;
/// none for another task.
pub fn own() -> Option<&'static Block> {
    started(abi::find_self())
}

/// `task`'s block if it is the main task or one std started.
fn started(task: *mut c_void) -> Option<&'static Block> {
    if MAIN.owner.load(Ordering::Relaxed) == task {
        return Some(&MAIN);
    }
    // SAFETY: a Task that exists. A thread std started has its block
    // there, which names it. What another task has there is read for one
    // word when it can be a pointer - word-aligned and past the first
    // page, which is never memory - and is not it.
    unsafe {
        let block = abi::task_user_data(task) as *const Block;
        if block.addr() < 4096 || !block.is_aligned() {
            return None;
        }
        if (*block).owner.load(Ordering::Relaxed) == task { Some(&*block) } else { None }
    }
}

/// Whether `task` is a thread std started.
pub fn is_thread(task: *mut c_void) -> bool {
    task != main_task() && started(task).is_some()
}

/// The calling task's block, whichever task it is: for a task std did not
/// start, the one made for it; none when there is no memory for that.
pub fn current() -> Option<&'static Block> {
    let me = abi::find_self();
    started(me).or_else(|| stranger(me))
}

/// The block of `me`, a task std did not start: found, or made.
///
/// The pool is not used under the list's spinlock - `AllocPooled` and
/// `FreePooled` take the pool's semaphore, which may wait - so a block is
/// made with the lock let go, and the blocks of tasks that have gone are
/// freed after it. Only `me` makes a block for `me`, so none is made for
/// it in between.
#[cold]
fn stranger(me: *mut c_void) -> Option<&'static Block> {
    // SAFETY: the caller's own Task.
    let id = unsafe { abi::task_id(me) };
    let gone = {
        let _held = Held::take(&FOREIGN.lock);
        // SAFETY: the lock is held; the list's nodes are there until they
        // are taken off it, under it.
        unsafe {
            let mut at = *FOREIGN.head.get();
            while !at.is_null() {
                if (*at).task == me && (*at).id == id {
                    return Some(&(*at).block);
                }
                at = (*at).next;
            }
            unlink_gone()
        }
    };
    // SAFETY: nodes taken off the list, no one else's any more.
    unsafe { free_gone(gone) };
    // SAFETY: a node's layout; it is written before anything reads it.
    let node = unsafe { System.alloc(Layout::new::<Stranger>()) }.cast::<Stranger>();
    if node.is_null() {
        return None;
    }
    let _held = Held::take(&FOREIGN.lock);
    // SAFETY: the node just allocated; the lock is held.
    unsafe {
        node.write(Stranger { block: Block::new(), task: me, id, next: *FOREIGN.head.get() });
        (*node).block.owner.store(me, Ordering::Relaxed);
        *FOREIGN.head.get() = node;
        Some(&(*node).block)
    }
}

/// The nodes of tasks that have gone taken off the list, and handed back
/// as a list of their own, for [`free_gone`]. Under the lock.
///
/// A task has gone when its Task no longer holds its number, or says it
/// was taken away: the memory stays readable, freed or not, and a number
/// is never another task's, so a task still there is never taken for
/// gone. (Asking exec for the number would miss one moving from one
/// core's lists to another's.) One that has gone and left its Task as it
/// was - killed - keeps its block.
unsafe fn unlink_gone() -> *mut Stranger {
    let mut gone: *mut Stranger = ptr::null_mut();
    // SAFETY: the caller's - the lock held.
    unsafe {
        let mut link: *mut *mut Stranger = FOREIGN.head.get();
        while !(*link).is_null() {
            let node = *link;
            let task = (*node).task;
            let state = abi::task_state(task);
            if abi::task_id(task) == (*node).id && state != abi::TS_REMOVED && state != abi::TS_INVALID {
                link = &raw mut (*node).next;
                continue;
            }
            *link = (*node).next;
            (*node).next = gone;
            gone = node;
        }
    }
    gone
}

/// The nodes [`unlink_gone`] took off freed, with their thread-locals'
/// tables: what the values in them hold stays in the program's memory.
/// With the lock let go.
unsafe fn free_gone(mut gone: *mut Stranger) {
    // SAFETY: the caller's - nodes on no list, which nobody else reads.
    unsafe {
        while !gone.is_null() {
            let node = gone;
            gone = (*node).next;
            let Tls { slots, len } = *(*node).block.tls.get();
            if len > 0 {
                System.dealloc(slots.cast(), Layout::array::<*mut u8>(len).unwrap_unchecked());
            }
            ptr::drop_in_place(node);
            System.dealloc(node.cast(), Layout::new::<Stranger>());
        }
    }
}

/// A lock taken, for as long as the guard is.
struct Held(&'static UnsafeCell<abi::Lock>);

impl Held {
    fn take(lock: &'static UnsafeCell<abi::Lock>) -> Held {
        // SAFETY: made ready by init.
        unsafe { abi::acquire_lock(lock.get()) };
        Held(lock)
    }
}

impl Drop for Held {
    fn drop(&mut self) {
        // SAFETY: taken by `take`.
        unsafe { abi::release_lock(self.0.get()) };
    }
}

fn lock() {
    // SAFETY: made ready by init.
    unsafe { abi::acquire_lock(LIVE.lock.get()) }
}

fn unlock() {
    // SAFETY: taken by lock.
    unsafe { abi::release_lock(LIVE.lock.get()) }
}

/// Puts `block` on the list, unless its end has been reaped already.
/// Under the lock.
unsafe fn link(block: *mut Block) {
    // SAFETY: the caller's - the lock held, a live block.
    unsafe {
        if *(*block).reaped.get() {
            return;
        }
        let head = *LIVE.head.get();
        *(*block).next.get() = head;
        *(*block).prev.get() = ptr::null_mut();
        if !head.is_null() {
            *(*head).prev.get() = block;
        }
        *LIVE.head.get() = block;
        *(*block).linked.get() = true;
    }
}

/// Takes `block` off the list, if it is on it. Under the lock.
unsafe fn unlink(block: *mut Block) {
    // SAFETY: the caller's - the lock held, a live block.
    unsafe {
        if !*(*block).linked.get() {
            return;
        }
        let (next, prev) = (*(*block).next.get(), *(*block).prev.get());
        if prev.is_null() { *LIVE.head.get() = next } else { *(*prev).next.get() = next }
        if !next.is_null() {
            *(*next).prev.get() = prev;
        }
        *(*block).linked.get() = false;
    }
}

/// One of `block`'s two holds let go: the last frees it.
unsafe fn release(block: *mut Block) {
    // SAFETY: the caller's - a hold of its own.
    unsafe {
        if (*block).holds.fetch_sub(1, Ordering::Release) != 1 {
            return;
        }
        crate::sync::atomic::fence(Ordering::Acquire);
        ptr::drop_in_place(block);
        System.dealloc(block.cast(), Layout::new::<Block>());
    }
}

/// The block whose end message `msg` is.
fn block_of(msg: *mut abi::Message) -> *mut Block {
    msg.wrapping_byte_sub(core::mem::offset_of!(Block, end_msg)).cast()
}

/// The end messages that have come back taken off the port: each block's
/// thread has gone, and its hold is let go - unless the program is ending,
/// which frees them all with its memory.
fn reap(free: bool) {
    let port = REAPER.load(Ordering::Acquire);
    loop {
        // SAFETY: the port init made, there until the program ends.
        let msg = unsafe { abi::get_msg(port) };
        if msg.is_null() {
            return;
        }
        let block = block_of(msg);
        lock();
        // SAFETY: the lock held; the block's end hold is this one's.
        unsafe {
            *(*block).reaped.get() = true;
            unlink(block);
        }
        unlock();
        LIVE_COUNT.fetch_sub(1, Ordering::AcqRel);
        if free {
            // SAFETY: its end message's hold.
            unsafe { release(block) };
        }
    }
}

/// A started thread, for its handle.
pub struct Handle(*mut Block);

// SAFETY: a handle may be joined from any thread.
unsafe impl Send for Handle {}
unsafe impl Sync for Handle {}

impl Handle {
    /// Waits for the thread's code to have run.
    pub fn join(self) {
        // SAFETY: the block is held by this handle.
        let ended = unsafe { &(*self.0).ended };
        while ended.load(Ordering::Acquire) == 0 {
            futex_wait(ended, 0, None);
        }
    }
}

impl Drop for Handle {
    fn drop(&mut self) {
        // SAFETY: the handle's hold.
        unsafe { release(self.0) };
    }
}

/// Starts `run` as a process of its own, called `name`, on a stack of
/// `stack` bytes.
pub fn spawn(stack: usize, name: &CStr, run: Box<dyn FnOnce() + Send>) -> io::Result<Handle> {
    SPAWNING.fetch_add(1, Ordering::SeqCst);
    let result = spawn_counted(stack, name, run);
    SPAWNING.fetch_sub(1, Ordering::SeqCst);
    result
}

fn spawn_counted(stack: usize, name: &CStr, run: Box<dyn FnOnce() + Send>) -> io::Result<Handle> {
    if PROGRAM_ENDING.load(Ordering::SeqCst) {
        return Err(io::const_error!(io::ErrorKind::Other, "the program is ending"));
    }
    // The threads that have gone since the last start, let go.
    reap(true);

    // SAFETY: a block's layout; it is written before anything reads it.
    let block = unsafe { System.alloc(Layout::new::<Block>()) }.cast::<Block>();
    if block.is_null() {
        return Err(io::const_error!(io::ErrorKind::OutOfMemory, "no memory for a thread"));
    }
    // SAFETY: the block just allocated, which nothing else has yet.
    unsafe {
        block.write(Block::new());
        *(*block).run.get() = Some(run);
        (*block).end_msg.reply_port = REAPER.load(Ordering::Acquire);
        (*block).end_msg.length = size_of::<abi::Message>() as u16;
    }

    let (input, output, error) = (abi::input(), abi::output(), abi::error_output());
    let entry: abi::TaskFn = entry;
    let stack = stack.max(16 * 1024).next_multiple_of(16);
    let tag = |tag, data| abi::TagItem { tag, data };
    let tags = [
        tag(abi::NP_ENTRY, entry as usize),
        tag(abi::NP_NAME, name.as_ptr() as usize),
        tag(abi::NP_STACK_SIZE, stack),
        tag(abi::NP_USER_DATA, block as usize),
        // SAFETY: the block, held by its end message until it is reaped.
        tag(abi::NP_END_MSG, unsafe { &raw mut (*block).end_msg } as usize),
        tag(abi::NP_INPUT, input as usize),
        tag(abi::NP_CLOSE_INPUT, 0),
        tag(abi::NP_OUTPUT, output as usize),
        tag(abi::NP_CLOSE_OUTPUT, 0),
        if error.is_null() { tag(abi::TAG_IGNORE, 0) } else { tag(abi::NP_ERROR, error as usize) },
        tag(abi::NP_CLOSE_ERROR, 0),
        tag(abi::TAG_DONE, 0),
    ];
    // Counted before it can end, so that its end is waited for.
    LIVE_COUNT.fetch_add(1, Ordering::AcqRel);
    // SAFETY: a tag list ended by TAG_DONE; what it names outlives the call.
    let task = unsafe { abi::create_new_proc(tags.as_ptr()) };
    if task.is_null() {
        LIVE_COUNT.fetch_sub(1, Ordering::AcqRel);
        let code = abi::io_err();
        // SAFETY: nothing started, so the block is this one's alone.
        unsafe {
            ptr::drop_in_place(block);
            System.dealloc(block.cast(), Layout::new::<Block>());
        }
        return Err(io::Error::from_raw_os_error(code));
    }
    // SAFETY: the block is held by the end message, which cannot have been
    // reaped and freed: the hold this handle takes is still on it.
    unsafe { *(*block).task.get() = task };
    lock();
    // SAFETY: the lock held.
    unsafe { link(block) };
    unlock();
    Ok(Handle(block))
}

/// Run behind a call that is not inlined, so that nothing the closure
/// frees is moved past the thread-locals' end.
#[inline(never)]
fn run_closure(run: Box<dyn FnOnce() + Send>) {
    run();
}

/// Where a thread's process starts.
unsafe extern "C" fn entry(_sys: abi::Base) {
    let me = abi::find_self();
    // SAFETY: this process's own Task, whose tc_UserData spawn set to its
    // block, which its end message holds until the process has gone.
    let block = unsafe { &*(abi::task_user_data(me) as *const Block) };
    block.owner.store(me, Ordering::Release);
    if block.state.compare_exchange(STARTING, RUNNING, Ordering::AcqRel, Ordering::Acquire).is_err() {
        // The program is ending, and has told this thread not to start.
        return;
    }
    // SAFETY: put there by spawn, taken once.
    let run = unsafe { (*block.run.get()).take() };
    if let Some(run) = run {
        run_closure(run);
    }
    // SAFETY: the thread's own thread-locals, at its end.
    unsafe { crate::sys::thread_local::key::destroy_tls() };
    if block.state.compare_exchange(RUNNING, ENDING, Ordering::AcqRel, Ordering::Acquire).is_err() {
        // The program's end is killing this thread: it waits for that.
        let mut never = abi::Waitable::new();
        loop {
            // SAFETY: a waitable of its own, which nobody signals.
            unsafe { abi::wait_for(&mut never, abi::WAIT_FOREVER) };
        }
    }
    block.ended.store(1, Ordering::Release);
    futex_wake_all(&block.ended);
}

/// The program's end, on the main task: every thread std started has
/// gone once this returns. One still running is ended with KillTask.
pub fn end_all() {
    let port = REAPER.load(Ordering::Acquire);
    if port.is_null() {
        return;
    }
    PROGRAM_ENDING.store(true, Ordering::SeqCst);
    // A thread being started now is on the list once its start returns.
    while SPAWNING.load(Ordering::SeqCst) != 0 {
        abi::delay(0);
    }
    // Each thread still running its code, claimed and ended. A thread in
    // its start is told not to begin; one ending of itself goes on.
    loop {
        let mut victim = ptr::null_mut();
        lock();
        // SAFETY: the lock held; the list's blocks are live.
        unsafe {
            let mut at = *LIVE.head.get();
            while !at.is_null() {
                let state = &(*at).state;
                let mut now = state.load(Ordering::Acquire);
                while now == STARTING || now == RUNNING {
                    match state.compare_exchange(now, KILLED, Ordering::AcqRel, Ordering::Acquire) {
                        Ok(_) => break,
                        Err(seen) => now = seen,
                    }
                }
                if now == RUNNING {
                    victim = *(*at).task.get();
                    break;
                }
                at = *(*at).next.get();
            }
        }
        unlock();
        if victim.is_null() {
            break;
        }
        // SAFETY: a thread claimed while running its code: it cannot end
        // of itself from here, so its Task is there.
        unsafe { abi::kill_task(victim) };
    }
    // Every end message back: nothing runs the program's code any more.
    while LIVE_COUNT.load(Ordering::Acquire) != 0 {
        // SAFETY: the main task's own port.
        unsafe { abi::wait_port(port) };
        reap(false);
    }
    REAPER.store(ptr::null_mut(), Ordering::Release);
    // SAFETY: the port init made, empty.
    unsafe { abi::delete_msg_port(port) };
}
