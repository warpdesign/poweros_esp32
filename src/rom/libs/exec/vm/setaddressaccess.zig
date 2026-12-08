// SPDX-License-Identifier: MPL-2.0
//! SetAddressAccess: what pages of a reservation may be used for
//! (_vm.zig).

const _vm = @import("_vm.zig");
const ExecBase = @import("../exec.zig").ExecBase;

/// Sets what pages of a reservation may be used for.
///
/// SYNOPSIS:
/// ```zig
/// fn SetAddressAccess(base: *ExecBase, address: *anyopaque, byte_size: usize, access: u32) bool
/// ```
///
/// SINCE: 1.53. LVO -640.
///
/// INPUTS:
/// - `address` - the first page: on VM_PAGE (4 KiB).
/// - `byte_size` - how much: a multiple of VM_PAGE.
/// - `access` - VMA_NONE, or VMA_READ, VMA_WRITE and VMA_EXEC combined
///   (a write or an instruction fetched means a read too); with
///   VMF_POPULATE the pages' memory at once.
///
/// RESULT:
/// True; false for a range not all reserved, bits that name nothing, or
/// no memory for VMF_POPULATE.
///
/// BEHAVIOR:
/// A page with access and no memory gets a zeroed page of exec's pool the
/// first time it is touched - a fault the machine takes care of, which
/// the task never sees - or at once with VMF_POPULATE. A page whose access
/// is taken away (VMA_NONE) gives its memory back: what was in it is
/// gone. Changing a page's access keeps its memory and what is in it.
/// A write to a page without VMA_WRITE, or an instruction fetched from one
/// without VMA_EXEC, is a fault the task's trap code sees.
///
/// CONTEXT:
/// - Waits: no.
/// - Interrupts: no.
/// - Locks: takes the reservations' lock, and the page tables'.
/// - Process: a Task will do.
///
/// OWNERSHIP:
/// The memory is the reservation's; ReleaseAddress gives it back with it.
///
/// NOTES:
/// The C layer's mmap with MAP_FIXED, and mprotect, inside a reservation.
/// Code written to a page and then run from it needs the caches told
/// (CacheClearU), as any code written does.
///
/// BUGS:
/// None known.
///
/// SEE ALSO:
/// `ReserveAddress`, `DiscardAddress`, `ReleaseAddress`
///
/// EXAMPLES:
/// ```zig
/// _ = sys.SetAddressAccess(region, 64 * 1024, exec.VMA_READ | exec.VMA_WRITE);
/// ```
pub fn SetAddressAccess(base: *ExecBase, address: *anyopaque, byte_size: usize, access: u32) bool {
    return _vm.setAccess(base, @intFromPtr(address), byte_size, access);
}
