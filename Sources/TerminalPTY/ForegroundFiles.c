#include "TerminalPTY.h"
#include <libproc.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

// Sample only the terminal's foreground job, never unrelated Codex processes.
int termia_pty_foreground_file_paths(int master, char *paths, size_t capacity) {
    pid_t group = tcgetpgrp(master);
    if (group <= 0) return -1;
    int count = proc_listpgrppids(group, NULL, 0);
    if (count <= 0) return -1;
    int size = (count + 16) * sizeof(pid_t);
    pid_t *pids = malloc(size);
    if (!pids) return -1;
    count = proc_listpgrppids(group, pids, size);
    size_t used = 0;
    int failed = count <= 0 || count >= size / (int)sizeof(pid_t);
    for (int i = 0; !failed && i < count; i++) {
        if (pids[i] <= 0) continue;
        int fd_size = proc_pidinfo(pids[i], PROC_PIDLISTFDS, 0, NULL, 0);
        if (fd_size <= 0) continue;
        fd_size += 16 * sizeof(struct proc_fdinfo);
        struct proc_fdinfo *fds = malloc(fd_size);
        if (!fds) { failed = 1; break; }
        int fd_bytes = proc_pidinfo(pids[i], PROC_PIDLISTFDS, 0, fds, fd_size);
        if (fd_bytes >= fd_size) failed = 1;
        for (int j = 0; !failed && j < fd_bytes / (int)sizeof(*fds); j++) {
            if (fds[j].proc_fdtype != PROX_FDTYPE_VNODE) continue;
            struct vnode_fdinfowithpath info;
            if (proc_pidfdinfo(pids[i], fds[j].proc_fd, PROC_PIDFDVNODEPATHINFO,
                               &info, sizeof(info)) != sizeof(info)) continue;
            const char *path = info.pvip.vip_path;
            size_t length = strnlen(path, sizeof(info.pvip.vip_path));
            if (!length || length == sizeof(info.pvip.vip_path)) continue;
            if (length + 1 > capacity - used) { failed = 1; break; }
            memcpy(paths + used, path, length + 1);
            used += length + 1;
        }
        free(fds);
    }
    free(pids);
    // Ignore a snapshot taken across a job switch rather than mixing two jobs.
    return failed || tcgetpgrp(master) != group ? -1 : (int)used;
}
