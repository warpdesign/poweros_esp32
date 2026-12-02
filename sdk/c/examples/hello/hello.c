/* SPDX-License-Identifier: MIT */
/*
 * CHello: the first C program on PowerOS - printf through musl and the
 * PowerOS layer, its arguments, the time, a file written and read back,
 * malloc, a thread-local and a directory listed.
 *
 *   CHello [words...]
 */
#include <dirent.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

static const char version[] __attribute__((section(".version"), used)) =
    "\0$VER: CHello 1.0 (02.12.2026)\r\n";

static _Thread_local int counter = 41;

int main(int argc, char **argv)
{
    printf("Hello from C on PowerOS!\n");
    for (int i = 0; i < argc; i++)
        printf("argv[%d] = \"%s\"\n", i, argv[i]);

    struct timespec now;
    clock_gettime(CLOCK_REALTIME, &now);
    char date[64];
    strftime(date, sizeof date, "%Y-%m-%d %H:%M:%S", gmtime(&now.tv_sec));
    printf("time: %s\n", date);

    char cwd[256];
    if (getcwd(cwd, sizeof cwd))
        printf("cwd: %s\n", cwd);

    counter++;
    printf("thread-local: %d\n", counter);

    size_t big = 1 << 20;
    char *block = malloc(big);
    if (!block) {
        perror("malloc");
        return 10;
    }
    memset(block, 'x', big);
    free(block);
    printf("malloc: 1 MiB, and back\n");

    FILE *f = fopen("T:chello.txt", "w");
    if (!f) {
        printf("fopen T:chello.txt: %s\n", strerror(errno));
        return 10;
    }
    fprintf(f, "%s %d %.3f\n", "written", 42, 3.14159);
    fclose(f);
    f = fopen("T:chello.txt", "r");
    char line[64] = "";
    if (f && fgets(line, sizeof line, f))
        printf("read back: %s", line);
    if (f)
        fclose(f);
    struct stat st;
    if (stat("/tmp/chello.txt", &st) == 0)
        printf("stat: %lld bytes, mode %o\n", (long long)st.st_size, (unsigned)st.st_mode);
    unlink("T:chello.txt");

    DIR *dir = opendir("/tmp");
    if (dir) {
        int n = 0;
        while (readdir(dir))
            n++;
        closedir(dir);
        printf("T: has %d entries\n", n);
    }

    printf("bye\n");
    return 0;
}
