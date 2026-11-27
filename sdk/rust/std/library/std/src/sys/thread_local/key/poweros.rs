//! Thread-local keys on PowerOS, kept by std itself.
//!
//! The exception vectors use `TPIDR_EL0`, so there is no thread pointer
//! for native TLS. Instead each thread std knows has a table - a value
//! for each key - in its block (`sys::pal::threads`): the main task's
//! block is a static, a started thread's is what its process's
//! `tc_UserData` points at. A key is an index, the same in every thread;
//! a thread's table grows to the keys it sets.
//!
//! **Destructors** are std's own to run: a key's is on a list (never
//! taken off, as keys are never freed), and a thread std started runs
//! them at its end ([`destroy_tls`]), five rounds at most, as Windows and
//! Xous do, for destructors that set others. The main task's are not run:
//! the program's memory goes with it.
//!
//! A task std did not start (one the `poweros` crate started, say) has no
//! table, and std's thread-locals - `thread::current`, the lock behind
//! `stdout` - are not for it: it aborts with a message.

use crate::alloc::{GlobalAlloc, Layout, System};
use crate::mem::ManuallyDrop;
use crate::ptr;
use crate::sync::atomic::Ordering::{Acquire, Relaxed, Release};
use crate::sync::atomic::{Atomic, AtomicPtr, AtomicUsize};
use crate::sys::pal::threads::{self, Tls};

pub type Key = usize;
pub type Dtor = unsafe extern "C" fn(*mut u8);

/// Keys start at 1: 0 is what `LazyKey` takes for none.
static NEXT_KEY: Atomic<usize> = AtomicUsize::new(1);
static DTORS: Atomic<*mut Node> = AtomicPtr::new(ptr::null_mut());

/// The calling thread's table.
fn table() -> *mut Tls {
    match threads::current() {
        Some(block) => block.tls.get(),
        None => rtabort!("std's thread-locals, on a task std did not start"),
    }
}

#[inline]
pub fn create(dtor: Option<Dtor>) -> Key {
    let key = NEXT_KEY.fetch_add(1, Relaxed);
    if let Some(dtor) = dtor {
        // SAFETY: a new key's destructor.
        unsafe { register_dtor(key, dtor) };
    }
    key
}

#[inline]
pub unsafe fn get(key: Key) -> *mut u8 {
    let table = table();
    // SAFETY: the caller's own table, which only it uses.
    unsafe {
        let Tls { slots, len } = *table;
        if key < len { *slots.add(key) } else { ptr::null_mut() }
    }
}

#[inline]
pub unsafe fn set(key: Key, value: *mut u8) {
    let table = table();
    // SAFETY: the caller's own table, which only it uses.
    unsafe {
        if key >= (*table).len {
            if value.is_null() {
                return;
            }
            grow(table, key);
        }
        *(*table).slots.add(key) = value;
    }
}

/// `table` made big enough for `key`: twice as many as were, or as many
/// as `key` needs. From System, not the global allocator, which may use
/// thread-locals itself.
#[cold]
unsafe fn grow(table: *mut Tls, key: Key) {
    // SAFETY: the caller's - its own table.
    unsafe {
        let Tls { slots, len } = *table;
        let new_len = (len * 2).max(key + 1).max(16);
        let Ok(layout) = Layout::array::<*mut u8>(new_len) else { rtabort!("too many thread-locals") };
        let new = System.alloc_zeroed(layout).cast::<*mut u8>();
        if new.is_null() {
            rtabort!("no memory for thread-locals");
        }
        if len > 0 {
            ptr::copy_nonoverlapping(slots, new, len);
            System.dealloc(slots.cast(), Layout::array::<*mut u8>(len).unwrap_unchecked());
        }
        *table = Tls { slots: new, len: new_len };
    }
}

#[inline]
pub unsafe fn destroy(_key: Key) {
    // Keys are not given back: a program has few, made once.
}

struct Node {
    dtor: Dtor,
    key: Key,
    next: *mut Node,
}

unsafe fn register_dtor(key: Key, dtor: Dtor) {
    // From System, as the table is.
    let mut node = ManuallyDrop::new(Box::new_in(Node { key, dtor, next: ptr::null_mut() }, System));
    let mut head = DTORS.load(Acquire);
    loop {
        node.next = head;
        match DTORS.compare_exchange(head, &mut **node, Release, Acquire) {
            Ok(_) => return,
            Err(now) => head = now,
        }
    }
}

/// The end of a thread std started: its thread-locals' destructors, std's
/// own cleanup of the thread, and its table given back.
pub unsafe fn destroy_tls() {
    // SAFETY: the thread's own, at its end.
    unsafe { run_dtors() };
    let table = table();
    // SAFETY: the thread's own table, nothing in it any more.
    unsafe {
        let Tls { slots, len } = *table;
        if len > 0 {
            System.dealloc(slots.cast(), Layout::array::<*mut u8>(len).unwrap_unchecked());
        }
        *table = Tls { slots: ptr::null_mut(), len: 0 };
    }
}

// Not inlined, so that nothing a destructor frees is moved past the
// table's end (as on Xous).
#[inline(never)]
unsafe fn run_dtors() {
    let mut any_run = true;
    for _ in 0..5 {
        if !any_run {
            break;
        }
        any_run = false;
        let mut at = DTORS.load(Acquire);
        while !at.is_null() {
            // SAFETY: the list's nodes stay; the key's value is this
            // thread's.
            unsafe {
                let value = get((*at).key);
                if !value.is_null() {
                    set((*at).key, ptr::null_mut());
                    ((*at).dtor)(value);
                    any_run = true;
                }
                at = (*at).next;
            }
        }
    }
    crate::rt::thread_cleanup();
}
