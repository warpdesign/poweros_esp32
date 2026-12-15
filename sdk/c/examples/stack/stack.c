/* SPDX-License-Identifier: MIT */
/*
 * CStack: threads' stacks that are address space, memory only where they
 * are used - a stack in exec's reservations' window, its pages given
 * memory as they are first touched, by the exception that touched them
 * or before an exception's frame goes there (the AArch64 machines).
 *
 *   - 40 threads with 32 MiB stacks each, each using 64 KiB of it: the
 *     memory they took, against the 1280 MiB they asked for;
 *   - a thread 8 MiB deep in calls, each with 4 KiB of its own, every
 *     frame's bytes checked on the way back up - interrupts coming at
 *     every depth meanwhile;
 *   - a file read into a program's own data and onto a thread's stack,
 *     both in the window: what a device moves by DMA goes through RAM
 *     the layer has (files.zig), the window's pages being elsewhere.
 *
 * Each check says PASS or FAIL; the return code is how many failed.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <poweros/sys.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static const char version[] __attribute__((section(".version"), used)) =
    "\0$VER: CStack 1.0 (15.12.2026)\r\n";

static int failed;

static void check(int ok, const char *what)
{
    printf("%s %s\n", ok ? "PASS" : "FAIL", what);
    fflush(stdout);
    if (!ok)
        failed++;
}

static size_t avail(void)
{
    return AvailMem(SysBase, MEMF_ANY);
}

/* --- Many threads, little used ------------------------------------------ */

enum { threads = 40 };
static pthread_barrier_t used, measured;

static void *light(void *arg)
{
    (void)arg;
    volatile char buf[64 * 1024];
    for (size_t i = 0; i < sizeof buf; i += 512)
        buf[i] = (char)i;
    pthread_barrier_wait(&used);
    pthread_barrier_wait(&measured);
    return (void *)(uintptr_t)buf[512];
}

static void many(void)
{
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setstacksize(&attr, 32u << 20);
    pthread_barrier_init(&used, NULL, threads + 1);
    pthread_barrier_init(&measured, NULL, threads + 1);
    size_t before = avail();
    pthread_t t[threads];
    int made = 0;
    for (int i = 0; i < threads; i++) {
        if (pthread_create(&t[i], &attr, light, NULL) != 0)
            break;
        made++;
    }
    check(made == threads, "40 threads with 32 MiB stacks");
    if (made != threads) {
        printf("  %d made, %zu KiB left\n", made, avail() >> 10);
        exit(1);
    }
    pthread_barrier_wait(&used);
    size_t took = before > avail() ? before - avail() : 0;
    printf("  they took %zu KiB, of the %u MiB they asked for\n", took >> 10, threads * 32);
    check(took < (size_t)threads * (1u << 20), "their memory is what they used: less than 1 MiB each");
    pthread_barrier_wait(&measured);
    for (int i = 0; i < made; i++)
        pthread_join(t[i], NULL);
    pthread_attr_destroy(&attr);
}

/* --- Deep ---------------------------------------------------------------- */

static int __attribute__((noinline)) descend(int depth, int left)
{
    volatile unsigned char frame[4096];
    for (size_t i = 0; i < sizeof frame; i++)
        frame[i] = (unsigned char)(depth * 31 + i);
    int bad = left > 0 ? descend(depth + 1, left - 1) : 0;
    for (size_t i = 0; i < sizeof frame; i++)
        if (frame[i] != (unsigned char)(depth * 31 + i))
            return bad + 1;
    return bad;
}

static void *deep(void *arg)
{
    (void)arg;
    int bad = 0;
    /* Again and again, for long enough that the timer comes at every
       depth, on the way down and back up. */
    for (int round = 0; round < 20; round++)
        bad += descend(0, 2000);
    return (void *)(intptr_t)bad;
}

static void going_deep(void)
{
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setstacksize(&attr, 32u << 20);
    size_t before = avail();
    pthread_t t;
    void *bad = (void *)1;
    int ok = pthread_create(&t, &attr, deep, NULL) == 0 && pthread_join(t, &bad) == 0;
    check(ok && bad == NULL, "8 MiB of calls deep on a 32 MiB stack, every frame intact, 20 times");
    printf("  %zu KiB still taken once it ended\n", before > avail() ? (before - avail()) >> 10 : 0);
    pthread_attr_destroy(&attr);
}

/* --- A file read onto a stack -------------------------------------------- */

static const char *file = "/SYS/Certificates/cert.pem";
static unsigned char heap_copy[96 * 1024];
static ssize_t heap_got;

static void *read_onto_stack(void *arg)
{
    (void)arg;
    unsigned char buf[96 * 1024];
    memset(buf, 0xAA, sizeof buf);
    int fd = open(file, O_RDONLY);
    if (fd < 0)
        return (void *)1;
    ssize_t got = read(fd, buf, sizeof buf);
    close(fd);
    return (void *)(intptr_t)(got == heap_got && memcmp(buf, heap_copy, (size_t)got) == 0 ? 0 : 1);
}

static void read_stack(void)
{
    int fd = open(file, O_RDONLY);
    heap_got = fd >= 0 ? read(fd, heap_copy, sizeof heap_copy) : -1;
    if (fd >= 0)
        close(fd);
    check(heap_got > 0, "a file read into the program's data");
    if (heap_got <= 0)
        printf("  %s: %zd (errno %d), into %p\n", file, heap_got, errno, (void *)heap_copy);
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setstacksize(&attr, 8u << 20);
    pthread_t t;
    void *bad = (void *)1;
    int ok = pthread_create(&t, &attr, read_onto_stack, NULL) == 0 && pthread_join(t, &bad) == 0;
    check(ok && bad == NULL, "the same file read onto a thread's stack: the same bytes");
    pthread_attr_destroy(&attr);
}

int main(void)
{
    many();
    going_deep();
    read_stack();
    printf("%d failed\n", failed);
    return failed;
}
