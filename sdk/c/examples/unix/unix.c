/* SPDX-License-Identifier: MIT */
/*
 * CUnix: AF_UNIX sockets from C - in one program (socketpair, a named
 * listener and its connections on threads, poll, descriptors sent along)
 * and between two: a socket handed to a command it starts (posix_spawn's
 * dup2, as Ladybird hands its children their IPC socket), a file and a
 * socket sent back over it, a memfd both map, and a connection by name;
 * and an epoll list of more sockets than one poll of the layer's stack
 * held (a page's many body pipes in ladybird-net's). Each check says
 * PASS or FAIL; the return code is how many failed.
 *
 *   CUnix               the checks
 *   CUnix child <fd>    the command's side: talks on descriptor <fd>
 *   CUnix connect       the command's side: connects to "\0cunix-test"
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <spawn.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/epoll.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/socket.h>
#include <sys/uio.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static const char version[] __attribute__((section(".version"), used)) =
    "\0$VER: CUnix 1.1 (08.12.2026)\r\n";

extern char **environ;

static int failed;

static void check(int ok, const char *what)
{
    printf("%s %s\n", ok ? "PASS" : "FAIL", what);
    fflush(stdout);
    if (!ok)
        failed++;
}

static long now_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

/* Sends `len` bytes of `data` on `fd`, with descriptor `pass` when it is
 * not -1. */
static ssize_t send_fd(int fd, const void *data, size_t len, int pass)
{
    struct iovec iov = { .iov_base = (void *)data, .iov_len = len };
    union {
        char buf[CMSG_SPACE(sizeof(int))];
        struct cmsghdr align;
    } u;
    struct msghdr msg = { .msg_iov = &iov, .msg_iovlen = 1 };
    if (pass >= 0) {
        memset(&u, 0, sizeof u);
        msg.msg_control = u.buf;
        msg.msg_controllen = sizeof u.buf;
        struct cmsghdr *c = CMSG_FIRSTHDR(&msg);
        c->cmsg_level = SOL_SOCKET;
        c->cmsg_type = SCM_RIGHTS;
        c->cmsg_len = CMSG_LEN(sizeof(int));
        memcpy(CMSG_DATA(c), &pass, sizeof(int));
    }
    return sendmsg(fd, &msg, 0);
}

/* Receives into `data`; *got is the descriptor that came with it, or -1. */
static ssize_t recv_fd(int fd, void *data, size_t len, int *got)
{
    struct iovec iov = { .iov_base = data, .iov_len = len };
    union {
        char buf[CMSG_SPACE(sizeof(int) * 4)];
        struct cmsghdr align;
    } u;
    struct msghdr msg = { .msg_iov = &iov, .msg_iovlen = 1, .msg_control = u.buf, .msg_controllen = sizeof u.buf };
    *got = -1;
    ssize_t n = recvmsg(fd, &msg, MSG_CMSG_CLOEXEC);
    if (n < 0)
        return n;
    for (struct cmsghdr *c = CMSG_FIRSTHDR(&msg); c; c = CMSG_NXTHDR(&msg, c)) {
        if (c->cmsg_level == SOL_SOCKET && c->cmsg_type == SCM_RIGHTS)
            memcpy(got, CMSG_DATA(c), sizeof(int));
    }
    return n;
}

/* --- The command's sides ------------------------------------------------- */

