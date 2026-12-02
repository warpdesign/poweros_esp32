/* SPDX-License-Identifier: MIT */
/*
 * posix_spawn on PowerOS: there is no process to clone and exec in - a
 * command is a line dos's shell runs, on a process of its own - so the
 * file actions are not done in a child. They are played here on the
 * child's table of descriptors as it would begin - the program's own,
 * but those it closes on exec - for what the command is given: its
 * input, output and error output (0, 1 and 2; a closed one is NIL:),
 * the descriptors past them (handed to the command's layer), and the
 * drawer it starts in. The layer runs it (__poweros_spawn, sdk/c/
 * poweros/process.zig) and answers its pid, which waitpid takes.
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
	char *const envp[], const int *fds, int nfds, const char *cwd, int cwd_fd);

/* The layer's table's size (files.max_fds). */
#define MAX_FDS 256

int posix_spawn(pid_t *restrict res, const char *restrict path,
	const posix_spawn_file_actions_t *fa,
	const posix_spawnattr_t *restrict attr,
	char *const argv[restrict], char *const envp[restrict])
{
	/* What each of the command's descriptors is: one of the program's,
	 * or -1 for none; and whether it is kept at the exec. The actions are
	 * played on the table as the child has it before its exec - every
	 * descriptor of the program's - and what is closed on exec goes after
	 * them; what dup2 makes is kept. 0, 1 and 2 are always the command's. */
	int map[MAX_FDS];
	unsigned char keep[MAX_FDS];
	int i, flags;
	int opened[16];
	int nopened = 0;
	const char *cwd = 0;
	int cwd_fd = -1;
	int ec = 0;
	(void)attr;

	for (i = 0; i < MAX_FDS; i++) {
		flags = fcntl(i, F_GETFD);
		map[i] = flags >= 0 ? i : -1;
		keep[i] = i < 3 || (flags >= 0 && !(flags & FD_CLOEXEC));
	}

	if (fa && fa->__actions) {
		struct fdop *op;
		/* In the order they were added: from the list's tail. */
		for (op = fa->__actions; op->next; op = op->next);
		for (; op; op = op->prev) {
			int src;
			switch (op->cmd) {
			case FDOP_CLOSE:
				if (op->fd >= 0 && op->fd < MAX_FDS) map[op->fd] = -1;
				break;
			case FDOP_DUP2:
				if (op->fd < 0 || op->fd >= MAX_FDS) break;
				/* Onto itself too: kept, close-on-exec or not. */
				src = op->srcfd >= 0 && op->srcfd < MAX_FDS ? map[op->srcfd] : -1;
				map[op->fd] = src;
				keep[op->fd] = 1;
				break;
			case FDOP_OPEN:
				if (op->fd < 0 || op->fd >= MAX_FDS) break;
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
				keep[op->fd] = !(op->oflag & O_CLOEXEC);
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
	for (i = 0; i < MAX_FDS; i++)
		if (!keep[i]) map[i] = -1;
	ec = __poweros_spawn(res, path, argv, envp, map, MAX_FDS, cwd, cwd_fd);
done:
	while (nopened)
		close(opened[--nopened]);
	return ec;
}
