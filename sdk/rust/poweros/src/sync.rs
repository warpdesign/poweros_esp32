// SPDX-License-Identifier: MIT
//! Locks between tasks: [`Mutex`], over one of exec's signal semaphores.
//!
//! **Why a semaphore of its own.** A `SignalSemaphore` cannot move once
//! `InitSemaphore` has made it: its wait queue points into itself, and the
//! tasks waiting on it point at it. A Rust value moves, so the `Mutex`
//! keeps its semaphore in an exec block of its own (`AllocVec`), made on
//! the first `lock` and freed when the `Mutex` is dropped. That keeps
//! `Mutex::new` a `const fn`, for a `static`.
//!
//! **Not again from the same task.** exec lets a task obtain a semaphore
//! it holds already (the count goes up), which would give that task two
//! `&mut` to the same data. `lock` sees the count go past one and panics
//! instead; `try_lock` answers None.
//!
//! The semaphore is exec's, waited on the system's way (a task waiting
//! for it sleeps, on whichever core): the lock holds between tasks on
//! every core.

use core::cell::UnsafeCell;
use core::marker::PhantomData;
use core::ops::{Deref, DerefMut};
use core::ptr::{self, NonNull};
use core::sync::atomic::{AtomicPtr, AtomicU32, Ordering};

use crate::exec::{Exec, MEMF_CLEAR};
use crate::sys;
use crate::sys::libs::exec::semaphores::SignalSemaphore;

/// exec, for what is handed none: what the program's entry kept.
fn exec() -> Exec {
    let base = NonNull::new(crate::rt::sys()).expect("exec, kept by the program's entry");
    // SAFETY: what the entry kept, exec's base.
    unsafe { Exec::from_raw(base) }
}

/// Data shared between tasks, one at a time.
pub struct Mutex<T: ?Sized> {
    semaphore: AtomicPtr<SignalSemaphore>,
    data: UnsafeCell<T>,
}

// The semaphore keeps the data to one task at a time: the data may go to
// another task, and be reached from several, as long as it may be sent.
unsafe impl<T: ?Sized + Send> Send for Mutex<T> {}
unsafe impl<T: ?Sized + Send> Sync for Mutex<T> {}

impl<T> Mutex<T> {
    /// `value`, under a lock.
    pub const fn new(value: T) -> Mutex<T> {
        Mutex { semaphore: AtomicPtr::new(ptr::null_mut()), data: UnsafeCell::new(value) }
    }

    /// The value, the lock gone with the `Mutex`.
    pub fn into_inner(self) -> T {
        let this = core::mem::ManuallyDrop::new(self);
        this.free();
        // SAFETY: `this` is not dropped, so the value is read once.
        unsafe { ptr::read(this.data.get()) }
    }
}

impl<T: ?Sized> Mutex<T> {
    /// The semaphore, made on the first call: two tasks making one at
    /// once keep the first, and the other gives its own back.
    fn semaphore(&self) -> *mut SignalSemaphore {
        let have = self.semaphore.load(Ordering::Acquire);
        if !have.is_null() {
            return have;
        }
        let exec = exec();
        let made: *mut SignalSemaphore = exec.alloc_vec(core::mem::size_of::<SignalSemaphore>(), MEMF_CLEAR).cast();
        assert!(!made.is_null(), "no memory for a Mutex's semaphore");
        // SAFETY: a block of a semaphore's size, cleared, which nothing
        // else sees yet.
        unsafe { exec.sys().InitSemaphore(made) };
        match self.semaphore.compare_exchange(ptr::null_mut(), made, Ordering::AcqRel, Ordering::Acquire) {
            Ok(_) => made,
            Err(theirs) => {
                // SAFETY: the block just made, which no one else has.
                unsafe { exec.free_vec(made.cast()) };
                theirs
            }
        }
    }

    /// How often the semaphore is held now.
    fn holds(semaphore: *mut SignalSemaphore) -> u32 {
        // SAFETY: exec changes `state` atomically; this reads it so.
        let state = unsafe { AtomicU32::from_ptr(ptr::addr_of_mut!((*semaphore).state)) };
        state.load(Ordering::Acquire) & sys::exec::SEM_HOLDS
    }

    /// The data, once this task has the lock - waiting for it if another
    /// task holds it. Given back when the guard is dropped.
    ///
    /// # Panics
    ///
    /// If this task holds the lock already.
    pub fn lock(&self) -> MutexGuard<'_, T> {
        let semaphore = self.semaphore();
        let exec = exec();
        // SAFETY: the semaphore this Mutex made.
        unsafe { exec.sys().ObtainSemaphore(semaphore) };
        if Self::holds(semaphore) > 1 {
            // SAFETY: the hold just taken, given back.
            unsafe { exec.sys().ReleaseSemaphore(semaphore) };
            panic!("a Mutex locked again by the task that holds it");
        }
        MutexGuard { mutex: self, semaphore, _not_send: PhantomData }
    }

    /// The data if the lock is free now; None if another task holds it,
    /// or this one does.
    pub fn try_lock(&self) -> Option<MutexGuard<'_, T>> {
        let semaphore = self.semaphore();
        let exec = exec();
        // SAFETY: the semaphore this Mutex made.
        if !unsafe { exec.sys().AttemptSemaphore(semaphore) } {
            return None;
        }
        if Self::holds(semaphore) > 1 {
            // SAFETY: the hold just taken, given back.
            unsafe { exec.sys().ReleaseSemaphore(semaphore) };
            return None;
        }
        Some(MutexGuard { mutex: self, semaphore, _not_send: PhantomData })
    }

    /// The data, with no lock: `&mut self` is no one else's.
    pub fn get_mut(&mut self) -> &mut T {
        self.data.get_mut()
    }

    fn free(&self) {
        let semaphore = self.semaphore.swap(ptr::null_mut(), Ordering::AcqRel);
        if !semaphore.is_null() {
            // SAFETY: the semaphore this Mutex made, which no one holds:
            // a guard borrows the Mutex, so none is left.
            unsafe { exec().free_vec(semaphore.cast()) };
        }
    }
}

impl<T: ?Sized> Drop for Mutex<T> {
    fn drop(&mut self) {
        self.free();
    }
}

impl<T: Default> Default for Mutex<T> {
    fn default() -> Mutex<T> {
        Mutex::new(T::default())
    }
}

/// The lock held, and the data reached through it. Given back when it is
/// dropped - by the task that took it, which is why it stays with that
/// task (not `Send`): exec's semaphore has the task as its owner.
pub struct MutexGuard<'a, T: ?Sized> {
    mutex: &'a Mutex<T>,
    semaphore: *mut SignalSemaphore,
    _not_send: PhantomData<*const ()>,
}

// Others may read through a guard they are lent if they could through a
// shared reference.
unsafe impl<T: ?Sized + Sync> Sync for MutexGuard<'_, T> {}

impl<T: ?Sized> Deref for MutexGuard<'_, T> {
    type Target = T;

    fn deref(&self) -> &T {
        // SAFETY: the lock is held, so the data is this task's alone.
        unsafe { &*self.mutex.data.get() }
    }
}

impl<T: ?Sized> DerefMut for MutexGuard<'_, T> {
    fn deref_mut(&mut self) -> &mut T {
        // SAFETY: as above.
        unsafe { &mut *self.mutex.data.get() }
    }
}

impl<T: ?Sized> Drop for MutexGuard<'_, T> {
    fn drop(&mut self) {
        // SAFETY: the hold this guard took, given back by the same task.
        unsafe { exec().sys().ReleaseSemaphore(self.semaphore) };
    }
}