static int child(int fd)
{
    /* What the program handed: a socket on `fd`. */
    char buf[64] = { 0 };
    if (read(fd, buf, sizeof buf - 1) <= 0 || strcmp(buf, "hello child") != 0)
        return 10;
    if (write(fd, "hello parent", 12) != 12)
        return 11;
    /* A file of its own, sent to the program. */
    int f = open("/tmp/cunix-child.txt", O_RDWR | O_CREAT | O_TRUNC, 0644);
    if (f < 0 || write(f, "written by the child", 20) != 20)
        return 12;
    if (send_fd(fd, "F", 1, f) != 1)
        return 13;
    close(f);
    /* A socketpair's end: the program talks to this command on it. */
    int sv[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) < 0 || send_fd(fd, "S", 1, sv[1]) != 1)
        return 14;
    close(sv[1]);
    memset(buf, 0, sizeof buf);
    if (read(sv[0], buf, sizeof buf - 1) <= 0 || strcmp(buf, "over the new one") != 0)
        return 15;
    /* A memfd the program sent: its memory, mapped here too. */
    int m = -1;
    if (recv_fd(fd, buf, 1, &m) != 1 || buf[0] != 'M' || m < 0)
        return 17;
    char *shared = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, m, 0);
    if (shared == MAP_FAILED || strcmp(shared, "from the program") != 0)
        return 18;
    strcpy(shared + 100, "from the command");
    munmap(shared, 4096);
    close(m);
    if (write(fd, "done", 4) != 4)
        return 19;
    /* The program's end of `fd` closes: the end, here. */
    if (read(fd, buf, sizeof buf) != 0)
        return 16;
    return 0;
}

static int connect_side(void)
{
    int s = socket(AF_UNIX, SOCK_STREAM, 0);
    struct sockaddr_un a = { .sun_family = AF_UNIX };
    memcpy(a.sun_path, "\0cunix-test", 11);
    if (connect(s, (struct sockaddr *)&a, offsetof(struct sockaddr_un, sun_path) + 11) < 0)
        return 20;
    if (write(s, "ping", 4) != 4)
        return 21;
    char buf[8] = { 0 };
    if (read(s, buf, 4) != 4 || memcmp(buf, "pong", 4) != 0)
        return 22;
    close(s);
    return 0;
}

/* --- The checks ------------------------------------------------------------ */

static void *echo_server(void *arg)
{
    int l = *(int *)arg;
    int c = accept(l, NULL, NULL);
    char buf[256];
    ssize_t n;
    while ((n = read(c, buf, sizeof buf)) > 0)
        write(c, buf, n);
    close(c);
    return NULL;
}

struct bulk {
    int fd;
    size_t total;
    unsigned sum;
};

static void *bulk_reader(void *arg)
{
    struct bulk *b = arg;
    unsigned char buf[4096];
    ssize_t n;
    while ((n = read(b->fd, buf, sizeof buf)) > 0) {
        for (ssize_t i = 0; i < n; i++)
            b->sum += buf[i];
        b->total += n;
    }
    return NULL;
}

static void *connect_later(void *arg)
{
    const struct sockaddr_un *a = arg;
    struct timespec ts = { 0, 100 * 1000 * 1000 };
    nanosleep(&ts, NULL);
    int s = socket(AF_UNIX, SOCK_STREAM, 0);
    connect(s, (const struct sockaddr *)a, sizeof *a);
    nanosleep(&ts, NULL);
    close(s);
    return NULL;
}

