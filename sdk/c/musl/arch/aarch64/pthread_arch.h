/* SPDX-License-Identifier: MIT */
/*
 * The thread pointer on PowerOS. AArch64 keeps it in TPIDR_EL0, but
 * PowerOS's exception vectors use TPIDR_EL0 and TPIDRRO_EL0 as scratch
 * on every entry (src/arch/a64psci/start.S), so nothing a task leaves
 * there lasts. The layer keeps each thread's pointer with its task
 * instead (sdk/c/poweros/thread.zig), and this asks it.
 *
 * Replaces musl's arch/aarch64/pthread_arch.h.
 */

uintptr_t __poweros_get_tp(void);

static inline uintptr_t __get_tp()
{
	return __poweros_get_tp();
}

#define TLS_ABOVE_TP
#define GAP_ABOVE_TP 16

#define MC_PC pc
