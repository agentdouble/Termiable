#ifndef TERMIA_TERMINAL_PTY_H
#define TERMIA_TERMINAL_PTY_H

#include <stdint.h>
#include <sys/types.h>

typedef struct {
    pid_t pid;
    pid_t pgid;
    uint64_t start_sec;
    uint64_t start_usec;
} termia_process_entry_t;

int termia_process_directory(pid_t pid, char *path, size_t capacity);
int termia_process_info(pid_t pid, termia_process_entry_t *entry);
int termia_process_tree_snapshot(pid_t root_pid, pid_t foreground_pgrp,
                                 termia_process_entry_t *entries, size_t capacity);
int termia_pty_foreground_pgrp(int master);
int termia_pty_foreground_pids(int master, pid_t *pids, size_t capacity);
int termia_pty_foreground_file_paths(int master, char *paths, size_t capacity);

int termia_pty_open(const char *shell, const char *directory,
                    unsigned short columns, unsigned short rows,
                    int *master, pid_t *child);
int termia_pty_resize(int master, unsigned short columns, unsigned short rows);
int termia_pty_resize_pixels(int master, unsigned short columns, unsigned short rows,
                             unsigned short xpixel, unsigned short ypixel);
int termia_pty_open_process(const char *executable, const char *directory,
                    unsigned short columns, unsigned short rows,
                    const char * const *arguments, const char * const *extra_env,
                    int *master, pid_t *child);

#endif
