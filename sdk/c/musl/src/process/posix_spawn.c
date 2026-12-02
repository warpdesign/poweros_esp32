/* SPDX-License-Identifier: MIT */
/*
 * posix_spawn on PowerOS: there is no process to clone and exec in - a
 * command is a line dos's shell runs, on a process of its own - so the
 * file actions are not done in a child. They are read here for what the
 * command is given: its input, output and error output (descriptors 0, 1
 * and 2, as the actions leave them; a closed one is NIL:) and the drawer
 * it starts in. The layer runs it (__poweros_spawn, sdk/c/poweros/
 * process.zig) and answers its pid, which waitpid takes.
 *
 * A file the actions open is opened here, lent to the command, and closed
 * here again; one they close or dup2 over stays open in the program, as
 * it would in the parent. The other attributes - signals, process groups,
 * scheduling - are not had and are let be. posix_spawnp is posix_spawn
 * with __fn set: a name without a slash is the shell's to find (its
 * resident commands, C: and its path), which is what the PATH search
 * would be.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <spawn.h>
#include <string.h>
#include <unistd.h>
#include "fdop.h"

int __poweros_spawn(pid_t *pid, const char *path, char *const argv[],
	char *const envp[], const int fds[3], const char *cwd, int cwd_fd);

int posix_spawn(pid_t *restrict res, const char *restrict path,
	const posix_spawn_file_actions_t *fa,
	const posix_spawnattr_t *restrict attr,
	char *const argv[restrict], char *const envp[restrict])
{
	/* What the command's 0, 1 and 2 are: the program's descriptors, or
	 * -1 for none. */
	int map[3] = { 0, 1, 2 };
	int opened[16];
	int nopened = 0;
	const char *cwd = 0;
	int cwd_fd = -1;
	int ec = 0;
	(void)attr;

	if (fa && fa->__actions) {
		struct fdop *op;
		/* In the order they were added: from the list's tail. */
		for (op = fa->__actions; op->next; op = op->next);
		for (; op; op = op->prev) {
			int src;
			switch (op->cmd) {
			case FDOP_CLOSE:
				if (op->fd >= 0 && op->fd < 3) map[op->fd] = -1;
				break;
			case FDOP_DUP2:
				src = op->srcfd >= 0 && op->srcfd < 3 ? map[op->srcfd] : op->srcfd;
				if (op->fd >= 0 && op->fd < 3) map[op->fd] = src;
				break;
			case FDOP_OPEN:
				if (op->fd < 0 || op->fd >= 3) break;
				if (nopened == sizeof opened / sizeof *opened) {
					ec = EMFILE;
					goto done;
				}
				src = open(op->path, op->oflag | O_CLOEXEC, op->mode);
				if (src < 0) {
					ec = errno;
					goto done;
				}
				opened[nopened++] = src;
				map[op->fd] = src;
				break;
			case FDOP_CHDIR:
				cwd = op->path;
				cwd_fd = -1;
				break;
			case FDOP_FCHDIR:
				cwd = 0;
				cwd_fd = op->fd;
				break;
			}
		}
	}
	ec = __poweros_spawn(res, path, argv, envp, map, cwd, cwd_fd);
done:
	while (nopened)
		close(opened[--nopened]);
	return ec;
}
