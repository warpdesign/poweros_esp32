/* SPDX-License-Identifier: MIT */
/*
 * musl's, with a cap. Where the machine has a window for reservations
 * (AArch64), a thread's stack has memory only where it is touched, as on
 * Linux (the layer's memory.zig); elsewhere it is RAM from its start, all
 * of it - so a program that asks every thread for 8 MiB, as Ladybird's
 * LibThreading does on musl, holds 8 MiB of RAM for each.
 * The variable CSTACK, set when the thread is made, caps what is asked:
 * a number of bytes, or of KiB or MiB with K or M after it (CSTACK 6M).
 * Without it, or with a size below PTHREAD_STACK_MIN, nothing is capped.
 */
#include "pthread_impl.h"
#include <stdlib.h>

static size_t stack_cap(void)
{
	const char *s = getenv("CSTACK");
	if (!s || !*s) return 0;
	char *end;
	unsigned long long n = strtoull(s, &end, 10);
	if (*end == 'K' || *end == 'k') n <<= 10;
	else if (*end == 'M' || *end == 'm') n <<= 20;
	if (n < PTHREAD_STACK_MIN || n > SIZE_MAX/4) return 0;
	return n;
}

int pthread_attr_setstacksize(pthread_attr_t *a, size_t size)
{
	if (size-PTHREAD_STACK_MIN > SIZE_MAX/4) return EINVAL;
	size_t cap = stack_cap();
	if (cap && size > cap) size = cap;
	a->_a_stackaddr = 0;
	a->_a_stacksize = size;
	return 0;
}
