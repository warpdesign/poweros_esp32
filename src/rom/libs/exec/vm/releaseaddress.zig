// SPDX-License-Identifier: MPL-2.0
//! ReleaseAddress: a reservation given back (_vm.zig).

const _vm = @import("_vm.zig");
const ExecBase = @import("../exec.zig").ExecBase;

/// Gives back a range ReserveAddress gave, and its pages' memory.
///
/// SYNOPSIS:
/// ```zig
/// fn ReleaseAddress(base: *ExecBase, address: *anyopaque, byte_size: usize) bool
/// ```
///
/// SINCE: 1.53. LVO -636.
///
/// INPUTS:
/// - `address` - where the range begins: on VM_GRANULE.
/// - `byte_size` - how much: a multiple of VM_GRANULE.
///
/// RESULT:
/// True; false for a range not all reserved, or not on VM_GRANULE.
///
/// BEHAVIOR:
/// All of a reservation, or any part of it - the head or the tail a heap
/// region that aligned itself does not want - is no longer reserved: its
/// pages' memory goes back to exec's pool, and the range may be given to
/// the next ReserveAddress. A page of it touched after is a fault.
///
/// CONTEXT:
/// - Waits: no.
/// - Interrupts: no.
/// - Locks: takes the reservations' lock, and the page tables'.
/// - Process: a Task will do.
///
/// OWNERSHIP:
/// What was in the range is gone; nothing may be kept in it.
///
/// NOTES:
/// The C layer's munmap of a reserved range.
///
/// BUGS:
/// None known.
///
/// SEE ALSO:
/// `ReserveAddress`, `DiscardAddress`
///
/// EXAMPLES:
/// ```zig
/// _ = sys.ReleaseAddress(region, 32 << 30);
/// ```
pub fn ReleaseAddress(base: *ExecBase, address: *anyopaque, byte_size: usize) bool {
    return _vm.release(base, @intFromPtr(address), byte_size);
}