static void in_one_program(void)
{
    int sv[2];
    char buf[64];
    check(socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, sv) == 0, "socketpair");
    check(write(sv[0], "abc", 3) == 3 && read(sv[1], buf, sizeof buf) == 3 && memcmp(buf, "abc", 3) == 0, "socketpair: one way");
    check(write(sv[1], "defg", 4) == 4 && read(sv[0], buf, sizeof buf) == 4 && memcmp(buf, "defg", 4) == 0, "socketpair: the other");
    int n = -1;
    write(sv[0], "12345", 5);
    check(ioctl(sv[1], FIONREAD, &n) == 0 && n == 5, "FIONREAD");
    struct pollfd p = { .fd = sv[1], .events = POLLIN | POLLOUT };
    check(poll(&p, 1, 0) == 1 && (p.revents & (POLLIN | POLLOUT)) == (POLLIN | POLLOUT), "poll: readable and writable");
    read(sv[1], buf, sizeof buf);
    p.events = POLLIN;
    check(poll(&p, 1, 0) == 0, "poll: not readable once read");
    fcntl(sv[1], F_SETFL, O_NONBLOCK);
    check(read(sv[1], buf, sizeof buf) < 0 && errno == EAGAIN, "a socket that does not wait: EAGAIN");
    struct sockaddr_un who;
    socklen_t wl = sizeof who;
    check(getpeername(sv[0], (struct sockaddr *)&who, &wl) == 0 && who.sun_family == AF_UNIX, "getpeername");

    /* A descriptor sent along: a pipe's end. */
    int pp[2];
    pipe(pp);
    int got = -1;
    check(send_fd(sv[0], "x", 1, pp[1]) == 1, "sendmsg with SCM_RIGHTS");
    fcntl(sv[1], F_SETFL, 0);
    check(recv_fd(sv[1], buf, 1, &got) == 1 && got >= 0 && got != pp[1], "recvmsg: a new descriptor");
    check(write(got, "via", 3) == 3 && read(pp[0], buf, 3) == 3 && memcmp(buf, "via", 3) == 0, "the descriptor received is the pipe's end");
    check(fcntl(got, F_GETFD) == FD_CLOEXEC, "MSG_CMSG_CLOEXEC");
    close(got);
    close(pp[0]);
    close(pp[1]);

    /* The bytes after a descriptor's are not read with those before. */
    write(sv[0], "ab", 2);
    pipe(pp);
    send_fd(sv[0], "cd", 2, pp[0]);
    memset(buf, 0, sizeof buf);
    check(recv_fd(sv[1], buf, sizeof buf, &got) == 2 && got < 0 && memcmp(buf, "ab", 2) == 0, "a read stops before a descriptor");
    check(recv_fd(sv[1], buf, sizeof buf, &got) == 2 && got >= 0 && memcmp(buf, "cd", 2) == 0, "and the next begins with it");
    close(got);
    close(pp[0]);
    close(pp[1]);

    /* 1 MiB through it, read on a thread. */
    struct bulk b = { .fd = sv[1] };
    pthread_t t;
    pthread_create(&t, NULL, bulk_reader, &b);
    static unsigned char big[1 << 20];
    unsigned sum = 0;
    for (size_t i = 0; i < sizeof big; i++) {
        big[i] = (unsigned char)(i * 7);
        sum += big[i];
    }
    check(write(sv[0], big, sizeof big) == (ssize_t)sizeof big, "1 MiB written");
    close(sv[0]);
    pthread_join(t, NULL);
    check(b.total == sizeof big && b.sum == sum, "1 MiB read, and the end");
    check(write(sv[1], "x", 1) < 0 && errno == EPIPE, "a write to a closed peer: EPIPE");
    close(sv[1]);

    /* A named listener, its connections accepted on a thread. */
    int l = socket(AF_UNIX, SOCK_STREAM, 0);
    struct sockaddr_un a = { .sun_family = AF_UNIX, .sun_path = "/tmp/cunix.sock" };
    check(bind(l, (struct sockaddr *)&a, sizeof a) == 0 && listen(l, 4) == 0, "bind and listen on a path");
    int l2 = socket(AF_UNIX, SOCK_STREAM, 0);
    check(bind(l2, (struct sockaddr *)&a, sizeof a) < 0 && errno == EADDRINUSE, "a name bound already: EADDRINUSE");
    close(l2);
    pthread_create(&t, NULL, echo_server, &l);
    int c = socket(AF_UNIX, SOCK_STREAM, 0);
    check(connect(c, (struct sockaddr *)&a, sizeof a) == 0, "connect by name");
    check(write(c, "echo me", 7) == 7 && read(c, buf, sizeof buf) == 7 && memcmp(buf, "echo me", 7) == 0, "the listener's connection echoes");
    wl = sizeof who;
    check(getpeername(c, (struct sockaddr *)&who, &wl) == 0 && strcmp(who.sun_path, "/tmp/cunix.sock") == 0, "getpeername: the listener's name");
    close(c);
    pthread_join(t, NULL);
    struct sockaddr_un none = { .sun_family = AF_UNIX, .sun_path = "/tmp/no-such.sock" };
    c = socket(AF_UNIX, SOCK_STREAM, 0);
    check(connect(c, (struct sockaddr *)&none, sizeof none) < 0 && errno == ENOENT, "connect to no one: ENOENT");
    close(c);

    /* poll on the listener: a connection a thread makes ends it. */
    pthread_create(&t, NULL, connect_later, &a);
    struct pollfd lp = { .fd = l, .events = POLLIN };
    long t0 = now_ms();
    int r = poll(&lp, 1, 5000);
    long took = now_ms() - t0;
    check(r == 1 && (lp.revents & POLLIN) && took < 2000, "poll: a connection makes the listener readable");
    c = accept(l, NULL, NULL);
    check(c >= 0 && read(c, buf, 1) == 0, "accept, and the end when the other closes");
    close(c);
    pthread_join(t, NULL);
    close(l);
    l = socket(AF_UNIX, SOCK_STREAM, 0);
    check(bind(l, (struct sockaddr *)&a, sizeof a) == 0, "a name let go with its socket");
    close(l);
}

