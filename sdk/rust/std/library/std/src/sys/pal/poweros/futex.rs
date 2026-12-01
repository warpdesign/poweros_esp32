//! Futexes on PowerOS, which std's locks are made of (`Mutex`, `Condvar`,
//! `RwLock`, `Once`, a thread's parking).
//!
//! exec has no futex of its own, so this is one made of what it has: a
//! table of buckets, each an exec spinlock and a list of the tasks waiting
//! on an address that falls in it; and for each waiting task a waitable,
//! which `WaitForAny` waits on with a time limit and the waker signals.
//!
//! **Waiting** takes the address's bucket, looks at the futex there - and
//! does not wait when it no longer holds what the caller saw - puts the
//! waiter on the list, lets go and waits. **Waking** takes the bucket,
//! takes the first waiter (or every one) of the address off the list,
//! marks it woken and signals it, all under the lock: once the lock is let
//! go the waiter may return, and its node with it. A waiter whose time ran
//! out takes itself off the list. Since a waker changes the futex before
//! it takes the bucket, and a waiter looks at it with the bucket taken, a
//! wake is never missed between the look and the wait.
//!
//! The main task waits for the exit waitable too, which a thread's exit
//! signals: once its wait is over it leaves (`exit`).
//!
//! A thread std started, and the main task, wait with the node in their
//! block (`threads.rs`), which stays until the program ends; another
//! task, with one on its stack.
//! A thread the program's end kills while it waits leaves its node on a
//! list, still in memory, and the others go on.

use crate::cell::UnsafeCell;
use crate::ptr;
use crate::sync::atomic::{Atomic, Ordering};
use crate::sys::pal::{abi, exit};
use crate::time::Duration;

/// An atomic for use as a futex that is at least 32-bits but may be larger
pub type Futex = Atomic<Primitive>;
/// Must be the underlying type of Futex
pub type Primitive = u32;

/// An atomic for use as a futex that is at least 8-bits but may be larger.
pub type SmallFutex = Atomic<SmallPrimitive>;
/// Must be the underlying type of SmallFutex
pub type SmallPrimitive = u32;

/// A task waiting on a futex: on its bucket's list while it waits.
pub struct Waiter {
    next: *mut Waiter,
    prev: *mut Waiter,
    address: usize,
    woken: bool,
    waitable: abi::Waitable,
}

impl Waiter {
    pub const fn new() -> Waiter {
        Waiter { next: ptr::null_mut(), prev: ptr::null_mut(), address: 0, woken: false, waitable: abi::Waitable::new() }
    }
}

/// One bucket: its lock and its waiters, oldest first.
struct Bucket {
    lock: UnsafeCell<abi::Lock>,
    head: UnsafeCell<*mut Waiter>,
    tail: UnsafeCell<*mut Waiter>,
}

// SAFETY: under its lock.
unsafe impl Sync for Bucket {}

const BUCKETS: usize = 64;

static TABLE: [Bucket; BUCKETS] = [const {
    Bucket {
        lock: UnsafeCell::new(abi::Lock([0; 56])),
        head: UnsafeCell::new(ptr::null_mut()),
        tail: UnsafeCell::new(ptr::null_mut()),
    }
}; BUCKETS];

/// The buckets' locks made ready, by the entry, before anything waits.
pub fn init() {
    for bucket in &TABLE {
        // SAFETY: the lock's own memory, once, before it is used.
        unsafe { abi::init_lock(bucket.lock.get(), c"std futex", abi::LOCKORDER_DRIVER) };
    }
}

fn bucket(address: usize) -> &'static Bucket {
    // Futexes are words: the bits below them say nothing.
    let hash = (address >> 2) ^ (address >> 9) ^ (address >> 16);
    &TABLE[hash % BUCKETS]
}

