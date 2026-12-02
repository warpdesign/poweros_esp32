// SPDX-License-Identifier: MIT
// __clone(func, stack, flags, arg, ptid, tls, ctid) on PowerOS: a thread
// is a dos process the layer starts (sdk/c/poweros/thread.zig), not a
// clone of this one. The arguments are passed on as they came.

.global __clone
.hidden __clone
.type   __clone,%function
__clone:
	b __poweros_clone
