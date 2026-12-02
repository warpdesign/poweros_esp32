/* SPDX-License-Identifier: MIT */
/*
 * CNet: sockets from C on the loopback, no network needed - TCP over
 * IPv4 and IPv6 with an echo server on a thread, poll and select, a
 * socket that does not wait, SO_RCVTIMEO, UDP with sendmsg and recvmsg,
 * socketpair, eventfd (with a poll a thread wakes), a connection
 * refused, and names looked up. Each check says
 * PASS or FAIL; the return code is how many failed.
 *
 *   CNet             the checks
 *   CNet <host>      also <host> looked up, and its port 80 connected to
 */
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/select.h>
#include <sys/eventfd.h>
#include <sys/socket.h>
#include <sys/uio.h>
#include <time.h>
#include <unistd.h>

static const char version[] __attribute__((section(".version"), used)) =
    "\0$VER: CNet 1.0 (02.12.2026)\r\n";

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
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec * 1000 + t.tv_nsec / 1000000;
}

/* An echo server: one connection, everything it reads written back. */
static void *echo(void *arg)
{
    int listener = (int)(long)arg;
    int c = accept(listener, NULL, NULL);
    if (c < 0)
        return NULL;
    char buf[4096];
    ssize_t n;
    while ((n = recv(c, buf, sizeof buf, 0)) > 0)
        send(c, buf, (size_t)n, 0);
    close(c);
    return NULL;
}

struct sending {
    int sock;
    const unsigned char *bytes;
    size_t size;
    ssize_t sent;
};

static void *send_all(void *arg)
{
    struct sending *job = arg;
    job->sent = send(job->sock, job->bytes, job->size, 0);
    return NULL;
}

/* A TCP round trip of `size` bytes through an echo server on `family`'s
 * loopback. */
/* Adds 1 to the eventfd *arg a tenth of a second from now. */
static void *wake_later(void *arg)
{
    struct timespec ts = { 0, 100 * 1000 * 1000 };
    uint64_t one = 1;
    nanosleep(&ts, NULL);
    if (write(*(int *)arg, &one, sizeof one) != sizeof one)
        perror("eventfd write");
    return NULL;
}

static void eventfds(void)
{
    uint64_t v = 0;
    int e = eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC);
    check(e >= 0 && read(e, &v, sizeof v) < 0 && errno == EAGAIN, "eventfd: nothing to read");
    v = 3;
    int wrote = write(e, &v, sizeof v) == 8;
    v = 4;
    wrote = wrote && write(e, &v, sizeof v) == 8;
    struct pollfd p = { .fd = e, .events = POLLIN };
    check(wrote && poll(&p, 1, 0) == 1 && p.revents == POLLIN, "eventfd: readable once written");
    check(read(e, &v, sizeof v) == 8 && v == 7, "eventfd: a read takes all of it");
    check(poll(&p, 1, 0) == 0, "eventfd: not readable once read");
    close(e);

    e = eventfd(2, EFD_SEMAPHORE | EFD_NONBLOCK);
    uint64_t a = 0, b = 0;
    int two = read(e, &a, 8) == 8 && read(e, &b, 8) == 8;
    check(two && a == 1 && b == 1 && read(e, &v, 8) < 0 && errno == EAGAIN, "eventfd: EFD_SEMAPHORE, one at a time");
    close(e);

    /* A poll on a socket and an eventfd that a thread writes to. */
    e = eventfd(0, 0);
    int l = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in sa = { .sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK) };
    bind(l, (struct sockaddr *)&sa, sizeof sa);
    listen(l, 1);
    pthread_t t;
    pthread_create(&t, NULL, wake_later, &e);
    struct pollfd ps[2] = { { .fd = l, .events = POLLIN }, { .fd = e, .events = POLLIN } };
    long t0 = now_ms();
    int r = poll(ps, 2, 5000);
    long took = now_ms() - t0;
    pthread_join(t, NULL);
    check(r == 1 && ps[1].revents == POLLIN && ps[0].revents == 0 && took < 2000, "eventfd: a thread's write ends a poll on sockets");
    check(read(e, &v, 8) == 8 && v == 1, "eventfd: and is read");
    /* A read that waits for the thread's write. */
    pthread_create(&t, NULL, wake_later, &e);
    check(read(e, &v, 8) == 8 && v == 1, "eventfd: a read waits for a write");
    pthread_join(t, NULL);
    close(l);
    close(e);
}

