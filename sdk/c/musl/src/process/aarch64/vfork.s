// SPDX-License-Identifier: MIT
// vfork on PowerOS: there is no process to copy - programs share one
// address space and a new one is started by dos - so it fails with
// ENOSYS, and posix_spawn is how a program starts another.

.global vfork
.type vfork,%function
vfork:
	mov x0, #-38    // -ENOSYS
	.hidden __syscall_ret
	b __syscall_ret