/// The bucket taken, for as long as the guard is.
struct Held(&'static Bucket);

impl Held {
    fn take(bucket: &'static Bucket) -> Held {
        // SAFETY: made ready by init.
        unsafe { abi::acquire_lock(bucket.lock.get()) };
        Held(bucket)
    }

    /// `waiter` at the end of the list.
    unsafe fn push(&self, waiter: *mut Waiter) {
        // SAFETY: the caller's - a waiter on no list; the lock is held.
        unsafe {
            let tail = *self.0.tail.get();
            (*waiter).next = ptr::null_mut();
            (*waiter).prev = tail;
            if tail.is_null() { *self.0.head.get() = waiter } else { (*tail).next = waiter }
            *self.0.tail.get() = waiter;
        }
    }

    /// `waiter` off the list.
    unsafe fn remove(&self, waiter: *mut Waiter) {
        // SAFETY: the caller's - a waiter on this list; the lock is held.
        unsafe {
            let (next, prev) = ((*waiter).next, (*waiter).prev);
            if prev.is_null() { *self.0.head.get() = next } else { (*prev).next = next }
            if next.is_null() { *self.0.tail.get() = prev } else { (*next).prev = prev }
        }
    }

    /// Wakes up to `count` of `address`'s waiters, oldest first; how many.
    fn wake(&self, address: usize, count: usize) -> usize {
        let mut woken = 0;
        // SAFETY: the lock is held; the waiters on the list are there
        // until they are taken off it, here or by themselves under it.
        unsafe {
            let mut at = *self.0.head.get();
            while !at.is_null() && woken < count {
                let next = (*at).next;
                if (*at).address == address {
                    self.remove(at);
                    (*at).woken = true;
                    abi::signal_waitable(&raw mut (*at).waitable);
                    woken += 1;
                }
                at = next;
            }
        }
        woken
    }
}

impl Drop for Held {
    fn drop(&mut self) {
        // SAFETY: taken by `take`.
        unsafe { abi::release_lock(self.0.lock.get()) };
    }
}

/// Waits while `futex` holds `expected`, until it is woken or `timeout`
/// has gone by: false for the time.
pub fn futex_wait(futex: &Atomic<u32>, expected: u32, timeout: Option<Duration>) -> bool {
    let address = futex.as_ptr().addr();
    let mut own = Waiter::new();
    let on_main = crate::sys::pal::threads::on_main();
    let waiter: *mut Waiter = match crate::sys::pal::threads::own() {
        Some(block) => block.waiter.get(),
        None => &raw mut own,
    };
    let bucket = bucket(address);
    {
        let held = Held::take(bucket);
        if futex.load(Ordering::Relaxed) != expected {
            return true;
        }
        // SAFETY: the caller's own waiter, on no list (it is on one only
        // while its task waits); the lock is held.
        unsafe {
            (*waiter).address = address;
            (*waiter).woken = false;
            (*waiter).waitable = abi::Waitable::new();
            held.push(waiter);
        }
    }
    let timeout_us = match timeout {
        None => abi::WAIT_FOREVER,
        Some(time) => time.as_micros().min((abi::WAIT_FOREVER - 1) as u128) as u64,
    };
    // The main task waits for a thread's exit as well.
    // SAFETY: the waiter's waitable, there until it is off the list, and
    // the exit waitable.
    let answer = unsafe {
        let waitables = [&raw mut (*waiter).waitable, exit::waitable()];
        abi::wait_for_any(&waitables[..if on_main { 2 } else { 1 }], timeout_us)
    };
    let woken = {
        let held = Held::take(bucket);
        // SAFETY: the lock is held; a waiter not woken is on the list
        // still.
        let woken = unsafe { (*waiter).woken };
        if !woken {
            // SAFETY: as above.
            unsafe { held.remove(waiter) };
        }
        woken
    };
    // Off every list, holding nothing: the main task may leave from here.
    if on_main {
        exit::if_asked();
    }
    woken || answer != abi::WAIT_TIMEOUT
}

/// Wakes one task waiting on `futex`: whether there was one.
pub fn futex_wake(futex: &Atomic<u32>) -> bool {
    futex_wake_at(futex.as_ptr().addr())
}

/// Wakes one task waiting on the futex at `address`, which may have gone
/// since its value was set - only the address is looked at, and a waiter
/// takes a wake that is not its own as a futex's waiter does.
pub fn futex_wake_at(address: usize) -> bool {
    Held::take(bucket(address)).wake(address, 1) > 0
}

/// Wakes every task waiting on `futex`.
pub fn futex_wake_all(futex: &Atomic<u32>) {
    let address = futex.as_ptr().addr();
    Held::take(bucket(address)).wake(address, usize::MAX);
}