static void memfds(void)
{
    int m = memfd_create("test", MFD_CLOEXEC | MFD_ALLOW_SEALING);
    check(m >= 0 && ftruncate(m, 65536) == 0, "memfd_create, ftruncate");
    struct stat st;
    check(fstat(m, &st) == 0 && st.st_size == 65536, "fstat: its size");
    char *a = mmap(NULL, 65536, PROT_READ | PROT_WRITE, MAP_SHARED, m, 0);
    char *b = mmap(NULL, 65536, PROT_READ | PROT_WRITE, MAP_SHARED, m, 0);
    check(a != MAP_FAILED && b != MAP_FAILED, "mapped twice");
    strcpy(a + 1000, "one mapping");
    check(strcmp(b + 1000, "one mapping") == 0, "the two are the same memory");
    char buf[16] = { 0 };
    check(pread(m, buf, 11, 1000) == 11 && strcmp(buf, "one mapping") == 0, "read through the descriptor");
    check(pwrite(m, "written", 7, 2000) == 7 && memcmp(a + 2000, "written", 7) == 0, "written through it");
    check(fcntl(m, F_ADD_SEALS, F_SEAL_SHRINK | F_SEAL_GROW) == 0 && fcntl(m, F_GET_SEALS) == (F_SEAL_SHRINK | F_SEAL_GROW), "seals");
    check(ftruncate(m, 4096) < 0 && errno == EPERM, "a sealed one does not shrink");
    close(m);
    check(strcmp(a + 1000, "one mapping") == 0, "its memory outlives its descriptor");
    munmap(a, 65536);
    munmap(b, 65536);
    int n = memfd_create("plain", 0);
    check(fcntl(n, F_ADD_SEALS, F_SEAL_GROW) < 0 && errno == EPERM, "no seals without MFD_ALLOW_SEALING");
    close(n);
}

