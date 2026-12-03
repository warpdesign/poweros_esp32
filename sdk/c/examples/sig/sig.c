/* SPDX-License-Identifier: MIT */
/*
 * CSig [die|diethread|trap]: the CPU's faults as signals - a handler
 * that moves the program on, siglongjmp out of one, SIGILL, SIGTRAP, a
 * thread's fault; with `die` or `diethread` a fault with no handler,
 * which ends the program (139) and not the machine; with `trap`,
 * __builtin_trap() with none (133).
 */
#define _GNU_SOURCE
#include <pthread.h>
#include <setjmp.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <ucontext.h>

/* In the reservations' window, reserved by no one: a translation fault. */
#define NOWHERE ((volatile int *)0x7f0000001230ull)

static volatile uintptr_t got_addr;
static volatile int got_sig, got_code;
static sigjmp_buf jump;

static void skip(int sig, siginfo_t *info, void *ctx) {
    ucontext_t *uc = ctx;
    got_sig = sig;
    got_code = info->si_code;
    got_addr = (uintptr_t)info->si_addr;
    uc->uc_mcontext.pc += 4; /* past the instruction that faulted */
    uc->uc_mcontext.regs[0] = 42;
}

static void out(int sig) { siglongjmp(jump, sig); }

static void *crash(void *arg) { (void)arg; fprintf(stderr, "CSig: thread faults\n"); *NOWHERE = 1; return 0; }

int main(int argc, char **argv) {
    if (argc > 1 && !strcmp(argv[1], "die")) { fprintf(stderr, "CSig: main faults\n"); *NOWHERE = 1; puts("CSig: still here?!"); return 1; }
    if (argc > 1 && !strcmp(argv[1], "trap")) { fprintf(stderr, "CSig: __builtin_trap\n"); __builtin_trap(); }
    if (argc > 1 && !strcmp(argv[1], "diethread")) { pthread_t t; pthread_create(&t, 0, crash, 0); pthread_join(t, 0); puts("CSig: still here?!"); return 1; }
    int fails = 0;
    struct sigaction sa = {0};
    sa.sa_sigaction = skip; sa.sa_flags = SA_SIGINFO; sigemptyset(&sa.sa_mask);
    sigaction(SIGSEGV, &sa, 0);
    uint64_t x0;
    __asm__ volatile("mov x0, #7\n ldr w1, [%1]\n mov %0, x0" : "=r"(x0) : "r"(NOWHERE) : "x0", "x1", "memory");
    int ok = got_sig == SIGSEGV && got_addr == (uintptr_t)NOWHERE && got_code == SEGV_MAPERR && x0 == 42;
    printf("CSig: SIGSEGV handled, si_addr %#lx code %d, x0 %lu from the handler: %s\n", (unsigned long)got_addr, got_code, (unsigned long)x0, ok ? "ok" : "FAILED");
    fails += !ok;

    signal(SIGSEGV, out);
    int n = sigsetjmp(jump, 1);
    if (n == 0) { (void)*NOWHERE; puts("CSig: no fault?!"); fails++; }
    else printf("CSig: siglongjmp out of the handler: %s\n", n == SIGSEGV ? "ok" : "FAILED");
    /* The mask put back by siglongjmp: a second fault is handled too. */
    n = sigsetjmp(jump, 1);
    if (n == 0) { (void)*NOWHERE; fails++; }
    else printf("CSig: again: %s\n", n == SIGSEGV ? "ok" : "FAILED");

    got_sig = 0;
    sigaction(SIGILL, &sa, 0);
    __asm__ volatile("udf #0" ::: "memory");
    printf("CSig: SIGILL handled: %s\n", got_sig == SIGILL ? "ok" : "FAILED");
    fails += got_sig != SIGILL;

    /* A brk: the handler moves past it, as Linux leaves the pc on it. */
    got_sig = 0;
    sigaction(SIGTRAP, &sa, 0);
    __asm__ volatile("brk #0x3e8" ::: "memory");
    printf("CSig: SIGTRAP handled: %s\n", got_sig == SIGTRAP ? "ok" : "FAILED");
    fails += got_sig != SIGTRAP;

    /* A thread's fault, handled on the thread. */
    signal(SIGSEGV, SIG_DFL);
    sigaction(SIGSEGV, &sa, 0);
    got_sig = 0;
    pthread_t t; pthread_create(&t, 0, (void *(*)(void *))crash, 0); pthread_join(t, 0);
    printf("CSig: a thread's SIGSEGV handled: %s\n", got_sig == SIGSEGV ? "ok" : "FAILED");
    fails += got_sig != SIGSEGV;
    printf("CSig: %s\n", fails ? "FAILED" : "all ok");
    return fails;
}
