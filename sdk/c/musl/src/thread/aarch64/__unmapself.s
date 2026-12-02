// SPDX-License-Identifier: MIT
// __unmapself(base, size): a detached thread's end, its stack given back
// as it leaves it. The layer ends the thread's process and frees the
// stack once nothing runs on it.

.global __unmapself
.type   __unmapself,%function
__unmapself:
	b __poweros_unmapself
