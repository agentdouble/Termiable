#include "TerminalPTY.h"
#include <errno.h>
#include <fcntl.h>
#include <libproc.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/resource.h>
#include <sys/wait.h>
#include <unistd.h>
#include <util.h>

extern char **environ;

int termia_process_directory(pid_t pid, char *path, size_t capacity) {
    struct proc_vnodepathinfo info;
    if (pid <= 0 || proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, sizeof(info)) != sizeof(info)) return -1;
    size_t length = strnlen(info.pvi_cdir.vip_path, sizeof(info.pvi_cdir.vip_path));
    if (!length || length >= capacity) return -1;
    memcpy(path, info.pvi_cdir.vip_path, length);
    path[length] = '\0';
    return 0;
}

int termia_pty_open(const char *shell, const char *directory,
                    unsigned short columns, unsigned short rows,
                    int *master, pid_t *child) {
    return termia_pty_open_process(shell, directory, columns, rows, NULL, NULL, master, child);
}

static int extra_env_has_key(const char * const *extra_env, size_t extra_count, const char *key, size_t key_len) {
    for (size_t item = 0; item < extra_count; item++) {
        if (!strncmp(extra_env[item], key, key_len) && extra_env[item][key_len] == '=') return 1;
    }
    return 0;
}

static int extra_env_has_nonempty_key(const char * const *extra_env, size_t extra_count, const char *key, size_t key_len) {
    for (size_t item = 0; item < extra_count; item++) {
        if (!strncmp(extra_env[item], key, key_len) && extra_env[item][key_len] == '=' && extra_env[item][key_len + 1] != '\0') {
            return 1;
        }
    }
    return 0;
}

