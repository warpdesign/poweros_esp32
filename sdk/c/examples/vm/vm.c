/* SPDX-License-Identifier: MIT */
/*
 * CVm: address space reserved with no memory behind it, as a garbage
 * collector's heap and a WebAssembly memory use it - mmap with
 * MAP_NORESERVE, mprotect, memory as pages are first touched, madvise
 * taking it back, MAP_FIXED inside, munmap of a head, a tail, a middle and the
 * whole - threads faulting on the same pages at once, and what is not a
 * reservation: PROT_NONE alone, and a thread's stack of 2 MiB. Each check says
 * PASS or FAIL; the return code is how many failed.
 */
#define _GNU_SOURCE
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>

static const char version[] __attribute__((section(".version"), used)) =
    "\0$VER: CVm 1.0 (02.12.2026)\r\n";

static int failed;

static void check(int ok, const char *what)
{
    printf("%s %s\n", ok ? "PASS" : "FAIL", what);
    fflush(stdout);
    if (!ok)
        failed++;
}

#define MiB (1024ul * 1024)
#define GiB (1024ul * MiB)

static int all_zero(const unsigned char *p, size_t n)
{
    for (size_t i = 0; i < n; i++)
        if (p[i])
            return 0;
    return 1;
}

struct toucher {
    unsigned char *base;
    size_t pages;
    int seed;
};

static void *touch(void *arg)
{
    struct toucher *t = arg;
    for (size_t i = 0; i < t->pages; i++) {
        volatile unsigned char *p = t->base + i * 4096;
        if (p[0] != 0 && p[0] != 0xaa)
            return (void *)1;
        p[1] = (unsigned char)t->seed;
        p[0] = 0xaa;
    }
    return NULL;
}

/* A sleep is an exception taken on the thread's stack. */
static void *sleeper(void *arg)
{
    (void)arg;
    struct timespec ts = { 0, 20 * 1000 * 1000 };
    nanosleep(&ts, NULL);
    return NULL;
}

