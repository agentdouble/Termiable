#include "TerminalPTY.h"
#include <libproc.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

int termia_pty_foreground_pgrp(int master) {
    pid_t group = tcgetpgrp(master);
    return group > 0 ? (int)group : -1;
}

int termia_pty_foreground_pids(int master, pid_t *pids, size_t capacity) {
    if (!pids || capacity == 0) return -1;
    pid_t group = tcgetpgrp(master);
    if (group <= 0) return -1;
    int count = proc_listpgrppids(group, NULL, 0);
    if (count <= 0) return -1;
    size_t buffer_count = (size_t)count + 16;
    if (buffer_count > capacity) buffer_count = capacity;
    int actual = proc_listpgrppids(group, pids, (int)(buffer_count * sizeof(pid_t)));
    if (actual <= 0 || tcgetpgrp(master) != group) return -1;
    int valid = 0;
    for (int i = 0; i < actual && (size_t)valid < capacity; i++) {
        if (pids[i] > 0) pids[valid++] = pids[i];
    }
    return valid;
}

// Sample only the terminal's foreground job, never unrelated agent processes.
int termia_pty_foreground_file_paths(int master, char *paths, size_t capacity) {
    pid_t group = tcgetpgrp(master);
    if (group <= 0) return -1;
    int count = proc_listpgrppids(group, NULL, 0);
    if (count <= 0) return -1;
    int size = (count + 16) * (int)sizeof(pid_t);
    pid_t *pids = malloc((size_t)size);
    if (!pids) return -1;
    count = proc_listpgrppids(group, pids, size);
    size_t used = 0;
    int failed = count <= 0 || count >= size / (int)sizeof(pid_t);
    for (int i = 0; !failed && i < count; i++) {
        if (pids[i] <= 0) continue;
        int fd_size = proc_pidinfo(pids[i], PROC_PIDLISTFDS, 0, NULL, 0);
        if (fd_size <= 0) continue;
        struct proc_fdinfo *fds = NULL;
        int fd_bytes = 0;
        for (int attempt = 0; attempt < 2; attempt++) {
            fd_size += 32 * (int)sizeof(struct proc_fdinfo);
            free(fds);
            fds = malloc((size_t)fd_size);
            if (!fds) { failed = 1; break; }
            fd_bytes = proc_pidinfo(pids[i], PROC_PIDLISTFDS, 0, fds, fd_size);
            if (fd_bytes < fd_size) break;
            fd_size *= 2;
        }
        if (failed || !fds || fd_bytes <= 0) {
            free(fds);
            continue;
        }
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
