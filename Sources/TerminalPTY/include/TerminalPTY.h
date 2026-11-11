#ifndef TERMIA_TERMINAL_PTY_H
#define TERMIA_TERMINAL_PTY_H

#include <sys/types.h>

int termia_pty_open(const char *shell, const char *directory,
                    unsigned short columns, unsigned short rows,
                    int *master, pid_t *child);
int termia_pty_resize(int master, unsigned short columns, unsigned short rows);

#endif
