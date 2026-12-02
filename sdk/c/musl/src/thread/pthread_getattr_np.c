/* SPDX-License-Identifier: MIT */
/*
 * pthread_getattr_np on PowerOS: a thread musl made has the stack it made
 * for it, as on Linux; the main thread's is the one the layer runs `main`
 * on (NewStackRun), whose bounds it keeps (__poweros_main_stack,
 * sdk/c/poweros/start.zig) - Linux's is found from the auxiliary vector at
 * its top and mremap probing down, which says nothing here. LibJS's
 * garbage collector scans it, from these bounds.
 */
#define _GNU_SOURCE
#include "pthread_impl.h"

void __poweros_main_stack(size_t *lower, size_t *upper);

int pthread_getattr_np(pthread_t t, pthread_attr_t *a)
{
	*a = (pthread_attr_t){0};
	a->_a_detach = t->detach_state>=DT_DETACHED;
	a->_a_guardsize = t->guard_size;
	if (t->stack) {
		a->_a_stackaddr = (uintptr_t)t->stack;
		a->_a_stacksize = t->stack_size;
	} else {
		size_t lower, upper;
		__poweros_main_stack(&lower, &upper);
		a->_a_stackaddr = upper;
		a->_a_stacksize = upper - lower;
	}
	return 0;
}
