// SPDX-License-Identifier: MIT
//! Libraries' jump tables (sdk/libs/exec/libraries.zig). A library is one
//! block of memory: the jump table - one function pointer per vector - in
//! front of its base, its `Library` header and its own data behind it.
//! Vector `n` is the pointer `n + 1` slots below the base: its library
//! vector offset (LVO) is `-(n + 1) * SLOT_SIZE`. The first four of every
//! library are Open, Close, Expunge and a reserved one, and the library's
//! own calls start at 4.
//!
//! Every function in a table is a C function whose first argument is the
//! library's base, so a call is a load of the pointer and a call through
//! it: no trap, no system call. The generated bindings (`sys`) make every
//! call this way, each a method of its library's base type.

use core::ffi::c_void;
use core::mem::{size_of, transmute_copy};

/// Bytes per jump-table entry: one function pointer.
pub const SLOT_SIZE: usize = size_of::<*const c_void>();

/// The function in `base`'s jump table at `offset`, its LVO, as `F` - an
/// `unsafe extern "C" fn` whose first argument is the base.
///
/// # Safety
///
/// `base` is an open library's base, `offset` one of its LVOs and `F` the
/// type of the function there: the SDK's interface for the library says
/// both (sdk/interface/, sdk/fd/).
#[inline(always)]
pub unsafe fn vector_at<F: Copy>(base: *const c_void, offset: isize) -> F {
    const { assert!(size_of::<F>() == SLOT_SIZE, "a vector is one function pointer") };
    // SAFETY: the caller's - the slot is in the table in front of `base`.
    unsafe {
        let slot = (base as *const u8).offset(offset) as *const *const c_void;
        transmute_copy::<*const c_void, F>(&*slot)
    }
}
