/* SPDX-License-Identifier: MIT */
/*
 * CTest: the PowerOS layer under musl checked, call by call - files and
 * their positions, directories, paths, the environment, mmap, signals,
 * time. Each check says PASS or FAIL; the return code is how many failed.
 *
 *   CTest            the checks
 *   CTest abort      abort(): the return code is 134
 *   CTest cat        stdin to stdout, until its end
 */
#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <pthread.h>
#include <sys/auxv.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

static const char version[] __attribute__((section(".version"), used)) =
    "\0$VER: CTest 1.0 (02.12.2026)\r\n";

/* A main stack bigger than the layer's least, as a program asks for one. */
const size_t __poweros_stack_size = 512 * 1024;

static int failed;

static void check(int ok, const char *what)
{
    printf("%s %s\n", ok ? "PASS" : "FAIL", what);
    if (!ok)
        failed++;
}

static volatile sig_atomic_t got_signal;

static void on_signal(int sig)
{
    got_signal = sig;
}

int main(int argc, char **argv)
{
    if (argc > 1 && strcmp(argv[1], "abort") == 0) {
        printf("aborting\n");
        fflush(stdout);
        abort();
    }
    if (argc > 1 && strcmp(argv[1], "cat") == 0) {
        char buf[256];
        size_t n;
        while ((n = fread(buf, 1, sizeof buf, stdin)) > 0)
            fwrite(buf, 1, n, stdout);
        return 0;
    }

    /* A file: written, seeked past its end, written there, read back. */
    int fd = open("/tmp/ctest.bin", O_RDWR | O_CREAT | O_TRUNC, 0644);
    check(fd >= 0, "open O_CREAT|O_TRUNC");
    check(write(fd, "abc", 3) == 3, "write");
    check(lseek(fd, 10, SEEK_SET) == 10, "lseek past the end");
    check(write(fd, "z", 1) == 1, "write past the end");
    struct stat st;
    check(fstat(fd, &st) == 0 && st.st_size == 11 && S_ISREG(st.st_mode), "fstat: 11 bytes, a file");
    char buf[16] = {0};
    check(pread(fd, buf, sizeof buf, 0) == 11 && memcmp(buf, "abc\0\0\0\0\0\0\0z", 11) == 0, "pread: zeros between");
    check(lseek(fd, 0, SEEK_CUR) == 11, "pread leaves the position");
    check(lseek(fd, -1, SEEK_END) == 10, "lseek from the end");
    check(ftruncate(fd, 2) == 0 && fstat(fd, &st) == 0 && st.st_size == 2, "ftruncate");
    int fd2 = dup(fd);
    check(fd2 > fd && lseek(fd2, 0, SEEK_SET) == 0 && lseek(fd, 0, SEEK_CUR) == 0, "dup shares the position");
    close(fd2);
    close(fd);
    check(open("/tmp/ctest.bin", O_RDWR | O_CREAT | O_EXCL, 0644) < 0 && errno == EEXIST, "O_EXCL: EEXIST");
    fd = open("/tmp/ctest.bin", O_WRONLY | O_APPEND);
    check(fd >= 0 && write(fd, "++", 2) == 2, "O_APPEND");
    close(fd);
    check(stat("T:ctest.bin", &st) == 0 && st.st_size == 4, "stat by dos's name");
    check(access("/tmp/ctest.bin", R_OK | W_OK) == 0, "access");
    check(rename("/tmp/ctest.bin", "/tmp/ctest2.bin") == 0 && stat("/tmp/ctest2.bin", &st) == 0, "rename");
    check(unlink("/tmp/ctest2.bin") == 0 && stat("/tmp/ctest2.bin", &st) < 0 && errno == ENOENT, "unlink");
    check(open("/tmp/none/x", O_RDONLY) < 0 && errno == ENOENT, "a missing file: ENOENT");

    /* Directories. */
    check(mkdir("/tmp/ctestdir", 0755) == 0, "mkdir");
    check(mkdir("/tmp/ctestdir", 0755) < 0 && errno == EEXIST, "mkdir again: EEXIST");
    for (int i = 0; i < 5; i++) {
        char name[32];
        snprintf(name, sizeof name, "/tmp/ctestdir/f%d", i);
        FILE *f = fopen(name, "w");
        fputs("x", f);
        fclose(f);
    }
    DIR *dir = opendir("/tmp/ctestdir");
    int entries = 0;
    struct dirent *e;
    while (dir && (e = readdir(dir)))
        entries += e->d_name[0] == 'f' && e->d_type == DT_REG;
    if (dir)
        rewinddir(dir);
    int again = 0;
    while (dir && readdir(dir))
        again++;
    if (dir)
        closedir(dir);
    check(entries == 5 && again == 5, "readdir, rewinddir");
    char cwd[256];
    check(chdir("/tmp/ctestdir") == 0 && getcwd(cwd, sizeof cwd) && access("f3", F_OK) == 0, "chdir, a name relative to it");
    check(chdir("..") == 0 && access("ctestdir/f1", F_OK) == 0, "chdir ..");
    check(rmdir("/tmp/ctestdir") < 0 && errno == ENOTEMPTY, "rmdir: ENOTEMPTY");
    for (int i = 0; i < 5; i++) {
        char name[32];
        snprintf(name, sizeof name, "/tmp/ctestdir/../ctestdir/./f%d", i);
        unlink(name);
    }
    check(rmdir("/tmp/ctestdir") == 0, "rmdir");

    /* The environment, dos's variables. */
    check(getenv("Kickstart") != NULL, "getenv of a global variable");
    check(setenv("CTEST", "1", 1) == 0 && strcmp(getenv("CTEST"), "1") == 0, "setenv");

    /* Memory. */
    size_t big = 3 << 20;
    unsigned char *m = mmap(NULL, big, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    int zero = m != MAP_FAILED && ((unsigned long)m & 4095) == 0;
    for (size_t i = 0; zero && i < big; i += 4096)
        zero = m[i] == 0;
    check(zero, "mmap: page-aligned and cleared");
    check(munmap(m, big) == 0, "munmap");
    void *blocks[200];
    for (int i = 0; i < 200; i++)
        blocks[i] = malloc((size_t)i * 517 + 1);
    int all = 1;
    for (int i = 0; i < 200; i++)
        all &= blocks[i] != NULL;
    for (int i = 0; i < 200; i++)
        free(blocks[i]);
    check(all, "malloc and free");

    /* Signals. */
    signal(SIGUSR1, on_signal);
    raise(SIGUSR1);
    check(got_signal == SIGUSR1, "raise runs the handler");
    sigset_t set;
    sigemptyset(&set);
    sigaddset(&set, SIGUSR1);
    got_signal = 0;
    sigprocmask(SIG_BLOCK, &set, NULL);
    raise(SIGUSR1);
    int held = got_signal == 0;
    sigprocmask(SIG_UNBLOCK, &set, NULL);
    check(held && got_signal == SIGUSR1, "a blocked signal, handled once unblocked");

    /* Time. */
    struct timespec a, b;
    clock_gettime(CLOCK_MONOTONIC, &a);
    struct timespec nap = {0, 50 * 1000 * 1000};
    nanosleep(&nap, NULL);
    clock_gettime(CLOCK_MONOTONIC, &b);
    long ms = (b.tv_sec - a.tv_sec) * 1000 + (b.tv_nsec - a.tv_nsec) / 1000000;
    check(ms >= 45 && ms < 200, "nanosleep 50 ms");
    check(time(NULL) > 252460800, "time: after 1978");

    /* The main thread's stack, as a garbage collector scans it. */
    pthread_attr_t attr;
    void *stack_at = NULL;
    size_t stack_size = 0;
    int here = 0;
    int got_attr = pthread_getattr_np(pthread_self(), &attr) == 0 && pthread_attr_getstack(&attr, &stack_at, &stack_size) == 0;
    printf("  main stack: %p, %zu bytes\n", stack_at, stack_size);
    check(got_attr && (char *)&here > (char *)stack_at && (char *)&here < (char *)stack_at + stack_size, "pthread_getattr_np: the main thread's stack");
    check(stack_size >= 512 * 1024, "__poweros_stack_size: the stack asked for");

    /* The CPU, as a program built for Linux asks after it. */
    unsigned long hwcap = getauxval(AT_HWCAP);
    printf("  AT_HWCAP: %#lx\n", hwcap);
    check((hwcap & 3) == 3, "getauxval(AT_HWCAP): FP and Advanced SIMD");
#ifdef __linux__
    check(1, "__linux__ defined, with __poweros__");
#else
    check(0, "__linux__ defined, with __poweros__");
#endif

    printf("%d failed\n", failed);
    return failed;
}
