// SPDX-License-Identifier: MPL-2.0
//! MapAddress: pages of a reservation given memory the caller has
//! (_vm.zig).

const _vm = @import("_vm.zig");
const ExecBase = @import("../exec.zig").ExecBase;

/// Shows a block of the caller's memory at pages of a reservation.
///
/// SYNOPSIS:
/// ```zig
/// fn MapAddress(base: *ExecBase, address: *anyopaque, byte_size: usize, memory: *anyopaque, access: u32) bool
/// ```
///
/// SINCE: 1.54. LVO -648.
///
/// INPUTS:
/// - `address` - the first page: on VM_PAGE, in a reservation.
/// - `byte_size` - how much: a multiple of VM_PAGE.
/// - `memory` - the block whose bytes the pages show, from its start: on
///   VM_PAGE, outside every reservation (AllocMem's).
/// - `access` - what the pages may be used for: VMA_READ, VMA_WRITE,
///   VMA_EXEC, or'd; VMA_READ comes with either of the others.
///
/// RESULT:
/// True; false for a range not all reserved, an address, size or block
/// not on VM_PAGE, a block inside the window, no access, or a machine
/// whose reservations map no memory of a caller's.
///
/// BEHAVIOR:
/// Each page of the range shows the page of `memory` at the same offset:
/// what one writes through either address the other reads. Memory a page
/// had of exec's pool goes back to the pool first. Many reservations may
/// show the same block, each at its own address - a program's code,
/// which only reads it, read from its file once and run by every copy
/// of the program at once.
///
/// The pages let go of the block when the reservation is released, the
/// range discarded or given VMA_NONE: it goes back to no pool, and a
/// page discarded is a zeroed page of the pool's when next touched. A
/// later SetAddressAccess changes what the pages may be used for and
/// keeps the block.
///
/// CONTEXT:
/// - Waits: no.
/// - Interrupts: no.
/// - Locks: takes the reservations' lock, and the page tables'.
/// - Process: a Task will do.
///
/// OWNERSHIP:
/// The block stays the caller's, and must stay allocated until no
/// reservation shows it.
///
/// NOTES:
/// What dos.library's LoadSeg shares a program's code and read-only data
/// with; the C layer has no use for it.
///
/// BUGS:
/// None known.
///
/// SEE ALSO:
/// `ReserveAddress`, `SetAddressAccess`, `ReleaseAddress`
///
/// EXAMPLES:
/// ```zig
/// const at = sys.ReserveAddress(exec.VM_GRANULE, 0) orelse return;
/// _ = sys.MapAddress(at, code_len, code_block, exec.VMA_READ | exec.VMA_EXEC);
/// ```
pub fn MapAddress(base: *ExecBase, address: *anyopaque, byte_size: usize, memory: *anyopaque, access: u32) bool {
    return _vm.map(base, @intFromPtr(address), byte_size, @intFromPtr(memory), access);
}
