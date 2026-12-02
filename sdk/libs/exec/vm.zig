// SPDX-License-Identifier: MPL-2.0
//! Address space reserved with no memory behind it (SINCE 1.53): what a
//! garbage collector's heap region, a WebAssembly memory with its guard
//! and a JIT's code are made of - ReserveAddress, SetAddressAccess,
//! DiscardAddress, ReleaseAddress. The address space is one for the whole
//! system, as everything else is; a reservation is a range of it no one
//! else is given, which has memory only where its holder gives it access,
//! and then only once a page of it is touched (or at once, VMF_POPULATE).
//!
//! The machines that have it are those whose kernel fills in exec's
//! address-space hook: the AArch64 boards, where the reservations are the
//! 48-bit address space from 512 GiB to 128 TiB. Elsewhere ReserveAddress
//! answers null.

/// What a reservation's pages may be used for (SetAddressAccess): a
/// combination. VMA_NONE takes every page's memory back; a write or an
/// instruction fetched there is a fault, which the task's trap code sees.
pub const VMA_NONE: u32 = 0;
pub const VMA_READ: u32 = 1 << 0;
/// Reads too.
pub const VMA_WRITE: u32 = 1 << 1;
/// Instructions fetched; reads too.
pub const VMA_EXEC: u32 = 1 << 2;
/// The pages' memory given at once, not as each is first touched.
pub const VMF_POPULATE: u32 = 1 << 8;

/// What a reservation is made of: its address and size are multiples of
/// this, and so is ReleaseAddress's range.
pub const VM_GRANULE: usize = 2 << 20;
/// What access is given by, and memory: SetAddressAccess's and
/// DiscardAddress's ranges are multiples of this.
pub const VM_PAGE: usize = 4096;
