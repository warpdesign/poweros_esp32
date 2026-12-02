// SPDX-License-Identifier: MIT
// The return from a signal handler: back into the layer, which put the
// handler's frame on the stack and puts back what it interrupted.

.global __restore
.hidden __restore
.type __restore,%function
__restore:
.global __restore_rt
.hidden __restore_rt
.type __restore_rt,%function
__restore_rt:
	b __poweros_sigreturn
