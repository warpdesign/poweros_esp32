/* SPDX-License-Identifier: MIT */
/*
 * CSpawn: commands started from C - system, popen, posix_spawn with
 * pipes for their streams, waitpid, pipes of the program's own, execve.
 * Each check says PASS or FAIL; the return code is how many failed.
 * Needs C:Lua and C:test/CTest on the disk (-Dc).
 *
 *   CSpawn           the checks
 *   CSpawn exec      execve of C:Lua: the return code is Lua's, 7
 */
#include <errno.h>
#include <fcntl.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

static const char version[] __attribute__((section(".version"), used)) =
    "\0$VER: CSpawn 1.0 (02.12.2026)\r\n";

extern char **environ;
static int failed;

static void check(int ok, const char *what)
{
    printf("%s %s\n", ok ? "PASS" : "FAIL", what);
    fflush(stdout);
    if (!ok)
        failed++;
}

/* All `fd` gives until its end. */
static size_t slurp(int fd, char *buf, size_t size)
{
    size_t got = 0;
    ssize_t n;
    while (got + 1 < size && (n = read(fd, buf + got, size - 1 - got)) > 0)
        got += (size_t)n;
    buf[got] = 0;
    return got;
}

int main(int argc, char **argv)
{
    if (argc > 1 && strcmp(argv[1], "exec") == 0) {
        char *args[] = { "lua", "-e", "print('in place of CSpawn') os.exit(7)", NULL };
        execv("/C/Lua", args);
        perror("execv");
        return 1;
    }

    int rc = system("Echo \"hello from the shell\"");
    check(WIFEXITED(rc) && WEXITSTATUS(rc) == 0, "system: Echo");
    rc = system("C:Lua -e \"os.exit(5)\"");
    check(WIFEXITED(rc) && WEXITSTATUS(rc) == 5, "system: a return code of 5");
    rc = system("NoSuchCommand");
    check(WEXITSTATUS(rc) != 0, "system: a command not there fails");

    FILE *p = popen("C:Lua -e \"for i = 1, 5 do print('line ' .. i) end\"", "r");
    char line[128];
    int lines = 0;
    while (p && fgets(line, sizeof line, p))
        lines += strncmp(line, "line ", 5) == 0;
    int status = p ? pclose(p) : -1;
    check(lines == 5 && WIFEXITED(status) && WEXITSTATUS(status) == 0, "popen r: five lines");

    p = popen("C:test/CTest cat", "w");
    if (p) {
        fputs("written through popen w\n", p);
        status = pclose(p);
    }
    check(p && WEXITSTATUS(status) == 0, "popen w: CTest cat");

    /* posix_spawn, its output into a pipe, its input from another. */
    int in[2], out[2];
    check(pipe(in) == 0 && pipe(out) == 0, "pipe");
    posix_spawn_file_actions_t fa;
    posix_spawn_file_actions_init(&fa);
    posix_spawn_file_actions_adddup2(&fa, in[0], 0);
    posix_spawn_file_actions_adddup2(&fa, out[1], 1);
    posix_spawn_file_actions_addclose(&fa, in[1]);
    posix_spawn_file_actions_addclose(&fa, out[0]);
    char *cat[] = { "CTest", "cat", NULL };
    pid_t pid;
    rc = posix_spawn(&pid, "C:test/CTest", &fa, NULL, cat, environ);
    posix_spawn_file_actions_destroy(&fa);
    close(in[0]);
    close(out[1]);
    check(rc == 0 && pid > 0, "posix_spawn");
    const char *msg = "round trip through a command\n";
    check(write(in[1], msg, strlen(msg)) == (ssize_t)strlen(msg), "write to its input");
    close(in[1]);
    char buf[256];
    slurp(out[0], buf, sizeof buf);
    close(out[0]);
    check(strcmp(buf, msg) == 0, "read its output back");
    check(waitpid(pid, &status, 0) == pid && WIFEXITED(status) && WEXITSTATUS(status) == 0, "waitpid");
    check(waitpid(pid, &status, 0) < 0 && errno == ECHILD, "waitpid again: ECHILD");

    /* Its arguments, quoted for the shell, and its environment. */
    int o[2];
    pipe(o);
    posix_spawn_file_actions_init(&fa);
    posix_spawn_file_actions_adddup2(&fa, o[1], 1);
    posix_spawn_file_actions_addclose(&fa, o[0]);
    setenv("CSPAWN_VAR", "from the parent", 1);
    FILE *script = fopen("/tmp/cspawn.lua", "w");
    fputs("print(arg[1], arg[2], os.getenv('CSPAWN_VAR'))\n", script);
    fclose(script);
    char *lua[] = { "lua", "/tmp/cspawn.lua", "two words", "a \"quote\" * star", NULL };
    rc = posix_spawnp(&pid, "Lua", &fa, NULL, lua, environ);
    posix_spawn_file_actions_destroy(&fa);
    close(o[1]);
    slurp(o[0], buf, sizeof buf);
    close(o[0]);
    waitpid(pid, &status, 0);
    check(rc == 0 && strcmp(buf, "two words\ta \"quote\" * star\tfrom the parent\n") == 0, "arguments quoted, the environment passed");
    if (strcmp(buf, "two words\ta \"quote\" * star\tfrom the parent\n") != 0)
        printf("  got: %s", buf);
    unlink("/tmp/cspawn.lua");

    /* Its errors into a pipe of their own, its output to NIL:. */
    int e[2];
    pipe(e);
    posix_spawn_file_actions_init(&fa);
    posix_spawn_file_actions_adddup2(&fa, e[1], 2);
    posix_spawn_file_actions_addclose(&fa, e[0]);
    posix_spawn_file_actions_addopen(&fa, 1, "/dev/null", O_WRONLY, 0);
    char *err[] = { "lua", "-e", "print('to stdout') io.stderr:write('to stderr')", NULL };
    rc = posix_spawn(&pid, "C:Lua", &fa, NULL, err, environ);
    posix_spawn_file_actions_destroy(&fa);
    close(e[1]);
    slurp(e[0], buf, sizeof buf);
    close(e[0]);
    waitpid(pid, &status, 0);
    check(rc == 0 && strcmp(buf, "to stderr") == 0, "its errors into a pipe, its output to /dev/null");
    if (strcmp(buf, "to stderr") != 0)
        printf("  got: %s\n", buf);

    /* WNOHANG, then the end. */
    char *slow[] = { "lua", "-e", "local t = os.clock() while os.clock() - t < 0.3 do end", NULL };
    rc = posix_spawn(&pid, "C:Lua", NULL, NULL, slow, environ);
    check(rc == 0 && waitpid(pid, &status, WNOHANG) == 0, "waitpid WNOHANG while it runs");
    check(waitpid(-1, &status, 0) == pid, "waitpid -1");

    /* A pipe of the program's own. */
    int self[2];
    pipe(self);
    write(self[1], "abc", 3);
    close(self[1]);
    check(slurp(self[0], buf, sizeof buf) == 3 && strcmp(buf, "abc") == 0, "a pipe within the program");
    close(self[0]);
    check(lseek(in[0], 0, SEEK_SET) < 0, "lseek on a closed pipe fails");

    printf("%d failed\n", failed);
    return failed;
}
