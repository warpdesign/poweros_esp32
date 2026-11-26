// SPDX-License-Identifier: MIT
//! The heap: Rust's allocator over exec's `AllocVec` and `FreeVec`, so
//! that a program has `alloc` - `Box`, `Vec`, `String`, `BTreeMap`,
//! `format!`.
//!
//! **Alignment.** exec's blocks are `MEM_BLOCKSIZE`-aligned, 16 bytes on
//! the 64-bit boards, so whatever asks for 16 or less is a block of its
//! own as it is. A larger alignment is a block that large again: the
//! address in it that is aligned, with the block's own address kept in
//! the word below it, for `dealloc` to give back.
//!
//! **Whose.** A block is the task's that allocated it (exec counts it to
//! that task's owner), but any task may free it: exec's memory is under a
//! lock that holds on every core. Nothing is freed for a program when it
//! ends, so a block leaked is a block gone until the machine restarts -
//! Rust's drops are what give it back.
//!
//! **Out of memory** is a panic, `memory allocation of N bytes failed`:
//! a Guru, as any other failed check.
//!
//! The crate installs it as the global allocator (the default `heap`
//! feature); a program with its own leaves the feature off.

use core::alloc::{GlobalAlloc, Layout};
use core::ffi::c_void;
use core::ptr::{self, NonNull};

use crate::exec::{Exec, MEMF_ANY, MEMF_CLEAR};

/// What every block is aligned to: `MEM_BLOCKSIZE`, two words.
pub const BLOCK_ALIGN: usize = 2 * core::mem::size_of::<usize>();

/// Rust's allocator over exec's memory. It finds exec through what the
/// program's entry kept (`rt`), so it works from the first line of
/// `main` on, in every task the program starts.
pub struct ExecAllocator;

impl ExecAllocator {
    fn exec() -> Option<Exec> {
        NonNull::new(crate::rt::sys()).map(|base| {
            // SAFETY: what the entry kept, exec's base.
            unsafe { Exec::from_raw(base) }
        })
    }

    fn allocate(layout: Layout, requirements: u32) -> *mut u8 {
        let Some(exec) = Self::exec() else { return ptr::null_mut() };
        if layout.align() <= BLOCK_ALIGN {
            return exec.alloc_vec(layout.size(), requirements).cast();
        }
        // An address aligned to more than a block is: one inside a block
        // that large again, with room below it for the block's own.
        let Some(size) = layout.size().checked_add(layout.align()) else { return ptr::null_mut() };
        let block: *mut u8 = exec.alloc_vec(size, requirements).cast();
        if block.is_null() {
            return block;
        }
        let at = (block as usize + 1).next_multiple_of(layout.align());
        let aligned = at as *mut u8;
        // SAFETY: `at` is at least a block's alignment past `block` and at
        // most `align` past it, so the word below it is in the block and
        // `size` bytes from it are too.
        unsafe { (aligned as *mut *mut u8).sub(1).write(block) };
        aligned
    }
}

unsafe impl GlobalAlloc for ExecAllocator {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        Self::allocate(layout, MEMF_ANY)
    }

    unsafe fn alloc_zeroed(&self, layout: Layout) -> *mut u8 {
        Self::allocate(layout, MEMF_CLEAR)
    }

    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        let Some(exec) = Self::exec() else { return };
        let block = if layout.align() <= BLOCK_ALIGN {
            ptr
        } else {
            // SAFETY: `allocate` kept the block's address below `ptr`.
            unsafe { (ptr as *mut *mut u8).sub(1).read() }
        };
        // SAFETY: a block AllocVec gave, given back once.
        unsafe { exec.free_vec(block.cast::<c_void>()) };
    }
}

#[cfg(feature = "heap")]
#[global_allocator]
static ALLOCATOR: ExecAllocator = ExecAllocator;
