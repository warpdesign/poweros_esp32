// SPDX-License-Identifier: MIT
// __syscall_cp_asm(&self->cancel, nr, u, v, w, x, y, z): a system call
// that is a cancellation point. As musl's, with the call made into the
// layer: __poweros_syscall(nr, u, v, w, x, y, z), the arguments one
// register down. __cp_begin and __cp_end bound the place a cancel may
// act at, as they do in musl's.

.global __cp_begin
.hidden __cp_begin
.global __cp_end
.hidden __cp_end
.global __cp_cancel
.hidden __cp_cancel
.hidden __cancel
.global __syscall_cp_asm
.hidden __syscall_cp_asm
.type __syscall_cp_asm,%function
__syscall_cp_asm:
__cp_begin:
	ldr w0,[x0]
	cbnz w0,__cp_cancel
	mov x0,x1
	mov x1,x2
	mov x2,x3
	mov x3,x4
	mov x4,x5
	mov x5,x6
	mov x6,x7
	b __poweros_syscall
__cp_end:
	ret
__cp_cancel:
	b __cancel
