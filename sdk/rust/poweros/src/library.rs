// SPDX-License-Identifier: MIT
//! Libraries' jump tables (sdk/libs/exec/libraries.zig). A library is one
//! block of memory: the jump table - one function pointer per vector - in
//! front of its base, its `Library` header and its own data behind it.
//! Vector `n` is the pointer `n + 1` slots below the base; the first four
//! of every library are Open, Close, Expunge and a reserved one, and the
//! library's own calls start at 4.
//!
//! Every function in a table is a C function whose first argument is the
//! library's base, so a call is a load of the pointer and a call through
//! it: no trap, no system call.

use core::ffi::c_void;
use core::mem::{size_of, transmute_copy};

/// Bytes per jump-table entry: one function pointer.
pub const SLOT_SIZE: usize = size_of::<*const c_void>();

/// The first vector of a library's own calls: Open, Close, Expunge and
/// ExtFunc come first in every library.
pub const LIB_USERDEF: usize = 4;

/// The function in `base`'s jump table at vector `index`, as `F` - an
/// `unsafe extern "C" fn` whose first argument is the base.
///
/// # Safety
///
/// `base` is an open library's base, `index` one of its vectors and `F`
/// the type of the function there: the SDK's .fd file for the library
/// says both (sdk/fd/).
#[inline(always)]
pub unsafe fn vector<F: Copy>(base: *const c_void, index: usize) -> F {
    const { assert!(size_of::<F>() == SLOT_SIZE, "a vector is one function pointer") };
    // SAFETY: the caller's - the slot is in the table in front of `base`.
    unsafe {
        let slot = (base as *const *const c_void).sub(index + 1);
        transmute_copy::<*const c_void, F>(&*slot)
    }
}

/// The function in `base`'s jump table at `offset`, a library vector
/// offset (LVO, negative: `-(n + 1) * SLOT_SIZE` for vector `n`), as the
/// SDK's interfaces give them - what the generated bindings call
/// through (`sys`).
///
/// # Safety
///
/// As [`vector`]'s: `base` an open library's, `offset` one of its LVOs and
/// `F` the function's type there.
#[inline(always)]
pub unsafe fn vector_at<F: Copy>(base: *const c_void, offset: isize) -> F {
    const { assert!(size_of::<F>() == SLOT_SIZE, "a vector is one function pointer") };
    // SAFETY: the caller's - the slot is in the table in front of `base`.
    unsafe {
        let slot = (base as *const u8).offset(offset) as *const *const c_void;
        transmute_copy::<*const c_void, F>(&*slot)
    }
}
