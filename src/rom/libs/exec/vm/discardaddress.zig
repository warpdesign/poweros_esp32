// SPDX-License-Identifier: MPL-2.0
//! DiscardAddress: the memory of pages of a reservation taken back, their
//! access kept (_vm.zig).

const _vm = @import("_vm.zig");
const ExecBase = @import("../exec.zig").ExecBase;

/// Takes back the memory of pages of a reservation, keeping their access.
///
/// SYNOPSIS:
/// ```zig
/// fn DiscardAddress(base: *ExecBase, address: *anyopaque, byte_size: usize) bool
/// ```
///
/// SINCE: 1.53. LVO -644.
///
/// INPUTS:
/// - `address` - the first page: on VM_PAGE.
/// - `byte_size` - how much: a multiple of VM_PAGE.
///
/// RESULT:
/// True; false for a range not all reserved.
///
/// BEHAVIOR:
/// Every page of the range that has memory gives it back to exec's pool;
/// its access stays what it was, so the next touch of it gets a zeroed
/// page again. What was in them is gone.
///
/// CONTEXT:
/// - Waits: no.
/// - Interrupts: no.
/// - Locks: takes the reservations' lock, and the page tables'.
/// - Process: a Task will do.
///
/// OWNERSHIP:
/// Nothing may be kept in the pages: they are zeroed when next touched.
///
/// NOTES:
/// The C layer's madvise of MADV_DONTNEED and MADV_FREE inside a
/// reservation: a garbage collector giving back the blocks it emptied.
///
/// BUGS:
/// The pool keeps the memory; it is not given back to exec's lists.
///
/// SEE ALSO:
/// `SetAddressAccess`, `ReserveAddress`
///
/// EXAMPLES:
/// ```zig
/// _ = sys.DiscardAddress(block, 16 * 1024);
/// ```
pub fn DiscardAddress(base: *ExecBase, address: *anyopaque, byte_size: usize) bool {
    return _vm.discard(base, @intFromPtr(address), byte_size);
}
