//! The allocator: blocks from the program's memory pool (exec's
//! `AllocPooled`, `FreePooled`), which the program's end deletes whole -
//! so that nothing a program allocated outlives it, whatever it leaked.
//!
//! A pooled block is aligned to `MEM_BLOCKSIZE`, 16 bytes. A larger
//! alignment is a block that much larger: the aligned address in it,
//! with the block's own address in the word below. The pool takes its
//! own lock, so every task of the program may allocate.

use crate::alloc::Layout;
use crate::ptr;
use crate::sync::atomic::Ordering;
use crate::sys::pal::abi;

/// What every pooled block is aligned to.
const BLOCK_ALIGN: usize = 16;

/// The block for `layout`, and its size as the pool was asked for it.
fn sizes(layout: Layout) -> Option<usize> {
    if layout.align() <= BLOCK_ALIGN { Some(layout.size().max(1)) } else { layout.size().checked_add(layout.align()) }
}

unsafe fn take(layout: Layout) -> *mut u8 {
    let pool = abi::POOL.load(Ordering::Acquire);
    let Some(size) = sizes(layout) else { return ptr::null_mut() };
    if pool.is_null() {
        return ptr::null_mut();
    }
    // SAFETY: the program's pool, and a size.
    let block = unsafe { abi::alloc_pooled(pool, size) };
    if block.is_null() || layout.align() <= BLOCK_ALIGN {
        return block;
    }
    let aligned = (block.addr() + 1).next_multiple_of(layout.align());
    let at = block.with_addr(aligned);
    // SAFETY: `at` is between one block alignment and `align` past
    // `block`, so the word below it and `size` bytes from it are in the
    // block.
    unsafe { at.cast::<*mut u8>().sub(1).write(block) };
    at
}

#[inline]
pub unsafe fn alloc(layout: Layout) -> *mut u8 {
    // SAFETY: the caller's.
    unsafe { take(layout) }
}

#[inline]
pub unsafe fn alloc_zeroed(layout: Layout) -> *mut u8 {
    // SAFETY: the caller's.
    let at = unsafe { take(layout) };
    if !at.is_null() {
        // SAFETY: `layout.size()` bytes are the block's.
        unsafe { at.write_bytes(0, layout.size()) };
    }
    at
}

#[inline]
pub unsafe fn dealloc(ptr: *mut u8, layout: Layout) {
    let pool = abi::POOL.load(Ordering::Acquire);
    if pool.is_null() {
        // The program has ended and its pool with it.
        return;
    }
    let Some(size) = sizes(layout) else { return };
    let block = if layout.align() <= BLOCK_ALIGN {
        ptr
    } else {
        // SAFETY: `take` kept the block's address below `ptr`.
        unsafe { ptr.cast::<*mut u8>().sub(1).read() }
    };
    // SAFETY: a block of the pool, of the size it was taken with.
    unsafe { abi::free_pooled(pool, block, size) };
}

#[inline]
pub unsafe fn realloc(ptr: *mut u8, layout: Layout, new_size: usize) -> *mut u8 {
    // SAFETY: the caller's: `new_size` with the old alignment is a layout.
    let new_layout = unsafe { Layout::from_size_align_unchecked(new_size, layout.align()) };
    // SAFETY: the caller's.
    let new = unsafe { take(new_layout) };
    if !new.is_null() {
        // SAFETY: both blocks hold the smaller of the two sizes.
        unsafe {
            ptr::copy_nonoverlapping(ptr, new, layout.size().min(new_size));
            dealloc(ptr, layout);
        }
    }
    new
}