int termia_pty_open_process(const char *shell, const char *directory,
                    unsigned short columns, unsigned short rows,
                    const char * const *arguments, const char * const *extra_env,
                    int *master, pid_t *child) {
    const char *basename = strrchr(shell, '/');
    basename = basename ? basename + 1 : shell;
    char *login_name = malloc(strlen(basename) + 2);
    if (!login_name) return ENOMEM;
    login_name[0] = '-';
    strcpy(login_name + 1, basename);
    char *argv[] = { login_name, NULL };

    size_t count = 0;
    while (environ[count]) count++;
    size_t extra_count = 0;
    while (extra_env && extra_env[extra_count]) extra_count++;
    char **env = calloc(count + extra_count + 7, sizeof(char *));
    if (!env) {
        free(login_name);
        return ENOMEM;
    }

    int is_login_shell = (arguments == NULL);
    int extra_has_shell = extra_env_has_key(extra_env, extra_count, "SHELL", 5);
    int extra_has_term = extra_env_has_key(extra_env, extra_count, "TERM", 4);
    int extra_has_colorterm = extra_env_has_key(extra_env, extra_count, "COLORTERM", 9);
    int extra_has_term_program = extra_env_has_key(extra_env, extra_count, "TERM_PROGRAM", 12);
    int has_color_preference =
        extra_env_has_key(extra_env, extra_count, "CLICOLOR", 8) ||
        extra_env_has_nonempty_key(extra_env, extra_count, "NO_COLOR", 8);
    int has_locale =
        extra_env_has_nonempty_key(extra_env, extra_count, "LANG", 4) ||
        extra_env_has_nonempty_key(extra_env, extra_count, "LC_ALL", 6) ||
        extra_env_has_nonempty_key(extra_env, extra_count, "LC_CTYPE", 8);

    size_t next = 0;
    for (size_t index = 0; index < count; index++) {
        char *value = environ[index];
        int overridden = 0;
        for (size_t item = 0; item < extra_count; item++) {
            const char *equals = strchr(extra_env[item], '=');
            size_t length = equals ? (size_t)(equals - extra_env[item]) : 0;
            if (length && !strncmp(value, extra_env[item], length) && value[length] == '=') overridden = 1;
        }
        if (overridden) continue;
        if (!strncmp(value, "CLICOLOR=", 9) ||
            (!strncmp(value, "NO_COLOR=", 9) && value[9] != '\0')) has_color_preference = 1;
        if (!strncmp(value, "LANG=", 5) || !strncmp(value, "LC_ALL=", 7) ||
            !strncmp(value, "LC_CTYPE=", 9)) {
            // Empty launch environments must not suppress the UTF-8 fallback.
            if (!strchr(value, '=')[1]) continue;
            has_locale = 1;
        }
        if (!strncmp(value, "TERM=", 5) || !strncmp(value, "COLORTERM=", 10) ||
            !strncmp(value, "TERM_PROGRAM=", 13) || !strncmp(value, "TERM_PROGRAM_VERSION=", 21) ||
            (is_login_shell && !strncmp(value, "SHELL=", 6))) continue;
        env[next++] = value;
    }

    char *shell_env = NULL;
    if (is_login_shell && !extra_has_shell) {
        shell_env = malloc(strlen(shell) + 7);
        if (!shell_env) {
            free(env);
            free(login_name);
            return ENOMEM;
        }
        strcpy(shell_env, "SHELL=");
        strcat(shell_env, shell);
        env[next++] = shell_env;
    }
    if (!extra_has_term) env[next++] = "TERM=xterm-256color";
    if (!extra_has_colorterm) env[next++] = "COLORTERM=truecolor";
    if (!extra_has_term_program) env[next++] = "TERM_PROGRAM=Mimpli";
    // BSD tools opt into automatic TTY colors separately from terminal capability.
    if (!has_color_preference) env[next++] = "CLICOLOR=1";
    if (!has_locale) env[next++] = "LANG=en_US.UTF-8";
    for (size_t index = 0; index < extra_count; index++) env[next++] = (char *)extra_env[index];

    struct winsize size = {
        .ws_row = rows,
        .ws_col = columns,
        .ws_xpixel = (unsigned short)(columns * 8),
        .ws_ypixel = (unsigned short)(rows * 18)
    };
    int max_fd = 65536;
    struct rlimit rl;
    if (getrlimit(RLIMIT_NOFILE, &rl) == 0 && rl.rlim_cur != RLIM_INFINITY && rl.rlim_cur < (rlim_t)max_fd) {
        max_fd = (int)rl.rlim_cur;
    }

    int sync_pipe[2] = { -1, -1 };
    if (pipe(sync_pipe) == 0) {
        for (int i = 0; i < 2; i++) {
            if (sync_pipe[i] < 3) {
                int moved = fcntl(sync_pipe[i], F_DUPFD_CLOEXEC, 3);
                close(sync_pipe[i]);
                sync_pipe[i] = moved;
            } else {
                (void)fcntl(sync_pipe[i], F_SETFD, FD_CLOEXEC);
            }
        }
        if (sync_pipe[0] < 0 || sync_pipe[1] < 0) {
            if (sync_pipe[0] >= 0) close(sync_pipe[0]);
            if (sync_pipe[1] >= 0) close(sync_pipe[1]);
            sync_pipe[0] = -1;
            sync_pipe[1] = -1;
        }
    }

    int fd = -1;
    pid_t pid = forkpty(&fd, NULL, NULL, &size);
    if (pid == 0) {
        if (sync_pipe[0] >= 0) close(sync_pipe[0]);
        sigset_t empty_mask;
        sigemptyset(&empty_mask);
        sigprocmask(SIG_SETMASK, &empty_mask, NULL);
        struct sigaction dfl;
        memset(&dfl, 0, sizeof(dfl));
        dfl.sa_handler = SIG_DFL;
        sigemptyset(&dfl.sa_mask);
        for (int sig = 1; sig < NSIG; sig++) {
            if (sig == SIGKILL || sig == SIGSTOP) continue;
            sigaction(sig, &dfl, NULL);
        }
        if (chdir(directory) == -1) _exit(126);
        if (sync_pipe[1] >= 0) close(sync_pipe[1]);
        for (int i = 3; i < max_fd; i++) {
            close(i);
        }
        execve(shell, arguments ? (char * const *)arguments : argv, env);
        _exit(127);
    }
    int error = pid < 0 ? errno : 0;
    if (sync_pipe[1] >= 0) close(sync_pipe[1]);
    if (!error && sync_pipe[0] >= 0) {
        char ready = 0;
        while (read(sync_pipe[0], &ready, 1) == -1 && errno == EINTR) {}
    }
    if (sync_pipe[0] >= 0) close(sync_pipe[0]);
    free(shell_env);
    free(env);
    free(login_name);
    if (error) return error;

    if (fcntl(fd, F_SETFD, FD_CLOEXEC) == -1 || fcntl(fd, F_SETFL, O_NONBLOCK) == -1) {
        error = errno;
        close(fd);
        kill(pid, SIGKILL);
        while (waitpid(pid, NULL, 0) == -1 && errno == EINTR) {}
        return error;
    }
    *master = fd;
    *child = pid;
    return 0;
}

int termia_pty_resize(int master, unsigned short columns, unsigned short rows) {
    return termia_pty_resize_pixels(master, columns, rows,
                                    (unsigned short)(columns * 8),
                                    (unsigned short)(rows * 18));
}

int termia_pty_resize_pixels(int master, unsigned short columns, unsigned short rows,
                             unsigned short xpixel, unsigned short ypixel) {
    struct winsize size = {
        .ws_row = rows,
        .ws_col = columns,
        .ws_xpixel = xpixel,
        .ws_ypixel = ypixel
    };
    return ioctl(master, TIOCSWINSZ, &size) == -1 ? errno : 0;
}
