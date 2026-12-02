// SPDX-License-Identifier: MPL-2.0
//! ReserveAddress: address space with no memory behind it (_vm.zig).

const _vm = @import("_vm.zig");
const ExecBase = @import("../exec.zig").ExecBase;

/// Reserves a range of the address space, with no memory behind it.
///
/// SYNOPSIS:
/// ```zig
/// fn ReserveAddress(base: *ExecBase, byte_size: usize, flags: u32) ?*anyopaque
/// ```
///
/// SINCE: 1.53. LVO -632.
///
/// INPUTS:
/// - `byte_size` - how much: a multiple of VM_GRANULE (2 MiB).
/// - `flags` - none yet: 0.
///
/// RESULT:
/// The range's address, or null: no room in the window, a size that is no
/// multiple of VM_GRANULE, or a machine that reserves none.
///
/// BEHAVIOR:
/// The range is the caller's: no other reservation is given any of it.
/// Every page of it has no access - a read, a write or an instruction
/// fetched there is a fault the task's trap code sees - until
/// SetAddressAccess gives some, and has memory only once it has access
/// and is touched (or at once, VMF_POPULATE). A size that is a power of
/// two is on a boundary of itself, so that a heap region that finds a
/// cell by its offset in it needs no more than its size.
///
/// The reservations are a window of the address space the machine sets
/// apart: on the AArch64 boards the 48-bit space past the first 512 GiB,
/// up to 128 TiB - what Linux gives a program. The address space is the whole system's, so a
/// reserved range is seen by every task as it is by its holder.
///
/// CONTEXT:
/// - Waits: no.
/// - Interrupts: no.
/// - Locks: takes the reservations' lock, and the page tables'.
/// - Process: a Task will do.
///
/// OWNERSHIP:
/// The range is the caller's until ReleaseAddress gives it back; nothing
/// gives it back when the caller ends.
///
/// NOTES:
/// What a garbage collector's heap region, a WebAssembly memory with the
/// guard past it and a JIT's code are made of: the C layer's mmap with
/// MAP_NORESERVE.
///
/// BUGS:
/// The other machines have no window yet. The reservations are at most
/// 1024 ranges apart (touching ones are one).
///
/// SEE ALSO:
/// `SetAddressAccess`, `DiscardAddress`, `ReleaseAddress`
///
/// EXAMPLES:
/// ```zig
/// const region = sys.ReserveAddress(32 << 30, 0) orelse return error.OutOfMemory;
/// _ = sys.SetAddressAccess(region, 2 << 20, exec.VMA_WRITE);
/// ```
pub fn ReserveAddress(base: *ExecBase, byte_size: usize, flags: u32) ?*anyopaque {
    return _vm.reserve(base, byte_size, flags);
}
