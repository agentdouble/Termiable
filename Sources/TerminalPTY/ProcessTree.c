#include "TerminalPTY.h"
#include <libproc.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

typedef struct {
    pid_t pid;
    pid_t ppid;
    pid_t pgid;
    uint64_t start_sec;
    uint64_t start_usec;
    uint8_t protected_proc;
    uint8_t selected;
} proc_node_t;

int termia_process_info(pid_t pid, termia_process_entry_t *entry) {
    if (pid <= 1 || !entry) return -1;
    struct proc_bsdinfo info;
    if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) != (int)sizeof(info)) {
        return -1;
    }
    entry->pid = (pid_t)info.pbi_pid;
    entry->pgid = (pid_t)info.pbi_pgid;
    entry->start_sec = info.pbi_start_tvsec;
    entry->start_usec = info.pbi_start_tvusec;
    return 0;
}

static int find_node_index(const proc_node_t *nodes, size_t count, pid_t pid) {
    for (size_t i = 0; i < count; i++) {
        if (nodes[i].pid == pid) return (int)i;
    }
    return -1;
}

int termia_process_tree_snapshot(pid_t root_pid, pid_t foreground_pgrp,
                                 termia_process_entry_t *entries, size_t capacity) {
    if (!entries || capacity == 0) return -1;
    if (root_pid <= 1 && foreground_pgrp <= 1) return 0;

    int estimated_count = proc_listallpids(NULL, 0);
    if (estimated_count <= 0) return -1;
    size_t pid_capacity = (size_t)estimated_count + 128;
    pid_t *all_pids = calloc(pid_capacity, sizeof(pid_t));
    if (!all_pids) return -1;

    int pid_count = proc_listallpids(all_pids, (int)(pid_capacity * sizeof(pid_t)));
    if (pid_count <= 0) {
        free(all_pids);
        return -1;
    }

    proc_node_t *nodes = calloc((size_t)pid_count, sizeof(proc_node_t));
    if (!nodes) {
        free(all_pids);
        return -1;
    }

    size_t node_count = 0;
    for (int i = 0; i < pid_count; i++) {
        pid_t pid = all_pids[i];
        if (pid <= 1) continue;
        struct proc_bsdinfo info;
        if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) != (int)sizeof(info)) {
            continue;
        }
        nodes[node_count].pid = (pid_t)info.pbi_pid;
        nodes[node_count].ppid = (pid_t)info.pbi_ppid;
        nodes[node_count].pgid = (pid_t)info.pbi_pgid;
        nodes[node_count].start_sec = info.pbi_start_tvsec;
        nodes[node_count].start_usec = info.pbi_start_tvusec;
        nodes[node_count].protected_proc = 0;
        nodes[node_count].selected = 0;
        node_count++;
    }
    free(all_pids);

    // Protect the calling process and its entire ancestor chain up to PID 1.
    pid_t self_pid = getpid();
    pid_t self_pgrp = getpgrp();
    pid_t cursor = self_pid;
    for (size_t hops = 0; hops < node_count && cursor > 1; hops++) {
        int idx = find_node_index(nodes, node_count, cursor);
        if (idx < 0 || nodes[idx].protected_proc) break;
        nodes[idx].protected_proc = 1;
        cursor = nodes[idx].ppid;
    }

    // Seed with root_pid, root_pid's process group (when distinct from ours),
    // and the PTY foreground process group (when distinct from ours).
    for (size_t i = 0; i < node_count; i++) {
        if (nodes[i].protected_proc) continue;
        if (root_pid > 1 && nodes[i].pid == root_pid) {
            nodes[i].selected = 1;
        } else if (root_pid > 1 && root_pid != self_pgrp && nodes[i].pgid == root_pid) {
            nodes[i].selected = 1;
        } else if (foreground_pgrp > 1 && foreground_pgrp != self_pgrp && nodes[i].pgid == foreground_pgrp) {
            nodes[i].selected = 1;
        }
    }

    // Expand recursively to all live descendants of any selected process.
    int changed = 1;
    while (changed) {
        changed = 0;
        for (size_t i = 0; i < node_count; i++) {
            if (nodes[i].selected || nodes[i].protected_proc || nodes[i].ppid <= 1) continue;
            int parent_idx = find_node_index(nodes, node_count, nodes[i].ppid);
            if (parent_idx >= 0 && nodes[parent_idx].selected) {
                nodes[i].selected = 1;
                changed = 1;
            }
        }
    }

    size_t written = 0;
    for (size_t i = 0; i < node_count && written < capacity; i++) {
        if (!nodes[i].selected) continue;
        entries[written].pid = nodes[i].pid;
        entries[written].pgid = nodes[i].pgid;
        entries[written].start_sec = nodes[i].start_sec;
        entries[written].start_usec = nodes[i].start_usec;
        written++;
    }

    free(nodes);
    return (int)written;
}