static void between_programs(void)
{
    /* A socket handed to a command on descriptor 5, as posix_spawn's
     * dup2 puts it. */
    int sv[2];
    char buf[64];
    socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, sv);
    posix_spawn_file_actions_t fa;
    posix_spawn_file_actions_init(&fa);
    posix_spawn_file_actions_adddup2(&fa, sv[1], 5);
    char *args[] = { "CUnix", "child", "5", NULL };
    pid_t pid;
    int rc = posix_spawn(&pid, "C:test/CUnix", &fa, NULL, args, environ);
    posix_spawn_file_actions_destroy(&fa);
    close(sv[1]);
    check(rc == 0, "posix_spawn with a socket on descriptor 5");
    check(write(sv[0], "hello child", 11) == 11, "to the command");
    memset(buf, 0, sizeof buf);
    check(read(sv[0], buf, sizeof buf - 1) == 12 && strcmp(buf, "hello parent") == 0, "from the command");
    int f = -1;
    check(recv_fd(sv[0], buf, 1, &f) == 1 && buf[0] == 'F' && f >= 0, "a file the command sent");
    memset(buf, 0, sizeof buf);
    check(f >= 0 && lseek(f, 0, SEEK_SET) == 0 && read(f, buf, sizeof buf - 1) == 20 && strcmp(buf, "written by the child") == 0, "read through it");
    if (f >= 0)
        close(f);
    int s = -1;
    check(recv_fd(sv[0], buf, 1, &s) == 1 && buf[0] == 'S' && s >= 0, "a socket the command sent");
    check(s >= 0 && write(s, "over the new one", 16) == 16, "talked on");
    if (s >= 0)
        close(s);
    int m = memfd_create("shared", MFD_CLOEXEC);
    ftruncate(m, 4096);
    char *shared = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, m, 0);
    strcpy(shared, "from the program");
    check(send_fd(sv[0], "M", 1, m) == 1, "a memfd sent to the command");
    close(m);
    memset(buf, 0, sizeof buf);
    check(read(sv[0], buf, 4) == 4 && strcmp(shared + 100, "from the command") == 0, "what the command wrote in its mapping is in ours");
    munmap(shared, 4096);
    close(sv[0]);
    int status = -1;
    check(waitpid(pid, &status, 0) == pid && WIFEXITED(status) && WEXITSTATUS(status) == 0, "the command saw it all (returns 0)");
    if (WIFEXITED(status) && WEXITSTATUS(status) != 0)
        printf("  the command returned %d\n", WEXITSTATUS(status));

    /* A connection by an abstract name, from a command. */
    int l = socket(AF_UNIX, SOCK_STREAM, 0);
    struct sockaddr_un a = { .sun_family = AF_UNIX };
    memcpy(a.sun_path, "\0cunix-test", 11);
    socklen_t al = offsetof(struct sockaddr_un, sun_path) + 11;
    check(bind(l, (struct sockaddr *)&a, al) == 0 && listen(l, 1) == 0, "bind an abstract name");
    char *cargs[] = { "CUnix", "connect", NULL };
    rc = posix_spawn(&pid, "C:test/CUnix", NULL, NULL, cargs, environ);
    int c = accept(l, NULL, NULL);
    memset(buf, 0, sizeof buf);
    check(rc == 0 && c >= 0 && read(c, buf, 4) == 4 && memcmp(buf, "ping", 4) == 0, "a command connects by name");
    check(write(c, "pong", 4) == 4, "and is answered");
    status = -1;
    check(waitpid(pid, &status, 0) == pid && WIFEXITED(status) && WEXITSTATUS(status) == 0, "the command returns 0");
    close(c);
    close(l);
}

/* An epoll list of 200 socket pairs' reading ends, one of them readable:
 * every one is taken, and the wait hands back that one alone. */
static void many_in_epoll(void)
{
    enum { pairs = 200 };
    int sv[pairs][2];
    int ep = epoll_create1(EPOLL_CLOEXEC);
    int made = 0, added = 0;
    for (int i = 0; i < pairs; i++) {
        if (socketpair(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0, sv[i]) != 0)
            break;
        made++;
        struct epoll_event e = { .events = EPOLLIN, .data.u64 = (uint64_t)i };
        if (epoll_ctl(ep, EPOLL_CTL_ADD, sv[i][0], &e) == 0)
            added++;
        else if (added == i)
            printf("  epoll_ctl %d: errno %d\n", i, errno);
    }
    check(made == pairs && added == pairs, "200 sockets in one epoll list");
    check(write(sv[pairs - 3][1], "z", 1) == 1, "one of them written to");
    struct epoll_event out[16];
    int n = epoll_wait(ep, out, 16, 1000);
    check(n == 1 && out[0].data.u64 == pairs - 3, "epoll_wait: that one, ready");
    for (int i = 0; i < made; i++) {
        close(sv[i][0]);
        close(sv[i][1]);
    }
    close(ep);
}

int main(int argc, char **argv)
{
    if (argc > 2 && strcmp(argv[1], "child") == 0)
        return child(atoi(argv[2]));
    if (argc > 1 && strcmp(argv[1], "connect") == 0)
        return connect_side();
    in_one_program();
    memfds();
    many_in_epoll();
    between_programs();
    printf("%d failed\n", failed);
    return failed;
}
