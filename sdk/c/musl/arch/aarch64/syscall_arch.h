/* SPDX-License-Identifier: MIT */
/*
 * musl's system calls on PowerOS: a call into the program's own PowerOS
 * layer (sdk/c/poweros), which does what Linux's call would with exec and
 * dos. There is no kernel to trap into - an `svc` is the kernel's own
 * syscall here - so the number and its six arguments go to
 * __poweros_syscall as an ordinary C call, and come back as Linux's
 * would: the result, or -errno.
 *
 * Replaces musl's arch/aarch64/syscall_arch.h (scripts/build-c-toolchain.sh
 * lays sdk/c/musl over the release).
 */

#define __SYSCALL_LL_E(x) (x)
#define __SYSCALL_LL_O(x) (x)

long __poweros_syscall(long, long, long, long, long, long, long);

static inline long __syscall0(long n)
{
	return __poweros_syscall(n, 0, 0, 0, 0, 0, 0);
}

static inline long __syscall1(long n, long a)
{
	return __poweros_syscall(n, a, 0, 0, 0, 0, 0);
}

static inline long __syscall2(long n, long a, long b)
{
	return __poweros_syscall(n, a, b, 0, 0, 0, 0);
}

static inline long __syscall3(long n, long a, long b, long c)
{
	return __poweros_syscall(n, a, b, c, 0, 0, 0);
}

static inline long __syscall4(long n, long a, long b, long c, long d)
{
	return __poweros_syscall(n, a, b, c, d, 0, 0);
}

static inline long __syscall5(long n, long a, long b, long c, long d, long e)
{
	return __poweros_syscall(n, a, b, c, d, e, 0);
}

static inline long __syscall6(long n, long a, long b, long c, long d, long e, long f)
{
	return __poweros_syscall(n, a, b, c, d, e, f);
}

/* No vDSO: clock_gettime is the layer's, like every other call. */

#define IPC_64 0