int main(void)
{
    /* A region with nothing behind it. */
    unsigned char *r = mmap(NULL, 1 * GiB, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
    check(r != MAP_FAILED, "mmap 1 GiB PROT_NONE");
    printf("  at %p\n", (void *)r);
    check((uintptr_t)r >= 256 * GiB, "in the reservations' window");
    check(mprotect(r, 2 * MiB, PROT_READ | PROT_WRITE) == 0, "mprotect 2 MiB of it");
    check(all_zero(r, 2 * MiB), "its pages zeroed as they are touched");
    memset(r, 0x5a, 2 * MiB);
    check(r[0] == 0x5a && r[2 * MiB - 1] == 0x5a, "written and read");
    check(mprotect(r + 4 * MiB, 64 * 1024, PROT_READ | PROT_WRITE) == 0, "mprotect 64 KiB inside a granule");
    r[4 * MiB + 100] = 7;
    check(r[4 * MiB + 100] == 7, "a page of it");
    check(madvise(r, 2 * MiB, MADV_DONTNEED) == 0 && all_zero(r, 2 * MiB), "madvise MADV_DONTNEED: zeroed again");
    check(munmap(r, 1 * GiB) == 0, "munmap all of it");

    /* 64 MiB touched page by page: each a fault. */
    unsigned char *big = mmap(NULL, 256 * MiB, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
    check(big != MAP_FAILED, "mmap 256 MiB MAP_NORESERVE");
    int ok = 1;
    for (size_t i = 0; i < 64 * MiB; i += 4096) {
        big[i] = (unsigned char)(i >> 12);
    }
    for (size_t i = 0; i < 64 * MiB; i += 4096)
        if (big[i] != (unsigned char)(i >> 12))
            ok = 0;
    check(ok, "64 MiB touched, a page at a time");
    /* Far apart: what is not touched has no memory. */
    for (size_t i = 64 * MiB; i < 256 * MiB; i += 16 * MiB)
        big[i] = 1;
    check(big[128 * MiB] == 1 && big[128 * MiB + 4096] == 0, "pages far apart");
    munmap(big, 256 * MiB);

    /* A length that is no whole number of granules (mimalloc's huge
     * segments): munmap of all of it gives back the granule it ends in,
     * and a middle cut leaves both sides the program's. */
    unsigned char *odd = mmap(NULL, 5 * MiB, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
    check(odd != MAP_FAILED && munmap(odd, 5 * MiB) == 0, "5 MiB mapped and given back");
    unsigned char *six = mmap(NULL, 6 * MiB, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
    check(six != MAP_FAILED && six <= odd, "its granules free again: 6 MiB where it was");
    check(munmap(six + 2 * MiB, 2 * MiB) == 0, "the middle granule given back");
    six[0] = 1;
    six[4 * MiB] = 2;
    check(six[0] == 1 && six[4 * MiB] == 2, "both sides still mapped");
    check(munmap(six, 2 * MiB) == 0 && munmap(six + 4 * MiB, 2 * MiB) == 0, "both sides given back");

    /* A heap region as LibGC makes it: twice its size, trimmed to one on
     * a boundary of it. */
    size_t size = 32 * GiB;
    unsigned char *twice = mmap(NULL, 2 * size, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
    check(twice != MAP_FAILED, "mmap 64 GiB PROT_NONE");
    uintptr_t start = (uintptr_t)twice;
    uintptr_t aligned = (start + size - 1) & ~(size - 1);
    size_t head = aligned - start, tail = start + 2 * size - (aligned + size);
    check((head == 0 || munmap(twice, head) == 0) && (tail == 0 || munmap((void *)(aligned + size), tail) == 0), "its head and tail given back");
    unsigned char *region = (unsigned char *)aligned;
    unsigned char *chunk = region + 4 * GiB;
    check(mmap(chunk, 2 * MiB, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED, -1, 0) == chunk, "a chunk of it MAP_FIXED");
    chunk[12345] = 42;
    check(chunk[12345] == 42 && chunk[0] == 0, "the chunk used");
    unsigned char *again = mmap(NULL, 32 * GiB, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
    check(again != MAP_FAILED && ((uintptr_t)again & (32 * GiB - 1)) == 0, "a 32 GiB one on a boundary of 32 GiB");
    if (again != MAP_FAILED)
        munmap(again, 32 * GiB);

    /* Threads faulting on the same pages at once. */
    check(mprotect(region + 8 * GiB, 8 * MiB, PROT_READ | PROT_WRITE) == 0, "8 MiB for the threads");
    pthread_t t[4];
    struct toucher tt[4];
    for (int i = 0; i < 4; i++) {
        tt[i] = (struct toucher){ .base = region + 8 * GiB, .pages = 2048, .seed = i + 1 };
        pthread_create(&t[i], NULL, touch, &tt[i]);
    }
    int threads_ok = 1;
    for (int i = 0; i < 4; i++) {
        void *rv;
        pthread_join(t[i], &rv);
        if (rv)
            threads_ok = 0;
    }
    for (size_t i = 0; i < 2048; i++)
        if (region[8 * GiB + i * 4096] != 0xaa)
            threads_ok = 0;
    check(threads_ok, "4 threads on 2048 pages");
    check(munmap(region, size) == 0, "the region given back");

    /* PROT_NONE without MAP_NORESERVE is RAM: musl maps a thread's stack
     * so, and the kernel takes an exception only on a stack in RAM. */
    unsigned char *plain = mmap(NULL, 4 * MiB, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    check(plain != MAP_FAILED && (uintptr_t)plain < 256 * GiB, "PROT_NONE alone: not a reservation");
    if (plain != MAP_FAILED)
        munmap(plain, 4 * MiB);
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setstacksize(&attr, 2 * MiB);
    pthread_t big_stack;
    void *rv = (void *)1;
    check(pthread_create(&big_stack, &attr, sleeper, NULL) == 0 && pthread_join(big_stack, &rv) == 0 && rv == NULL, "a thread with a 2 MiB stack, sleeping");

    printf("%d failed\n", failed);
    return failed;
}
