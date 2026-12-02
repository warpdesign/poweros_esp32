/* SPDX-License-Identifier: MIT */
/*
 * The thread pointer set: kept by the layer with the calling task, since
 * TPIDR_EL0 does not survive an exception on PowerOS
 * (arch/aarch64/pthread_arch.h). There is no auxiliary vector from a
 * kernel to clean up: the layer writes the few entries musl reads.
 */

int __poweros_set_tp(void *);

int __set_thread_area(void *p)
{
	return __poweros_set_tp(p);
}