static int round_trip(int family, size_t size)
{
    int listener = socket(family, SOCK_STREAM, 0);
    if (listener < 0)
        return 0;
    int one = 1;
    setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
    struct sockaddr_storage ss;
    memset(&ss, 0, sizeof ss);
    socklen_t len;
    if (family == AF_INET) {
        struct sockaddr_in *sin = (void *)&ss;
        sin->sin_family = AF_INET;
        sin->sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        len = sizeof *sin;
    } else {
        struct sockaddr_in6 *sin6 = (void *)&ss;
        sin6->sin6_family = AF_INET6;
        sin6->sin6_addr = in6addr_loopback;
        len = sizeof *sin6;
    }
    if (bind(listener, (void *)&ss, len) < 0 || listen(listener, 4) < 0) {
        close(listener);
        return 0;
    }
    len = sizeof ss;
    getsockname(listener, (void *)&ss, &len);
    pthread_t server;
    pthread_create(&server, NULL, echo, (void *)(long)listener);
    int c = socket(family, SOCK_STREAM, 0);
    int ok = connect(c, (void *)&ss, len) == 0;
    setsockopt(c, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
    unsigned char *out = malloc(size), *in = malloc(size);
    for (size_t i = 0; i < size; i++)
        out[i] = (unsigned char)(i * 7 + 3);
    /* Written all at once on a thread of its own, read back as it comes:
     * the echo cannot go faster than the reading. */
    struct sending job = { c, out, size, 0 };
    pthread_t sender;
    pthread_create(&sender, NULL, send_all, &job);
    size_t got = 0;
    while (ok && got < size) {
        ssize_t n = recv(c, in + got, size - got, 0);
        if (n <= 0)
            break;
        got += (size_t)n;
    }
    pthread_join(sender, NULL);
    ok = ok && job.sent == (ssize_t)size && got == size && memcmp(in, out, size) == 0;
    struct sockaddr_storage peer;
    socklen_t plen = sizeof peer;
    ok = ok && getpeername(c, (void *)&peer, &plen) == 0 && peer.ss_family == family;
    shutdown(c, SHUT_WR);
    char end;
    ok = ok && recv(c, &end, 1, 0) == 0;
    close(c);
    pthread_join(server, NULL);
    close(listener);
    free(out);
    free(in);
    return ok;
}

int main(int argc, char **argv)
{
    check(round_trip(AF_INET, 256 * 1024), "TCP over IPv4: 256 KiB echoed");
    check(round_trip(AF_INET6, 64 * 1024), "TCP over IPv6: 64 KiB echoed");

    /* poll: a listener with nobody connecting, then with someone. */
    int l = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in sin = { .sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK) };
    socklen_t len = sizeof sin;
    bind(l, (void *)&sin, len);
    listen(l, 4);
    getsockname(l, (void *)&sin, &len);
    struct pollfd pfd = { .fd = l, .events = POLLIN };
    long t0 = now_ms();
    int r = poll(&pfd, 1, 150);
    long waited = now_ms() - t0;
    check(r == 0 && waited >= 140 && waited < 400, "poll: a timeout of 150 ms with nothing to accept");
    int c = socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK, 0);
    r = connect(c, (void *)&sin, len);
    check(r == 0 || errno == EINPROGRESS, "connect that does not wait");
    struct pollfd both[2] = { { .fd = l, .events = POLLIN }, { .fd = c, .events = POLLOUT } };
    r = poll(both, 2, 1000);
    check(r >= 1 && (both[0].revents & POLLIN), "poll: the listener is ready to accept");
    int a = accept4(l, NULL, NULL, SOCK_CLOEXEC);
    check(a >= 0, "accept4");
    char byte;
    check(recv(c, &byte, 1, 0) < 0 && errno == EAGAIN, "recv that does not wait: EAGAIN");
    fd_set rs;
    FD_ZERO(&rs);
    FD_SET(a, &rs);
    struct timeval tv = { 0, 50000 };
    check(select(a + 1, &rs, NULL, NULL, &tv) == 0, "select: nothing to read yet");
    send(c, "x", 1, 0);
    FD_ZERO(&rs);
    FD_SET(a, &rs);
    tv = (struct timeval){ 1, 0 };
    check(select(a + 1, &rs, NULL, NULL, &tv) == 1 && FD_ISSET(a, &rs), "select: a byte to read");
    check(recv(a, &byte, 1, 0) == 1 && byte == 'x', "the byte");
    struct timeval limit = { 0, 200000 };
    setsockopt(a, SOL_SOCKET, SO_RCVTIMEO, &limit, sizeof limit);
    t0 = now_ms();
    r = recv(a, &byte, 1, 0);
    waited = now_ms() - t0;
    check(r < 0 && errno == EAGAIN && waited >= 190 && waited < 500, "SO_RCVTIMEO: 200 ms, then EAGAIN");
    int err = -1;
    socklen_t elen = sizeof err;
    check(getsockopt(c, SOL_SOCKET, SO_ERROR, &err, &elen) == 0 && err == 0, "SO_ERROR: none");
    close(a);
    close(c);
    close(l);

    /* Refused. */
    c = socket(AF_INET, SOCK_STREAM, 0);
    check(connect(c, (void *)&sin, len) < 0 && errno == ECONNREFUSED, "a port nobody listens on: ECONNREFUSED");
    close(c);

    /* UDP, with sendmsg's two buffers and recvmsg's address. */
    int u1 = socket(AF_INET, SOCK_DGRAM, 0), u2 = socket(AF_INET, SOCK_DGRAM, 0);
    struct sockaddr_in a1 = { .sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK) }, a2 = a1;
    bind(u1, (void *)&a1, sizeof a1);
    bind(u2, (void *)&a2, sizeof a2);
    len = sizeof a1;
    getsockname(u1, (void *)&a1, &len);
    len = sizeof a2;
    getsockname(u2, (void *)&a2, &len);
    struct iovec iov[2] = { { "hello, ", 7 }, { "datagram", 8 } };
    struct msghdr m = { .msg_name = &a2, .msg_namelen = sizeof a2, .msg_iov = iov, .msg_iovlen = 2 };
    check(sendmsg(u1, &m, 0) == 15, "sendmsg: two buffers");
    char dbuf[64] = { 0 };
    struct sockaddr_in from;
    struct iovec riov = { dbuf, sizeof dbuf };
    struct msghdr rm = { .msg_name = &from, .msg_namelen = sizeof from, .msg_iov = &riov, .msg_iovlen = 1 };
    r = recvmsg(u2, &rm, 0);
    check(r == 15 && strcmp(dbuf, "hello, datagram") == 0 && from.sin_port == a1.sin_port && from.sin_family == AF_INET, "recvmsg: the datagram and who sent it");
    socklen_t flen = sizeof from;
    sendto(u2, "back", 4, 0, (void *)&a1, sizeof a1);
    memset(dbuf, 0, sizeof dbuf);
    check(recvfrom(u1, dbuf, sizeof dbuf, 0, (void *)&from, &flen) == 4 && strcmp(dbuf, "back") == 0 && from.sin_port == a2.sin_port, "sendto, recvfrom");
    close(u1);
    close(u2);

    /* socketpair. */
    int sv[2];
    r = socketpair(AF_UNIX, SOCK_STREAM, 0, sv);
    char pbuf[8] = { 0 };
    check(r == 0 && write(sv[0], "ping", 4) == 4 && read(sv[1], pbuf, sizeof pbuf) == 4 && strcmp(pbuf, "ping") == 0, "socketpair, one way");
    check(r == 0 && write(sv[1], "pong", 4) == 4 && read(sv[0], pbuf, sizeof pbuf) == 4 && strncmp(pbuf, "pong", 4) == 0, "socketpair, the other");
    close(sv[0]);
    close(sv[1]);

    eventfds();

    /* Names. */
    struct addrinfo hints = { .ai_family = AF_INET, .ai_socktype = SOCK_STREAM }, *res;
    r = getaddrinfo("127.0.0.1", "8080", &hints, &res);
    check(r == 0 && ntohs(((struct sockaddr_in *)res->ai_addr)->sin_port) == 8080, "getaddrinfo: a number and a port");
    if (r == 0)
        freeaddrinfo(res);
    r = getaddrinfo("localhost", NULL, &hints, &res);
    check(r == 0 && ((struct sockaddr_in *)res->ai_addr)->sin_addr.s_addr == htonl(INADDR_LOOPBACK), "getaddrinfo: localhost");
    if (r == 0)
        freeaddrinfo(res);
    r = getaddrinfo("no-such-name.invalid", NULL, &hints, &res);
    check(r != 0, "getaddrinfo: a name that is not");
    char host[64];
    check(gethostname(host, sizeof host) == 0 && host[0], "gethostname");
    printf("  host: %s\n", host);

    if (argc > 1) {
        r = getaddrinfo(argv[1], "80", &hints, &res);
        check(r == 0, "getaddrinfo of the name given");
        if (r == 0) {
            char text[INET_ADDRSTRLEN];
            inet_ntop(AF_INET, &((struct sockaddr_in *)res->ai_addr)->sin_addr, text, sizeof text);
            printf("  %s is %s\n", argv[1], text);
            c = socket(AF_INET, SOCK_STREAM, 0);
            check(connect(c, res->ai_addr, res->ai_addrlen) == 0, "connect to its port 80");
            const char *get = "HEAD / HTTP/1.0\r\n\r\n";
            send(c, get, strlen(get), 0);
            char reply[64] = { 0 };
            recv(c, reply, sizeof reply - 1, MSG_WAITALL);
            check(strncmp(reply, "HTTP/", 5) == 0, "an HTTP reply");
            close(c);
            freeaddrinfo(res);
        }
    }

    printf("%d failed\n", failed);
    return failed;
}
