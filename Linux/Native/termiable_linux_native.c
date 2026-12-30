#define _GNU_SOURCE
#include "termiable_linux_native.h"

#include <cairo.h>
#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <gtk/gtk.h>
#include <jsc/jsc.h>
#include <libsoup/soup.h>
#include <math.h>
#include <pango/pangocairo.h>
#include <pty.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>
#include <webkit/webkit.h>

/* ============================================================================
 * 1. POSIX PTY & FOREGROUND PROCESS INSPECTION
 * ============================================================================ */

static void close_extra_fds(int keep_fd) {
    DIR *dir = opendir("/proc/self/fd");
    if (dir) {
        int dir_fd = dirfd(dir);
        int fds[1024];
        int count = 0;
        struct dirent *entry;
        while ((entry = readdir(dir)) != NULL) {
            if (entry->d_name[0] == '.') continue;
            int fd = atoi(entry->d_name);
            if (fd >= 3 && fd != keep_fd && fd != dir_fd) {
                if (count < 1024) fds[count++] = fd;
                else close(fd);
            }
        }
        closedir(dir);
        for (int i = 0; i < count; i++) close(fds[i]);
        return;
    }
    long max_fd = sysconf(_SC_OPEN_MAX);
    if (max_fd < 0 || max_fd > 4096) max_fd = 1024;
    for (int fd = 3; fd < (int)max_fd; fd++) {
        if (fd != keep_fd) close(fd);
    }
}

int tl_pty_spawn(const char *executable, const char *const *argv, const char *const *envp,
                 const char *cwd, int cols, int rows, int xpixel, int ypixel,
                 int *out_pid, char *err_buf, int err_cap) {
    struct winsize ws;
    memset(&ws, 0, sizeof(ws));
    ws.ws_col = (unsigned short)(cols > 0 ? cols : 80);
    ws.ws_row = (unsigned short)(rows > 0 ? rows : 24);
    ws.ws_xpixel = (unsigned short)(xpixel >= 0 ? xpixel : 0);
    ws.ws_ypixel = (unsigned short)(ypixel >= 0 ? ypixel : 0);

    int master_fd = -1, slave_fd = -1;
    if (openpty(&master_fd, &slave_fd, NULL, NULL, &ws) != 0) {
        if (err_buf && err_cap > 0)
            snprintf(err_buf, (size_t)err_cap, "openpty failed: %s", strerror(errno));
        return -1;
    }

    int err_pipe[2] = {-1, -1};
    if (pipe2(err_pipe, O_CLOEXEC) != 0) {
        int saved = errno;
        close(master_fd);
        close(slave_fd);
        if (err_buf && err_cap > 0)
            snprintf(err_buf, (size_t)err_cap, "pipe2 failed: %s", strerror(saved));
        return -1;
    }

    pid_t pid = fork();
    if (pid < 0) {
        int saved = errno;
        close(err_pipe[0]);
        close(err_pipe[1]);
        close(master_fd);
        close(slave_fd);
        if (err_buf && err_cap > 0)
            snprintf(err_buf, (size_t)err_cap, "fork failed: %s", strerror(saved));
        return -1;
    }

    if (pid == 0) {
        close(master_fd);
        close(err_pipe[0]);

        setsid();
        (void)ioctl(slave_fd, TIOCSCTTY, 0);
        dup2(slave_fd, STDIN_FILENO);
        dup2(slave_fd, STDOUT_FILENO);
        dup2(slave_fd, STDERR_FILENO);
        if (slave_fd > STDERR_FILENO) close(slave_fd);

        int sigs[] = {SIGINT, SIGQUIT, SIGTERM, SIGHUP, SIGPIPE, SIGCHLD, SIGTSTP, SIGTTIN, SIGTTOU, SIGWINCH, SIGALRM};
        for (size_t i = 0; i < sizeof(sigs) / sizeof(sigs[0]); i++)
            signal(sigs[i], SIG_DFL);
        sigset_t empty_mask;
        sigemptyset(&empty_mask);
        sigprocmask(SIG_SETMASK, &empty_mask, NULL);

        close_extra_fds(err_pipe[1]);

        if (cwd && cwd[0] != '\0') {
            if (chdir(cwd) != 0) {
                int err = errno;
                ssize_t ignored = write(err_pipe[1], &err, sizeof(err));
                (void)ignored;
                _exit(126);
            }
        }

        if (envp) {
            clearenv();
            for (int i = 0; envp[i] != NULL; i++)
                putenv(strdup(envp[i]));
        }

        execvp(executable, (char *const *)argv);
        int exec_err = errno;
        ssize_t ignored = write(err_pipe[1], &exec_err, sizeof(exec_err));
        (void)ignored;
        _exit(127);
    }

    close(slave_fd);
    close(err_pipe[1]);
    fcntl(master_fd, F_SETFD, FD_CLOEXEC);

    int child_err = 0;
    ssize_t n = read(err_pipe[0], &child_err, sizeof(child_err));
    close(err_pipe[0]);
    if (n > 0 && child_err != 0) {
        close(master_fd);
        waitpid(pid, NULL, 0);
        if (err_buf && err_cap > 0)
            snprintf(err_buf, (size_t)err_cap, "spawn failed: %s", strerror(child_err));
        return -1;
    }

    if (out_pid) *out_pid = (int)pid;
    return master_fd;
}

int tl_pty_read(int master_fd, uint8_t *buf, int cap) {
    if (master_fd < 0 || !buf || cap <= 0) return -1;
    ssize_t n;
    do {
        n = read(master_fd, buf, (size_t)cap);
    } while (n < 0 && errno == EINTR);
    if (n < 0 && errno == EIO) return 0; /* Linux PTY EOF returns EIO */
    return (int)n;
}

int tl_pty_write(int master_fd, const uint8_t *buf, int len) {
    if (master_fd < 0 || !buf || len <= 0) return 0;
    int total = 0;
    while (total < len) {
        ssize_t n = write(master_fd, buf + total, (size_t)(len - total));
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        total += (int)n;
    }
    return total;
}

int tl_pty_resize(int master_fd, int cols, int rows, int xpixel, int ypixel) {
    if (master_fd < 0) return -1;
    struct winsize ws;
    memset(&ws, 0, sizeof(ws));
    ws.ws_col = (unsigned short)(cols > 0 ? cols : 80);
    ws.ws_row = (unsigned short)(rows > 0 ? rows : 24);
    ws.ws_xpixel = (unsigned short)(xpixel >= 0 ? xpixel : 0);
    ws.ws_ypixel = (unsigned short)(ypixel >= 0 ? ypixel : 0);
    return ioctl(master_fd, TIOCSWINSZ, &ws);
}

void tl_pty_close(int master_fd) {
    if (master_fd >= 0) close(master_fd);
}

int tl_pty_wait_nonblock(int pid, int *out_exit_code) {
    if (pid <= 0) return -1;
    int status = 0;
    pid_t res = waitpid((pid_t)pid, &status, WNOHANG);
    if (res == 0) return 0;
    if (res < 0) return -1;
    if (out_exit_code) {
        if (WIFEXITED(status)) *out_exit_code = WEXITSTATUS(status);
        else if (WIFSIGNALED(status)) *out_exit_code = 128 + WTERMSIG(status);
        else *out_exit_code = 1;
    }
    return 1;
}

typedef struct {
    int pid;
    int ppid;
    int pgrp;
    unsigned long long start_ticks;
    char comm[64];
} proc_entry_t;

static int parse_proc_stat(int pid, proc_entry_t *out) {
    char path[64], buf[1024];
    snprintf(path, sizeof(path), "/proc/%d/stat", pid);
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return 0;
    ssize_t n = read(fd, buf, sizeof(buf) - 1);
    close(fd);
    if (n <= 0) return 0;
    buf[n] = '\0';

    char *lparen = strchr(buf, '(');
    char *rparen = strrchr(buf, ')');
    if (!lparen || !rparen || rparen <= lparen) return 0;

    size_t clen = (size_t)(rparen - lparen - 1);
    if (clen >= sizeof(out->comm)) clen = sizeof(out->comm) - 1;
    memcpy(out->comm, lparen + 1, clen);
    out->comm[clen] = '\0';
    out->pid = pid;

    /* Fields after ") ": state(3), ppid(4), pgrp(5) ... starttime(22 => 19th token after ')') */
    char *p = rparen + 2;
    char *save = NULL;
    int field = 3;
    out->ppid = 0;
    out->pgrp = 0;
    out->start_ticks = 0;
    for (char *tok = strtok_r(p, " ", &save); tok != NULL; tok = strtok_r(NULL, " ", &save), field++) {
        if (field == 4) out->ppid = atoi(tok);
        else if (field == 5) out->pgrp = atoi(tok);
        else if (field == 22) {
            out->start_ticks = strtoull(tok, NULL, 10);
            break;
        }
    }
    return 1;
}

static int collect_proc_table(proc_entry_t **out_list) {
    DIR *dir = opendir("/proc");
    if (!dir) return 0;
    int cap = 256, count = 0;
    proc_entry_t *list = malloc((size_t)cap * sizeof(proc_entry_t));
    if (!list) { closedir(dir); return 0; }

    struct dirent *entry;
    while ((entry = readdir(dir)) != NULL) {
        if (!isdigit((unsigned char)entry->d_name[0])) continue;
        int pid = atoi(entry->d_name);
        if (pid <= 1) continue;
        if (count == cap) {
            cap *= 2;
            proc_entry_t *grown = realloc(list, (size_t)cap * sizeof(proc_entry_t));
            if (!grown) break;
            list = grown;
        }
        if (parse_proc_stat(pid, &list[count])) count++;
    }
    closedir(dir);
    *out_list = list;
    return count;
}

void tl_pty_terminate_tree(int root_pid, int master_fd) {
    if (master_fd >= 0) close(master_fd);
    if (root_pid <= 1) return;

    proc_entry_t *all = NULL;
    int total = collect_proc_table(&all);
    int targets[512];
    int target_count = 0;
    targets[target_count++] = root_pid;

    if (all && total > 0) {
        int added = 1;
        while (added && target_count < 512) {
            added = 0;
            for (int i = 0; i < total && target_count < 512; i++) {
                int p = all[i].pid;
                int already = 0;
                for (int k = 0; k < target_count; k++) {
                    if (targets[k] == p) { already = 1; break; }
                }
                if (already) continue;
                for (int k = 0; k < target_count; k++) {
                    if (all[i].ppid == targets[k] || all[i].pgrp == root_pid) {
                        targets[target_count++] = p;
                        added = 1;
                        break;
                    }
                }
            }
        }
        free(all);
    }

    kill((pid_t)(-root_pid), SIGHUP);
    kill((pid_t)(-root_pid), SIGTERM);
    for (int i = target_count - 1; i >= 0; i--) {
        kill((pid_t)targets[i], SIGHUP);
        kill((pid_t)targets[i], SIGTERM);
    }

    struct timespec ts = {0, 40 * 1000 * 1000}; /* 40ms * 8 = 320ms grace */
    for (int step = 0; step < 8; step++) {
        (void)waitpid((pid_t)root_pid, NULL, WNOHANG);
        int any_alive = 0;
        for (int i = 0; i < target_count; i++) {
            if (kill((pid_t)targets[i], 0) == 0) { any_alive = 1; break; }
        }
        if (!any_alive) return;
        nanosleep(&ts, NULL);
    }

    kill((pid_t)(-root_pid), SIGKILL);
    for (int i = target_count - 1; i >= 0; i--)
        kill((pid_t)targets[i], SIGKILL);
    (void)waitpid((pid_t)root_pid, NULL, WNOHANG);
}

int tl_pty_foreground_cwd(int master_fd, int root_pid, char *out_buf, int cap) {
    if (!out_buf || cap <= 1) return 0;
    pid_t fg = master_fd >= 0 ? tcgetpgrp(master_fd) : -1;
    if (fg <= 0) fg = (pid_t)root_pid;
    if (fg <= 0) return 0;

    char link_path[64];
    snprintf(link_path, sizeof(link_path), "/proc/%d/cwd", (int)fg);
    ssize_t n = readlink(link_path, out_buf, (size_t)(cap - 1));
    if (n <= 0 && fg != (pid_t)root_pid && root_pid > 0) {
        snprintf(link_path, sizeof(link_path), "/proc/%d/cwd", root_pid);
        n = readlink(link_path, out_buf, (size_t)(cap - 1));
    }
    if (n <= 0) return 0;
    out_buf[n] = '\0';
    return (int)n;
}

static unsigned long long boot_time_seconds(void) {
    static unsigned long long cached = 0;
    if (cached != 0) return cached;
    FILE *f = fopen("/proc/stat", "r");
    if (!f) return 0;
    char line[256];
    while (fgets(line, sizeof(line), f)) {
        if (strncmp(line, "btime ", 6) == 0) {
            cached = strtoull(line + 6, NULL, 10);
            break;
        }
    }
    fclose(f);
    return cached;
}

static void json_append_escaped(GString *s, const char *str) {
    g_string_append_c(s, '"');
    for (const unsigned char *p = (const unsigned char *)str; *p; p++) {
        if (*p == '"' || *p == '\\') { g_string_append_c(s, '\\'); g_string_append_c(s, (char)*p); }
        else if (*p == '\n') g_string_append(s, "\\n");
        else if (*p == '\r') g_string_append(s, "\\r");
        else if (*p == '\t') g_string_append(s, "\\t");
        else if (*p >= 0x20) g_string_append_c(s, (char)*p);
    }
    g_string_append_c(s, '"');
}

static int is_shell_comm(const char *comm) {
    return strcmp(comm, "bash") == 0 || strcmp(comm, "zsh") == 0 ||
           strcmp(comm, "fish") == 0 || strcmp(comm, "sh") == 0 ||
           strcmp(comm, "dash") == 0;
}

int tl_pty_foreground_info(int master_fd, int root_pid, char *json_buf, int cap) {
    if (!json_buf || cap <= 2) return 0;
    pid_t fg = master_fd >= 0 ? tcgetpgrp(master_fd) : -1;
    if (fg <= 0) fg = (pid_t)root_pid;
    if (fg <= 0) return 0;

    proc_entry_t *all = NULL;
    int total = collect_proc_table(&all);
    long hz = sysconf(_SC_CLK_TCK);
    if (hz <= 0) hz = 100;
    unsigned long long btime = boot_time_seconds();

    GString *json = g_string_sized_new(1024);
    g_string_append_printf(json, "{\"fg_pgrp\":%d,\"pids\":[", (int)fg);

    GHashTable *seen_files = g_hash_table_new_full(g_str_hash, g_str_equal, g_free, NULL);
    GPtrArray *file_list = g_ptr_array_new();

    int pid_written = 0;
    int only_shells = 1;
    int any_fg = 0;

    for (int i = 0; i < total; i++) {
        if (all[i].pgrp != (int)fg && all[i].pid != (int)fg) continue;
        any_fg = 1;
        if (!is_shell_comm(all[i].comm)) only_shells = 0;
        unsigned long long started_ms = btime > 0
            ? (btime * 1000ULL) + (all[i].start_ticks * 1000ULL / (unsigned long long)hz)
            : 0;
        if (pid_written++) g_string_append_c(json, ',');
        g_string_append_printf(json, "{\"pid\":%d,\"started_ms\":%llu,\"comm\":", all[i].pid, started_ms);
        json_append_escaped(json, all[i].comm);
        g_string_append_c(json, '}');

        char fd_dir_path[64];
        snprintf(fd_dir_path, sizeof(fd_dir_path), "/proc/%d/fd", all[i].pid);
        DIR *fdir = opendir(fd_dir_path);
        if (fdir) {
            struct dirent *fe;
            char target[PATH_MAX];
            char lpath[512];
            while ((fe = readdir(fdir)) != NULL && file_list->len < 256) {
                if (fe->d_name[0] == '.') continue;
                snprintf(lpath, sizeof(lpath), "/proc/%d/fd/%s", all[i].pid, fe->d_name);
                ssize_t rl = readlink(lpath, target, sizeof(target) - 1);
                if (rl <= 1) continue;
                target[rl] = '\0';
                if (target[0] != '/') continue;
                if (!g_hash_table_contains(seen_files, target)) {
                    char *dup = g_strdup(target);
                    g_hash_table_add(seen_files, dup);
                    g_ptr_array_add(file_list, dup);
                }
            }
            closedir(fdir);
        }
    }
    if (all) free(all);

    g_string_append_printf(json, "],\"is_shell\":%s,\"files\":[", (any_fg && only_shells) ? "true" : "false");
    for (guint i = 0; i < file_list->len; i++) {
        if (i > 0) g_string_append_c(json, ',');
        json_append_escaped(json, (const char *)g_ptr_array_index(file_list, i));
    }
    g_string_append(json, "]}");

    g_ptr_array_free(file_list, TRUE);
    g_hash_table_destroy(seen_files);

    int out_len = (int)json->len;
    if (out_len >= cap) out_len = cap - 1;
    memcpy(json_buf, json->str, (size_t)out_len);
    json_buf[out_len] = '\0';
    g_string_free(json, TRUE);
    return out_len;
}

/* ============================================================================
 * 2. GTK4 CORE, MAIN LOOP & CSS
 * ============================================================================ */

static GMainLoop *g_main_loop = NULL;
static GtkCssProvider *g_css_provider = NULL;

int tl_gtk_init(void) {
    return gtk_init_check() ? 1 : 0;
}

void tl_gtk_main_run(void) {
    if (!g_main_loop)
        g_main_loop = g_main_loop_new(NULL, FALSE);
    g_main_loop_run(g_main_loop);
}

void tl_gtk_main_quit(void) {
    if (g_main_loop && g_main_loop_is_running(g_main_loop))
        g_main_loop_quit(g_main_loop);
}

typedef struct {
    tl_void_cb cb;
    void *data;
} dispatch_ctx_t;

static gboolean on_idle_dispatch(gpointer raw) {
    dispatch_ctx_t *ctx = (dispatch_ctx_t *)raw;
    if (ctx->cb) ctx->cb(ctx->data);
    g_free(ctx);
    return G_SOURCE_REMOVE;
}

void tl_gtk_dispatch(tl_void_cb cb, void *user_data) {
    dispatch_ctx_t *ctx = g_new0(dispatch_ctx_t, 1);
    ctx->cb = cb;
    ctx->data = user_data;
    g_idle_add_full(G_PRIORITY_DEFAULT, on_idle_dispatch, ctx, NULL);
}

typedef struct {
    tl_bool_cb cb;
    void *data;
} timer_ctx_t;

static gboolean on_timeout_tick(gpointer raw) {
    timer_ctx_t *ctx = (timer_ctx_t *)raw;
    return (ctx->cb && ctx->cb(ctx->data)) ? G_SOURCE_CONTINUE : G_SOURCE_REMOVE;
}

uint32_t tl_gtk_timeout_add(uint32_t interval_ms, tl_bool_cb cb, void *user_data) {
    timer_ctx_t *ctx = g_new0(timer_ctx_t, 1);
    ctx->cb = cb;
    ctx->data = user_data;
    return g_timeout_add_full(G_PRIORITY_DEFAULT, interval_ms, on_timeout_tick, ctx, g_free);
}

void tl_gtk_source_remove(uint32_t source_id) {
    if (source_id != 0) g_source_remove(source_id);
}

void tl_gtk_apply_css(const char *css_utf8) {
    GdkDisplay *display = gdk_display_get_default();
    if (!display || !css_utf8) return;
    if (!g_css_provider) {
        g_css_provider = gtk_css_provider_new();
        gtk_style_context_add_provider_for_display(display, GTK_STYLE_PROVIDER(g_css_provider),
                                                   GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);
    }
    gtk_css_provider_load_from_string(g_css_provider, css_utf8);
}

void tl_gtk_set_prefer_dark(int prefer_dark) {
    GtkSettings *settings = gtk_settings_get_default();
    if (settings)
        g_object_set(settings, "gtk-application-prefer-dark-theme", prefer_dark ? TRUE : FALSE, NULL);
}

/* ============================================================================
 * 3. GTK4 WINDOWS & WIDGETS
 * ============================================================================ */

typedef struct {
    tl_bool_cb on_close;
    tl_int_cb on_active;
    void *data;
} win_ctx_t;

static gboolean on_win_close_request(GtkWindow *win, gpointer raw) {
    (void)win;
    win_ctx_t *ctx = (win_ctx_t *)raw;
    if (ctx && ctx->on_close)
        return ctx->on_close(ctx->data) ? TRUE : FALSE;
    return FALSE;
}

static void on_win_active_notify(GObject *obj, GParamSpec *pspec, gpointer raw) {
    (void)pspec;
    win_ctx_t *ctx = (win_ctx_t *)raw;
    if (ctx && ctx->on_active)
        ctx->on_active(ctx->data, gtk_window_is_active(GTK_WINDOW(obj)) ? 1 : 0);
}

void *tl_gtk_window_new(const char *title, int width, int height, int min_w, int min_h,
                        tl_bool_cb on_close_req, tl_int_cb on_active_changed, void *user_data) {
    GtkWidget *win = gtk_window_new();
    if (title) gtk_window_set_title(GTK_WINDOW(win), title);
    gtk_window_set_default_size(GTK_WINDOW(win), width, height);
    if (min_w > 0 || min_h > 0)
        gtk_widget_set_size_request(win, min_w, min_h);

    win_ctx_t *ctx = g_new0(win_ctx_t, 1);
    ctx->on_close = on_close_req;
    ctx->on_active = on_active_changed;
    ctx->data = user_data;
    g_object_set_data_full(G_OBJECT(win), "tl-win-ctx", ctx, g_free);

    if (on_close_req)
        g_signal_connect(win, "close-request", G_CALLBACK(on_win_close_request), ctx);
    if (on_active_changed)
        g_signal_connect(win, "notify::is-active", G_CALLBACK(on_win_active_notify), ctx);
    return win;
}

void *tl_gtk_dialog_new(void *parent_window, const char *title, int width, int height, int modal,
                        tl_bool_cb on_close_req, void *user_data) {
    GtkWidget *win = tl_gtk_window_new(title, width, height, 240, 140, on_close_req, NULL, user_data);
    if (parent_window)
        gtk_window_set_transient_for(GTK_WINDOW(win), GTK_WINDOW(parent_window));
    gtk_window_set_modal(GTK_WINDOW(win), modal ? TRUE : FALSE);
    return win;
}

void tl_gtk_window_set_title(void *window, const char *title) {
    if (window) gtk_window_set_title(GTK_WINDOW(window), title ? title : "");
}

void tl_gtk_window_set_child(void *window, void *child) {
    if (window) gtk_window_set_child(GTK_WINDOW(window), child ? GTK_WIDGET(child) : NULL);
}

void tl_gtk_window_present(void *window) {
    if (window) gtk_window_present(GTK_WINDOW(window));
}

void tl_gtk_window_close(void *window) {
    if (window) gtk_window_close(GTK_WINDOW(window));
}

void tl_gtk_window_destroy(void *window) {
    if (window) gtk_window_destroy(GTK_WINDOW(window));
}

int tl_gtk_window_is_active(void *window) {
    return (window && gtk_window_is_active(GTK_WINDOW(window))) ? 1 : 0;
}

void *tl_gtk_box_new(int vertical, int spacing) {
    return gtk_box_new(vertical ? GTK_ORIENTATION_VERTICAL : GTK_ORIENTATION_HORIZONTAL, spacing);
}

void tl_gtk_box_append(void *box, void *child) {
    if (box && child) gtk_box_append(GTK_BOX(box), GTK_WIDGET(child));
}

void tl_gtk_box_remove(void *box, void *child) {
    if (box && child && gtk_widget_get_parent(GTK_WIDGET(child)) == GTK_WIDGET(box))
        gtk_box_remove(GTK_BOX(box), GTK_WIDGET(child));
}

void tl_gtk_box_clear(void *box) {
    if (!box) return;
    GtkWidget *child;
    while ((child = gtk_widget_get_first_child(GTK_WIDGET(box))) != NULL)
        gtk_box_remove(GTK_BOX(box), child);
}

void tl_gtk_widget_retain(void *widget) {
    if (widget && GTK_IS_WIDGET(widget))
        g_object_ref_sink(widget);
}

void tl_gtk_widget_release(void *widget) {
    if (widget && GTK_IS_WIDGET(widget))
        g_object_unref(widget);
}

void tl_gtk_widget_detach(void *widget) {
    if (!widget || !GTK_IS_WIDGET(widget)) return;
    GtkWidget *w = GTK_WIDGET(widget);
    GtkWidget *parent = gtk_widget_get_parent(w);
    if (!parent) return;
    g_object_ref(w);
    if (GTK_IS_BOX(parent)) {
        gtk_box_remove(GTK_BOX(parent), w);
    } else if (GTK_IS_PANED(parent)) {
        if (gtk_paned_get_start_child(GTK_PANED(parent)) == w)
            gtk_paned_set_start_child(GTK_PANED(parent), NULL);
        if (gtk_paned_get_end_child(GTK_PANED(parent)) == w)
            gtk_paned_set_end_child(GTK_PANED(parent), NULL);
    } else if (GTK_IS_SCROLLED_WINDOW(parent)) {
        gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(parent), NULL);
    } else if (GTK_IS_OVERLAY(parent)) {
        gtk_overlay_set_child(GTK_OVERLAY(parent), NULL);
    } else {
        gtk_widget_unparent(w);
    }
    g_object_unref(w);
}

void *tl_gtk_overlay_new(void) { return gtk_overlay_new(); }

void tl_gtk_overlay_set_child(void *overlay, void *child) {
    if (overlay) gtk_overlay_set_child(GTK_OVERLAY(overlay), child ? GTK_WIDGET(child) : NULL);
}

void tl_gtk_overlay_add_overlay(void *overlay, void *widget) {
    if (overlay && widget) gtk_overlay_add_overlay(GTK_OVERLAY(overlay), GTK_WIDGET(widget));
}

void *tl_gtk_paned_new(int vertical) {
    GtkWidget *p = gtk_paned_new(vertical ? GTK_ORIENTATION_VERTICAL : GTK_ORIENTATION_HORIZONTAL);
    gtk_paned_set_wide_handle(GTK_PANED(p), TRUE);
    return p;
}

void tl_gtk_paned_set_children(void *paned, void *start_child, void *end_child,
                               int resize_start, int shrink_start, int resize_end, int shrink_end) {
    if (!paned) return;
    gtk_paned_set_start_child(GTK_PANED(paned), start_child ? GTK_WIDGET(start_child) : NULL);
    gtk_paned_set_end_child(GTK_PANED(paned), end_child ? GTK_WIDGET(end_child) : NULL);
    gtk_paned_set_resize_start_child(GTK_PANED(paned), resize_start ? TRUE : FALSE);
    gtk_paned_set_shrink_start_child(GTK_PANED(paned), shrink_start ? TRUE : FALSE);
    gtk_paned_set_resize_end_child(GTK_PANED(paned), resize_end ? TRUE : FALSE);
    gtk_paned_set_shrink_end_child(GTK_PANED(paned), shrink_end ? TRUE : FALSE);
}

void tl_gtk_paned_set_position(void *paned, int position) {
    if (paned) gtk_paned_set_position(GTK_PANED(paned), position);
}

int tl_gtk_paned_get_position(void *paned) {
    return paned ? gtk_paned_get_position(GTK_PANED(paned)) : 0;
}

typedef struct { tl_int_cb cb; void *data; } int_ctx_t;

static void on_paned_pos_notify(GObject *obj, GParamSpec *pspec, gpointer raw) {
    (void)pspec;
    int_ctx_t *ctx = (int_ctx_t *)raw;
    if (ctx && ctx->cb)
        ctx->cb(ctx->data, gtk_paned_get_position(GTK_PANED(obj)));
}

void tl_gtk_paned_connect_position(void *paned, tl_int_cb on_pos, void *user_data) {
    if (!paned || !on_pos) return;
    int_ctx_t *ctx = g_new0(int_ctx_t, 1);
    ctx->cb = on_pos;
    ctx->data = user_data;
    g_object_set_data_full(G_OBJECT(paned), "tl-paned-ctx", ctx, g_free);
    g_signal_connect(paned, "notify::position", G_CALLBACK(on_paned_pos_notify), ctx);
}

/* policy: 0 = AUTOMATIC, 1 = NEVER, 2 = ALWAYS */
static GtkPolicyType to_policy(int p) {
    return p == 1 ? GTK_POLICY_NEVER : (p == 2 ? GTK_POLICY_ALWAYS : GTK_POLICY_AUTOMATIC);
}

void *tl_gtk_scrolled_new(int h_policy, int v_policy) {
    GtkWidget *sw = gtk_scrolled_window_new();
    gtk_scrolled_window_set_policy(GTK_SCROLLED_WINDOW(sw), to_policy(h_policy), to_policy(v_policy));
    return sw;
}

void tl_gtk_scrolled_set_child(void *scrolled, void *child) {
    if (scrolled) gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(scrolled), child ? GTK_WIDGET(child) : NULL);
}

void tl_gtk_scrolled_scroll_to_bottom(void *scrolled) {
    if (!scrolled) return;
    GtkAdjustment *adj = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(scrolled));
    if (adj)
        gtk_adjustment_set_value(adj, gtk_adjustment_get_upper(adj) - gtk_adjustment_get_page_size(adj));
}

static void on_sync_vadj(GtkAdjustment *src, gpointer dst_raw) {
    GtkAdjustment *dst = GTK_ADJUSTMENT(dst_raw);
    double v = gtk_adjustment_get_value(src);
    if (fabs(gtk_adjustment_get_value(dst) - v) > 0.5)
        gtk_adjustment_set_value(dst, v);
}

void tl_gtk_scrolled_sync_vertical(void *scrolled_a, void *scrolled_b) {
    if (!scrolled_a || !scrolled_b) return;
    GtkAdjustment *a = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(scrolled_a));
    GtkAdjustment *b = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(scrolled_b));
    if (a && b) {
        g_signal_connect(a, "value-changed", G_CALLBACK(on_sync_vadj), b);
        g_signal_connect(b, "value-changed", G_CALLBACK(on_sync_vadj), a);
    }
}

double tl_gtk_scrolled_get_vvalue(void *scrolled) {
    if (!scrolled) return 0.0;
    GtkAdjustment *a = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(scrolled));
    return a ? gtk_adjustment_get_value(a) : 0.0;
}

void tl_gtk_scrolled_set_vvalue(void *scrolled, double value) {
    if (!scrolled) return;
    GtkAdjustment *a = gtk_scrolled_window_get_vadjustment(GTK_SCROLLED_WINDOW(scrolled));
    if (a) gtk_adjustment_set_value(a, value);
}

void *tl_gtk_label_new(const char *text, int selectable, int wrap, float xalign) {
    GtkWidget *lbl = gtk_label_new(text ? text : "");
    gtk_label_set_selectable(GTK_LABEL(lbl), selectable ? TRUE : FALSE);
    gtk_label_set_wrap(GTK_LABEL(lbl), wrap ? TRUE : FALSE);
    if (wrap) gtk_label_set_wrap_mode(GTK_LABEL(lbl), PANGO_WRAP_WORD_CHAR);
    gtk_label_set_xalign(GTK_LABEL(lbl), xalign);
    return lbl;
}

void tl_gtk_label_set_text(void *label, const char *text) {
    if (label) gtk_label_set_text(GTK_LABEL(label), text ? text : "");
}

void tl_gtk_label_set_ellipsize(void *label, int mode) {
    if (!label) return;
    PangoEllipsizeMode m = mode == 1 ? PANGO_ELLIPSIZE_START :
                           mode == 2 ? PANGO_ELLIPSIZE_MIDDLE :
                           mode == 3 ? PANGO_ELLIPSIZE_END : PANGO_ELLIPSIZE_NONE;
    gtk_label_set_ellipsize(GTK_LABEL(label), m);
}

static void on_btn_clicked(GtkButton *btn, gpointer raw) {
    (void)btn;
    dispatch_ctx_t *ctx = (dispatch_ctx_t *)raw;
    if (ctx && ctx->cb) ctx->cb(ctx->data);
}

void *tl_gtk_button_new(const char *label, tl_void_cb on_click, void *user_data) {
    GtkWidget *btn = label ? gtk_button_new_with_label(label) : gtk_button_new();
    if (on_click) {
        dispatch_ctx_t *ctx = g_new0(dispatch_ctx_t, 1);
        ctx->cb = on_click;
        ctx->data = user_data;
        g_object_set_data_full(G_OBJECT(btn), "tl-btn-ctx", ctx, g_free);
        g_signal_connect(btn, "clicked", G_CALLBACK(on_btn_clicked), ctx);
    }
    return btn;
}

void tl_gtk_button_set_label(void *button, const char *label) {
    if (button) gtk_button_set_label(GTK_BUTTON(button), label ? label : "");
}

void tl_gtk_button_set_child(void *button, void *child) {
    if (button) gtk_button_set_child(GTK_BUTTON(button), child ? GTK_WIDGET(child) : NULL);
}

static void on_chk_toggled(GtkCheckButton *chk, gpointer raw) {
    int_ctx_t *ctx = (int_ctx_t *)raw;
    if (ctx && ctx->cb) ctx->cb(ctx->data, gtk_check_button_get_active(chk) ? 1 : 0);
}

void *tl_gtk_check_new(const char *label, int active, tl_int_cb on_toggled, void *user_data) {
    GtkWidget *chk = gtk_check_button_new_with_label(label ? label : "");
    gtk_check_button_set_active(GTK_CHECK_BUTTON(chk), active ? TRUE : FALSE);
    if (on_toggled) {
        int_ctx_t *ctx = g_new0(int_ctx_t, 1);
        ctx->cb = on_toggled;
        ctx->data = user_data;
        g_object_set_data_full(G_OBJECT(chk), "tl-chk-ctx", ctx, g_free);
        g_signal_connect(chk, "toggled", G_CALLBACK(on_chk_toggled), ctx);
    }
    return chk;
}

int tl_gtk_check_get_active(void *check) {
    return (check && gtk_check_button_get_active(GTK_CHECK_BUTTON(check))) ? 1 : 0;
}

void tl_gtk_check_set_active(void *check, int active) {
    if (check) gtk_check_button_set_active(GTK_CHECK_BUTTON(check), active ? TRUE : FALSE);
}

typedef struct {
    tl_text_cb on_changed;
    tl_void_cb on_activate;
    void *data;
} entry_ctx_t;

static void on_entry_changed(GtkEditable *ed, gpointer raw) {
    entry_ctx_t *ctx = (entry_ctx_t *)raw;
    if (ctx && ctx->on_changed)
        ctx->on_changed(ctx->data, gtk_editable_get_text(ed));
}

static void on_entry_activate(GtkEntry *e, gpointer raw) {
    (void)e;
    entry_ctx_t *ctx = (entry_ctx_t *)raw;
    if (ctx && ctx->on_activate)
        ctx->on_activate(ctx->data);
}

void *tl_gtk_entry_new(const char *text, const char *placeholder, tl_text_cb on_changed, tl_void_cb on_activate, void *user_data) {
    GtkWidget *e = gtk_entry_new();
    if (placeholder) gtk_entry_set_placeholder_text(GTK_ENTRY(e), placeholder);
    if (text) gtk_editable_set_text(GTK_EDITABLE(e), text);
    if (on_changed || on_activate) {
        entry_ctx_t *ctx = g_new0(entry_ctx_t, 1);
        ctx->on_changed = on_changed;
        ctx->on_activate = on_activate;
        ctx->data = user_data;
        g_object_set_data_full(G_OBJECT(e), "tl-entry-ctx", ctx, g_free);
        if (on_changed) g_signal_connect(e, "changed", G_CALLBACK(on_entry_changed), ctx);
        if (on_activate) g_signal_connect(e, "activate", G_CALLBACK(on_entry_activate), ctx);
    }
    return e;
}

void tl_gtk_entry_set_text(void *entry, const char *text) {
    if (entry) gtk_editable_set_text(GTK_EDITABLE(entry), text ? text : "");
}

const char *tl_gtk_entry_get_text(void *entry) {
    return entry ? gtk_editable_get_text(GTK_EDITABLE(entry)) : "";
}

static char **make_strv(const char *const *items, int count) {
    char **arr = g_new0(char *, (size_t)(count + 1));
    for (int i = 0; i < count; i++)
        arr[i] = g_strdup(items[i] ? items[i] : "");
    arr[count] = NULL;
    return arr;
}

static void on_dd_selected(GObject *obj, GParamSpec *pspec, gpointer raw) {
    (void)pspec;
    int_ctx_t *ctx = (int_ctx_t *)raw;
    if (!ctx || !ctx->cb) return;
    guint sel = gtk_drop_down_get_selected(GTK_DROP_DOWN(obj));
    ctx->cb(ctx->data, sel == GTK_INVALID_LIST_POSITION ? -1 : (int)sel);
}

void *tl_gtk_dropdown_new(const char *const *items, int count, int selected, tl_int_cb on_changed, void *user_data) {
    char **strv = make_strv(items, count);
    GtkWidget *dd = gtk_drop_down_new_from_strings((const char *const *)strv);
    g_strfreev(strv);
    if (selected >= 0 && selected < count)
        gtk_drop_down_set_selected(GTK_DROP_DOWN(dd), (guint)selected);
    if (on_changed) {
        int_ctx_t *ctx = g_new0(int_ctx_t, 1);
        ctx->cb = on_changed;
        ctx->data = user_data;
        g_object_set_data_full(G_OBJECT(dd), "tl-dd-ctx", ctx, g_free);
        g_signal_connect(dd, "notify::selected", G_CALLBACK(on_dd_selected), ctx);
    }
    return dd;
}

void tl_gtk_dropdown_set_items(void *dropdown, const char *const *items, int count, int selected) {
    if (!dropdown) return;
    char **strv = make_strv(items, count);
    GtkStringList *list = gtk_string_list_new((const char *const *)strv);
    g_strfreev(strv);
    gtk_drop_down_set_model(GTK_DROP_DOWN(dropdown), G_LIST_MODEL(list));
    g_object_unref(list);
    if (selected >= 0 && selected < count)
        gtk_drop_down_set_selected(GTK_DROP_DOWN(dropdown), (guint)selected);
}

int tl_gtk_dropdown_get_selected(void *dropdown) {
    if (!dropdown) return -1;
    guint sel = gtk_drop_down_get_selected(GTK_DROP_DOWN(dropdown));
    return sel == GTK_INVALID_LIST_POSITION ? -1 : (int)sel;
}

void tl_gtk_dropdown_set_selected(void *dropdown, int selected) {
    if (dropdown && selected >= 0)
        gtk_drop_down_set_selected(GTK_DROP_DOWN(dropdown), (guint)selected);
}

static void on_tv_buf_changed(GtkTextBuffer *buf, gpointer raw) {
    (void)buf;
    dispatch_ctx_t *ctx = (dispatch_ctx_t *)raw;
    if (ctx && ctx->cb) ctx->cb(ctx->data);
}

void *tl_gtk_textview_new(int monospace, int editable, int wrap, tl_void_cb on_changed, void *user_data) {
    GtkWidget *tv = gtk_text_view_new();
    gtk_text_view_set_monospace(GTK_TEXT_VIEW(tv), monospace ? TRUE : FALSE);
    gtk_text_view_set_editable(GTK_TEXT_VIEW(tv), editable ? TRUE : FALSE);
    gtk_text_view_set_cursor_visible(GTK_TEXT_VIEW(tv), editable ? TRUE : FALSE);
    gtk_text_view_set_wrap_mode(GTK_TEXT_VIEW(tv), wrap ? GTK_WRAP_WORD_CHAR : GTK_WRAP_NONE);
    gtk_text_view_set_left_margin(GTK_TEXT_VIEW(tv), 8);
    gtk_text_view_set_right_margin(GTK_TEXT_VIEW(tv), 8);
    gtk_text_view_set_top_margin(GTK_TEXT_VIEW(tv), 6);
    gtk_text_view_set_bottom_margin(GTK_TEXT_VIEW(tv), 6);
    if (on_changed) {
        dispatch_ctx_t *ctx = g_new0(dispatch_ctx_t, 1);
        ctx->cb = on_changed;
        ctx->data = user_data;
        g_object_set_data_full(G_OBJECT(tv), "tl-tv-ctx", ctx, g_free);
        GtkTextBuffer *buf = gtk_text_view_get_buffer(GTK_TEXT_VIEW(tv));
        g_signal_connect(buf, "changed", G_CALLBACK(on_tv_buf_changed), ctx);
    }
    return tv;
}

void tl_gtk_textview_set_text(void *textview, const char *text) {
    if (!textview) return;
    GtkTextBuffer *buf = gtk_text_view_get_buffer(GTK_TEXT_VIEW(textview));
    gtk_text_buffer_set_text(buf, text ? text : "", -1);
}

char *tl_gtk_textview_get_text_alloc(void *textview) {
    if (!textview) return g_strdup("");
    GtkTextBuffer *buf = gtk_text_view_get_buffer(GTK_TEXT_VIEW(textview));
    GtkTextIter start, end;
    gtk_text_buffer_get_bounds(buf, &start, &end);
    return gtk_text_buffer_get_text(buf, &start, &end, TRUE);
}

void tl_gtk_free(void *ptr) {
    g_free(ptr);
}

void tl_gtk_textview_insert_at_cursor(void *textview, const char *text) {
    if (!textview || !text) return;
    GtkTextBuffer *buf = gtk_text_view_get_buffer(GTK_TEXT_VIEW(textview));
    gtk_text_buffer_insert_at_cursor(buf, text, -1);
}

int tl_gtk_textview_get_cursor_offset(void *textview) {
    if (!textview) return 0;
    GtkTextBuffer *buf = gtk_text_view_get_buffer(GTK_TEXT_VIEW(textview));
    GtkTextIter iter;
    gtk_text_buffer_get_iter_at_mark(buf, &iter, gtk_text_buffer_get_insert(buf));
    return gtk_text_iter_get_offset(&iter);
}

void tl_gtk_textview_set_cursor_offset(void *textview, int char_offset) {
    if (!textview) return;
    GtkTextBuffer *buf = gtk_text_view_get_buffer(GTK_TEXT_VIEW(textview));
    int total = gtk_text_buffer_get_char_count(buf);
    if (char_offset < 0) char_offset = 0;
    if (char_offset > total) char_offset = total;
    GtkTextIter iter;
    gtk_text_buffer_get_iter_at_offset(buf, &iter, char_offset);
    gtk_text_buffer_place_cursor(buf, &iter);
}

static GdkRGBA rgba_from_rgb(uint32_t rgb, double alpha) {
    GdkRGBA c;
    c.red = ((rgb >> 16) & 0xFF) / 255.0f;
    c.green = ((rgb >> 8) & 0xFF) / 255.0f;
    c.blue = (rgb & 0xFF) / 255.0f;
    c.alpha = (float)alpha;
    return c;
}

/* style_flags: 1=has_fg, 2=has_bg, 4=bold, 8=italic, 16=strikethrough, 32=underline */
void tl_gtk_textview_apply_spans(void *textview, const int *start_chars, const int *end_chars,
                                 const uint32_t *fg_rgbs, const uint32_t *bg_rgbs,
                                 const uint32_t *style_flags, int count) {
    if (!textview) return;
    GtkTextBuffer *buf = gtk_text_view_get_buffer(GTK_TEXT_VIEW(textview));
    GtkTextTagTable *table = gtk_text_buffer_get_tag_table(buf);
    GtkTextIter full_start, full_end;
    gtk_text_buffer_get_bounds(buf, &full_start, &full_end);
    gtk_text_buffer_remove_all_tags(buf, &full_start, &full_end);
    if (count <= 0) return;

    char tag_name[64];
    for (int i = 0; i < count; i++) {
        uint32_t fl = style_flags[i];
        uint32_t fg = (fl & 1) ? fg_rgbs[i] : 0;
        uint32_t bg = (fl & 2) ? bg_rgbs[i] : 0;
        snprintf(tag_name, sizeof(tag_name), "s_%x_%06x_%06x", fl, fg, bg);
        GtkTextTag *tag = gtk_text_tag_table_lookup(table, tag_name);
        if (!tag) {
            tag = gtk_text_tag_new(tag_name);
            if (fl & 1) {
                GdkRGBA c = rgba_from_rgb(fg, 1.0);
                g_object_set(tag, "foreground-rgba", &c, NULL);
            }
            if (fl & 2) {
                GdkRGBA c = rgba_from_rgb(bg, 1.0);
                g_object_set(tag, "background-rgba", &c, NULL);
            }
            if (fl & 4) g_object_set(tag, "weight", PANGO_WEIGHT_BOLD, NULL);
            if (fl & 8) g_object_set(tag, "style", PANGO_STYLE_ITALIC, NULL);
            if (fl & 16) g_object_set(tag, "strikethrough", TRUE, NULL);
            if (fl & 32) g_object_set(tag, "underline", PANGO_UNDERLINE_SINGLE, NULL);
            gtk_text_tag_table_add(table, tag);
            g_object_unref(tag);
            tag = gtk_text_tag_table_lookup(table, tag_name);
        }
        GtkTextIter s, e;
        gtk_text_buffer_get_iter_at_offset(buf, &s, start_chars[i]);
        gtk_text_buffer_get_iter_at_offset(buf, &e, end_chars[i]);
        gtk_text_buffer_apply_tag(buf, tag, &s, &e);
    }
}

void *tl_gtk_picture_new_from_bytes(const uint8_t *bytes, int len, int width, int height) {
    if (!bytes || len <= 0) return gtk_picture_new();
    GBytes *gb = g_bytes_new(bytes, (gsize)len);
    GdkTexture *tex = gdk_texture_new_from_bytes(gb, NULL);
    g_bytes_unref(gb);
    if (width > 0 && height > 0 && width <= 128 && height <= 128) {
        GtkWidget *img = tex ? gtk_image_new_from_paintable(GDK_PAINTABLE(tex)) : gtk_image_new();
        if (tex) g_object_unref(tex);
        gtk_image_set_pixel_size(GTK_IMAGE(img), width > height ? width : height);
        gtk_widget_set_size_request(img, width, height);
        return img;
    }
    GtkWidget *pic = tex ? gtk_picture_new_for_paintable(GDK_PAINTABLE(tex)) : gtk_picture_new();
    if (tex) g_object_unref(tex);
    gtk_picture_set_can_shrink(GTK_PICTURE(pic), TRUE);
    if (width > 0 || height > 0)
        gtk_widget_set_size_request(pic, width, height);
    return pic;
}

typedef struct {
    GtkWidget *popover;
    tl_int_cb on_pick;
    void *data;
    int index;
} menu_item_ctx_t;

static void on_popover_item_clicked(GtkButton *btn, gpointer raw) {
    (void)btn;
    menu_item_ctx_t *ctx = (menu_item_ctx_t *)raw;
    GtkWidget *pop = ctx->popover;
    tl_int_cb cb = ctx->on_pick;
    void *data = ctx->data;
    int idx = ctx->index;
    gtk_popover_popdown(GTK_POPOVER(pop));
    if (cb) cb(data, idx);
}

static void on_popover_closed(GtkPopover *pop, gpointer raw) {
    (void)raw;
    g_idle_add_once((GSourceOnceFunc)gtk_widget_unparent, pop);
}

void tl_gtk_popover_menu_show(void *anchor_widget, double x, double y,
                              const char *const *labels, const int *enabled, int count,
                              tl_int_cb on_pick, void *user_data) {
    if (!anchor_widget || count <= 0) return;
    GtkWidget *pop = gtk_popover_new();
    gtk_widget_set_parent(pop, GTK_WIDGET(anchor_widget));
    gtk_popover_set_has_arrow(GTK_POPOVER(pop), FALSE);
    if (x >= 0 && y >= 0) {
        GdkRectangle rect = {(int)x, (int)y, 1, 1};
        gtk_popover_set_pointing_to(GTK_POPOVER(pop), &rect);
    }

    GtkWidget *box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 2);
    gtk_widget_add_css_class(box, "tl-menu-box");
    for (int i = 0; i < count; i++) {
        if (!labels[i] || strcmp(labels[i], "---") == 0) {
            gtk_box_append(GTK_BOX(box), gtk_separator_new(GTK_ORIENTATION_HORIZONTAL));
            continue;
        }
        GtkWidget *btn = gtk_button_new_with_label(labels[i]);
        gtk_widget_add_css_class(btn, "tl-menu-item");
        GtkWidget *child_lbl = gtk_button_get_child(GTK_BUTTON(btn));
        if (child_lbl && GTK_IS_LABEL(child_lbl))
            gtk_label_set_xalign(GTK_LABEL(child_lbl), 0.0f);
        if (enabled && !enabled[i])
            gtk_widget_set_sensitive(btn, FALSE);
        menu_item_ctx_t *ictx = g_new0(menu_item_ctx_t, 1);
        ictx->popover = pop;
        ictx->on_pick = on_pick;
        ictx->data = user_data;
        ictx->index = i;
        g_object_set_data_full(G_OBJECT(btn), "tl-mitem", ictx, g_free);
        g_signal_connect(btn, "clicked", G_CALLBACK(on_popover_item_clicked), ictx);
        gtk_box_append(GTK_BOX(box), btn);
    }
    gtk_popover_set_child(GTK_POPOVER(pop), box);
    g_signal_connect(pop, "closed", G_CALLBACK(on_popover_closed), NULL);
    gtk_popover_popup(GTK_POPOVER(pop));
}

void tl_gtk_widget_add_css_class(void *widget, const char *cls) {
    if (widget && cls) gtk_widget_add_css_class(GTK_WIDGET(widget), cls);
}

void tl_gtk_widget_remove_css_class(void *widget, const char *cls) {
    if (widget && cls) gtk_widget_remove_css_class(GTK_WIDGET(widget), cls);
}

void tl_gtk_widget_set_tooltip(void *widget, const char *text) {
    if (widget) gtk_widget_set_tooltip_text(GTK_WIDGET(widget), (text && text[0]) ? text : NULL);
}

void tl_gtk_widget_set_visible(void *widget, int visible) {
    if (widget) gtk_widget_set_visible(GTK_WIDGET(widget), visible ? TRUE : FALSE);
}

void tl_gtk_widget_set_passive(void *widget, int passive) {
    if (!widget) return;
    GtkWidget *w = GTK_WIDGET(widget);
    gtk_widget_set_opacity(w, passive ? 0.0 : 1.0);
    gtk_widget_set_can_target(w, passive ? FALSE : TRUE);
    gtk_widget_set_can_focus(w, passive ? FALSE : TRUE);
}

void tl_gtk_widget_set_sensitive(void *widget, int sensitive) {
    if (widget) gtk_widget_set_sensitive(GTK_WIDGET(widget), sensitive ? TRUE : FALSE);
}

void tl_gtk_widget_set_size_request(void *widget, int width, int height) {
    if (widget) gtk_widget_set_size_request(GTK_WIDGET(widget), width, height);
}

void tl_gtk_widget_set_expand(void *widget, int hexpand, int vexpand) {
    if (!widget) return;
    gtk_widget_set_hexpand(GTK_WIDGET(widget), hexpand ? TRUE : FALSE);
    gtk_widget_set_vexpand(GTK_WIDGET(widget), vexpand ? TRUE : FALSE);
}

void tl_gtk_widget_set_margins(void *widget, int top, int bottom, int start, int end) {
    if (!widget) return;
    gtk_widget_set_margin_top(GTK_WIDGET(widget), top);
    gtk_widget_set_margin_bottom(GTK_WIDGET(widget), bottom);
    gtk_widget_set_margin_start(GTK_WIDGET(widget), start);
    gtk_widget_set_margin_end(GTK_WIDGET(widget), end);
}

/* align: 0=FILL, 1=START, 2=END, 3=CENTER */
static GtkAlign to_align(int a) {
    return a == 1 ? GTK_ALIGN_START : a == 2 ? GTK_ALIGN_END : a == 3 ? GTK_ALIGN_CENTER : GTK_ALIGN_FILL;
}

void tl_gtk_widget_set_align(void *widget, int halign, int valign) {
    if (!widget) return;
    gtk_widget_set_halign(GTK_WIDGET(widget), to_align(halign));
    gtk_widget_set_valign(GTK_WIDGET(widget), to_align(valign));
}

void tl_gtk_widget_grab_focus(void *widget) {
    if (widget) gtk_widget_grab_focus(GTK_WIDGET(widget));
}

void tl_gtk_widget_queue_draw(void *widget) {
    if (widget) gtk_widget_queue_draw(GTK_WIDGET(widget));
}

int tl_gtk_widget_get_width(void *widget) {
    return widget ? gtk_widget_get_width(GTK_WIDGET(widget)) : 0;
}

int tl_gtk_widget_get_height(void *widget) {
    return widget ? gtk_widget_get_height(GTK_WIDGET(widget)) : 0;
}

int tl_gtk_widget_snapshot_png(void *widget, uint8_t **out_bytes, int *out_len) {
    if (!widget || !out_bytes || !out_len) return 0;
    GtkWidget *w = GTK_WIDGET(widget);
    int width = gtk_widget_get_width(w);
    int height = gtk_widget_get_height(w);
    if (width <= 0 || height <= 0) return 0;

    GdkPaintable *paintable = gtk_widget_paintable_new(w);
    GtkSnapshot *snap = gtk_snapshot_new();
    gdk_paintable_snapshot(paintable, GDK_SNAPSHOT(snap), (double)width, (double)height);
    GskRenderNode *node = gtk_snapshot_free_to_node(snap);
    g_object_unref(paintable);
    if (!node) return 0;

    GtkNative *native = gtk_widget_get_native(w);
    GskRenderer *renderer = native ? gtk_native_get_renderer(native) : NULL;
    int owns_renderer = 0;
    if (!renderer || !gsk_renderer_is_realized(renderer)) {
        renderer = gsk_cairo_renderer_new();
        if (!gsk_renderer_realize_for_display(renderer, gdk_display_get_default(), NULL)) {
            g_object_unref(renderer);
            gsk_render_node_unref(node);
            return 0;
        }
        owns_renderer = 1;
    }

    graphene_rect_t viewport = GRAPHENE_RECT_INIT(0, 0, (float)width, (float)height);
    GdkTexture *tex = gsk_renderer_render_texture(renderer, node, &viewport);
    if (!tex && !owns_renderer) {
        GskRenderer *cairo_fb = gsk_cairo_renderer_new();
        if (gsk_renderer_realize_for_display(cairo_fb, gdk_display_get_default(), NULL)) {
            tex = gsk_renderer_render_texture(cairo_fb, node, &viewport);
            gsk_renderer_unrealize(cairo_fb);
        }
        g_object_unref(cairo_fb);
    }
    if (owns_renderer) {
        gsk_renderer_unrealize(renderer);
        g_object_unref(renderer);
    }
    gsk_render_node_unref(node);
    if (!tex) return 0;

    GBytes *png = gdk_texture_save_to_png_bytes(tex);
    g_object_unref(tex);
    if (!png) return 0;

    gsize size = 0;
    const void *raw = g_bytes_get_data(png, &size);
    uint8_t *copy = g_malloc(size);
    memcpy(copy, raw, size);
    g_bytes_unref(png);
    *out_bytes = copy;
    *out_len = (int)size;
    return 1;
}

/* ============================================================================
 * 4. CUSTOM DRAWING AREA, CAIRO & PANGO
 * ============================================================================ */

typedef struct {
    tl_draw_cb on_draw;
    tl_resize_cb on_resize;
    void *data;
} canvas_ctx_t;

static void on_canvas_draw(GtkDrawingArea *area, cairo_t *cr, int width, int height, gpointer raw) {
    (void)area;
    canvas_ctx_t *ctx = (canvas_ctx_t *)raw;
    if (ctx && ctx->on_draw)
        ctx->on_draw(ctx->data, cr, width, height);
}

static void on_canvas_resize(GtkDrawingArea *area, int width, int height, gpointer raw) {
    (void)area;
    canvas_ctx_t *ctx = (canvas_ctx_t *)raw;
    if (ctx && ctx->on_resize)
        ctx->on_resize(ctx->data, width, height);
}

void *tl_gtk_canvas_new(tl_draw_cb on_draw, tl_resize_cb on_resize, void *user_data) {
    GtkWidget *area = gtk_drawing_area_new();
    gtk_widget_set_focusable(area, TRUE);
    canvas_ctx_t *ctx = g_new0(canvas_ctx_t, 1);
    ctx->on_draw = on_draw;
    ctx->on_resize = on_resize;
    ctx->data = user_data;
    gtk_drawing_area_set_draw_func(GTK_DRAWING_AREA(area), on_canvas_draw, ctx, g_free);
    if (on_resize)
        g_signal_connect(area, "resize", G_CALLBACK(on_canvas_resize), ctx);
    return area;
}

static void set_cairo_rgb(cairo_t *cr, uint32_t rgb, double alpha) {
    cairo_set_source_rgba(cr,
                          ((rgb >> 16) & 0xFF) / 255.0,
                          ((rgb >> 8) & 0xFF) / 255.0,
                          (rgb & 0xFF) / 255.0,
                          alpha);
}

void tl_cairo_fill_rect(void *cr_raw, double x, double y, double w, double h, uint32_t rgb, double alpha) {
    cairo_t *cr = (cairo_t *)cr_raw;
    set_cairo_rgb(cr, rgb, alpha);
    cairo_rectangle(cr, x, y, w, h);
    cairo_fill(cr);
}

void tl_cairo_rounded_rect(void *cr_raw, double x, double y, double w, double h, double r,
                           uint32_t fill_rgb, double fill_alpha, uint32_t stroke_rgb, double stroke_alpha, double line_w) {
    cairo_t *cr = (cairo_t *)cr_raw;
    if (r > w * 0.5) r = w * 0.5;
    if (r > h * 0.5) r = h * 0.5;
    cairo_new_sub_path(cr);
    cairo_arc(cr, x + w - r, y + r, r, -G_PI_2, 0);
    cairo_arc(cr, x + w - r, y + h - r, r, 0, G_PI_2);
    cairo_arc(cr, x + r, y + h - r, r, G_PI_2, G_PI);
    cairo_arc(cr, x + r, y + r, r, G_PI, 3 * G_PI_2);
    cairo_close_path(cr);
    if (fill_alpha > 0.0) {
        set_cairo_rgb(cr, fill_rgb, fill_alpha);
        if (stroke_alpha > 0.0 && line_w > 0.0) cairo_fill_preserve(cr);
        else cairo_fill(cr);
    }
    if (stroke_alpha > 0.0 && line_w > 0.0) {
        set_cairo_rgb(cr, stroke_rgb, stroke_alpha);
        cairo_set_line_width(cr, line_w);
        cairo_stroke(cr);
    }
}

void tl_cairo_line(void *cr_raw, double x1, double y1, double x2, double y2, uint32_t rgb, double alpha, double width) {
    cairo_t *cr = (cairo_t *)cr_raw;
    set_cairo_rgb(cr, rgb, alpha);
    cairo_set_line_width(cr, width);
    cairo_move_to(cr, x1, y1);
    cairo_line_to(cr, x2, y2);
    cairo_stroke(cr);
}

void tl_cairo_arc_ring(void *cr_raw, double cx, double cy, double radius, double thickness,
                       double start_angle, double end_angle, uint32_t rgb, double alpha) {
    cairo_t *cr = (cairo_t *)cr_raw;
    set_cairo_rgb(cr, rgb, alpha);
    cairo_set_line_width(cr, thickness);
    cairo_set_line_cap(cr, CAIRO_LINE_CAP_ROUND);
    cairo_arc(cr, cx, cy, radius, start_angle, end_angle);
    cairo_stroke(cr);
}

void tl_cairo_wavy_underline(void *cr_raw, double x, double y, double w, uint32_t rgb, double alpha) {
    cairo_t *cr = (cairo_t *)cr_raw;
    set_cairo_rgb(cr, rgb, alpha);
    cairo_set_line_width(cr, 1.0);
    cairo_move_to(cr, x, y);
    double step = 2.5;
    int dir = 1;
    for (double px = x; px < x + w; px += step) {
        double nx = px + step;
        if (nx > x + w) nx = x + w;
        cairo_line_to(cr, nx, y + (dir > 0 ? 1.4 : -1.0));
        dir = -dir;
    }
    cairo_stroke(cr);
}

static PangoFontDescription *make_font_desc(const char *family, double size_pt, int bold, int italic) {
    PangoFontDescription *desc = pango_font_description_new();
    pango_font_description_set_family(desc, (family && family[0]) ? family : "Monospace");
    pango_font_description_set_size(desc, (int)(size_pt * PANGO_SCALE));
    if (bold) pango_font_description_set_weight(desc, PANGO_WEIGHT_BOLD);
    if (italic) pango_font_description_set_style(desc, PANGO_STYLE_ITALIC);
    return desc;
}

void tl_pango_measure_cell(const char *font_family, double font_size_pt, double *out_w, double *out_h) {
    cairo_surface_t *surf = cairo_image_surface_create(CAIRO_FORMAT_ARGB32, 8, 8);
    cairo_t *cr = cairo_create(surf);
    PangoLayout *layout = pango_cairo_create_layout(cr);
    PangoFontDescription *desc = make_font_desc(font_family, font_size_pt, 0, 0);
    pango_layout_set_font_description(layout, desc);
    pango_layout_set_text(layout, "M", 1);
    int pw = 8, ph = 18;
    pango_layout_get_pixel_size(layout, &pw, &ph);
    pango_font_description_free(desc);
    g_object_unref(layout);
    cairo_destroy(cr);
    cairo_surface_destroy(surf);
    if (out_w) *out_w = pw > 2 ? (double)pw : 8.0;
    if (out_h) *out_h = ph > 4 ? (double)(ph + 2) : 18.0;
}

void tl_pango_draw_text(void *cr_raw, const char *font_family, double font_size_pt,
                        double x, double y, const char *utf8, uint32_t rgb, double alpha, int bold, int italic) {
    if (!cr_raw || !utf8 || !utf8[0]) return;
    cairo_t *cr = (cairo_t *)cr_raw;
    PangoLayout *layout = pango_cairo_create_layout(cr);
    PangoFontDescription *desc = make_font_desc(font_family, font_size_pt, bold, italic);
    pango_layout_set_font_description(layout, desc);
    pango_layout_set_text(layout, utf8, -1);
    set_cairo_rgb(cr, rgb, alpha);
    cairo_move_to(cr, x, y);
    pango_cairo_show_layout(cr, layout);
    pango_font_description_free(desc);
    g_object_unref(layout);
}

/* ============================================================================
 * 5. INPUT CONTROLLERS, IME & CLIPBOARD
 * ============================================================================ */

typedef struct {
    GtkWidget *widget;
    GtkIMContext *im;
    tl_key_cb on_key;
    tl_text_cb on_im_commit;
    tl_mouse_btn_cb on_btn;
    tl_mouse_move_cb on_move;
    tl_scroll_cb on_scroll;
    tl_int_cb on_focus;
    tl_int_cb on_hover;
    void *data;
} input_ctx_t;

static void free_input_ctx(gpointer raw) {
    input_ctx_t *ctx = (input_ctx_t *)raw;
    if (ctx->im) g_object_unref(ctx->im);
    g_free(ctx);
}

static void on_im_commit_cb(GtkIMContext *im, const gchar *str, gpointer raw) {
    (void)im;
    input_ctx_t *ctx = (input_ctx_t *)raw;
    if (ctx && ctx->on_im_commit && str && str[0])
        ctx->on_im_commit(ctx->data, str);
}

static gboolean on_term_key_pressed(GtkEventControllerKey *ctrl, guint keyval, guint keycode,
                                    GdkModifierType state, gpointer raw) {
    input_ctx_t *ctx = (input_ctx_t *)raw;
    /* Let IM handle dead keys / compose when Ctrl/Alt/Super are NOT held. */
    GdkModifierType chord_mods = state & (GDK_CONTROL_MASK | GDK_ALT_MASK | GDK_SUPER_MASK);
    if (ctx->im && chord_mods == 0) {
        GdkEvent *ev = gtk_event_controller_get_current_event(GTK_EVENT_CONTROLLER(ctrl));
        if (ev && gtk_im_context_filter_keypress(ctx->im, ev))
            return TRUE;
    }

    char utf8[16] = {0};
    guint32 uc = gdk_keyval_to_unicode(keyval);
    if (uc >= 0x20 && uc != 0x7F)
        g_unichar_to_utf8(uc, utf8);

    if (ctx->on_key && ctx->on_key(ctx->data, keyval, keycode, (uint32_t)state, 0, utf8))
        return TRUE;
    return FALSE;
}

static void on_term_key_released(GtkEventControllerKey *ctrl, guint keyval, guint keycode,
                                 GdkModifierType state, gpointer raw) {
    input_ctx_t *ctx = (input_ctx_t *)raw;
    if (ctx->im) {
        GdkEvent *ev = gtk_event_controller_get_current_event(GTK_EVENT_CONTROLLER(ctrl));
        if (ev && gtk_im_context_filter_keypress(ctx->im, ev))
            return;
    }
    if (ctx->on_key)
        (void)ctx->on_key(ctx->data, keyval, keycode, (uint32_t)state, 1, "");
}

static void on_click_pressed(GtkGestureClick *gesture, gint n_press, gdouble x, gdouble y, gpointer raw) {
    input_ctx_t *ctx = (input_ctx_t *)raw;
    if (ctx->widget && gtk_widget_get_focusable(ctx->widget))
        gtk_widget_grab_focus(ctx->widget);
    if (!ctx->on_btn) return;
    int btn = (int)gtk_gesture_single_get_current_button(GTK_GESTURE_SINGLE(gesture));
    GdkModifierType state = gtk_event_controller_get_current_event_state(GTK_EVENT_CONTROLLER(gesture));
    ctx->on_btn(ctx->data, btn, n_press, x, y, (uint32_t)state, 0);
}

static void on_click_released(GtkGestureClick *gesture, gint n_press, gdouble x, gdouble y, gpointer raw) {
    input_ctx_t *ctx = (input_ctx_t *)raw;
    if (!ctx->on_btn) return;
    int btn = (int)gtk_gesture_single_get_current_button(GTK_GESTURE_SINGLE(gesture));
    GdkModifierType state = gtk_event_controller_get_current_event_state(GTK_EVENT_CONTROLLER(gesture));
    ctx->on_btn(ctx->data, btn, n_press, x, y, (uint32_t)state, 1);
}

static void on_motion_move(GtkEventControllerMotion *ctrl, gdouble x, gdouble y, gpointer raw) {
    input_ctx_t *ctx = (input_ctx_t *)raw;
    if (!ctx->on_move) return;
    GdkModifierType state = gtk_event_controller_get_current_event_state(GTK_EVENT_CONTROLLER(ctrl));
    ctx->on_move(ctx->data, x, y, (uint32_t)state);
}

static void on_motion_enter(GtkEventControllerMotion *ctrl, gdouble x, gdouble y, gpointer raw) {
    (void)ctrl; (void)x; (void)y;
    input_ctx_t *ctx = (input_ctx_t *)raw;
    if (ctx->on_hover) ctx->on_hover(ctx->data, 1);
}

static void on_motion_leave(GtkEventControllerMotion *ctrl, gpointer raw) {
    (void)ctrl;
    input_ctx_t *ctx = (input_ctx_t *)raw;
    if (ctx->on_hover) ctx->on_hover(ctx->data, 0);
}

static gboolean on_scroll_ev(GtkEventControllerScroll *ctrl, gdouble dx, gdouble dy, gpointer raw) {
    input_ctx_t *ctx = (input_ctx_t *)raw;
    if (!ctx->on_scroll) return FALSE;
    GdkModifierType state = gtk_event_controller_get_current_event_state(GTK_EVENT_CONTROLLER(ctrl));
    return ctx->on_scroll(ctx->data, dx, dy, (uint32_t)state) ? TRUE : FALSE;
}

static void on_focus_enter(GtkEventControllerFocus *ctrl, gpointer raw) {
    (void)ctrl;
    input_ctx_t *ctx = (input_ctx_t *)raw;
    if (ctx->im) gtk_im_context_focus_in(ctx->im);
    if (ctx->on_focus) ctx->on_focus(ctx->data, 1);
}

static void on_focus_leave(GtkEventControllerFocus *ctrl, gpointer raw) {
    (void)ctrl;
    input_ctx_t *ctx = (input_ctx_t *)raw;
    if (ctx->im) gtk_im_context_focus_out(ctx->im);
    if (ctx->on_focus) ctx->on_focus(ctx->data, 0);
}

void tl_gtk_attach_terminal_input(void *widget, tl_key_cb on_key, tl_text_cb on_im_commit,
                                  tl_mouse_btn_cb on_mouse_btn, tl_mouse_move_cb on_mouse_move,
                                  tl_scroll_cb on_scroll, tl_int_cb on_focus, void *user_data) {
    if (!widget) return;
    GtkWidget *w = GTK_WIDGET(widget);
    input_ctx_t *ctx = g_new0(input_ctx_t, 1);
    ctx->widget = w;
    ctx->on_key = on_key;
    ctx->on_im_commit = on_im_commit;
    ctx->on_btn = on_mouse_btn;
    ctx->on_move = on_mouse_move;
    ctx->on_scroll = on_scroll;
    ctx->on_focus = on_focus;
    ctx->data = user_data;
    ctx->im = gtk_im_multicontext_new();
    gtk_im_context_set_client_widget(ctx->im, w);
    g_signal_connect(ctx->im, "commit", G_CALLBACK(on_im_commit_cb), ctx);
    g_object_set_data_full(G_OBJECT(w), "tl-term-input", ctx, free_input_ctx);

    GtkEventController *key_ctrl = gtk_event_controller_key_new();
    gtk_event_controller_set_propagation_phase(key_ctrl, GTK_PHASE_CAPTURE);
    g_signal_connect(key_ctrl, "key-pressed", G_CALLBACK(on_term_key_pressed), ctx);
    g_signal_connect(key_ctrl, "key-released", G_CALLBACK(on_term_key_released), ctx);
    gtk_widget_add_controller(w, key_ctrl);

    GtkGesture *click = gtk_gesture_click_new();
    gtk_gesture_single_set_button(GTK_GESTURE_SINGLE(click), 0);
    g_signal_connect(click, "pressed", G_CALLBACK(on_click_pressed), ctx);
    g_signal_connect(click, "released", G_CALLBACK(on_click_released), ctx);
    gtk_widget_add_controller(w, GTK_EVENT_CONTROLLER(click));

    GtkEventController *motion = gtk_event_controller_motion_new();
    g_signal_connect(motion, "motion", G_CALLBACK(on_motion_move), ctx);
    gtk_widget_add_controller(w, motion);

    GtkEventController *scroll = gtk_event_controller_scroll_new(GTK_EVENT_CONTROLLER_SCROLL_BOTH_AXES);
    g_signal_connect(scroll, "scroll", G_CALLBACK(on_scroll_ev), ctx);
    gtk_widget_add_controller(w, scroll);

    GtkEventController *focus = gtk_event_controller_focus_new();
    g_signal_connect(focus, "enter", G_CALLBACK(on_focus_enter), ctx);
    g_signal_connect(focus, "leave", G_CALLBACK(on_focus_leave), ctx);
    gtk_widget_add_controller(w, focus);
}

void tl_gtk_attach_window_keys(void *window, tl_key_cb on_key, void *user_data) {
    if (!window || !on_key) return;
    GtkWidget *w = GTK_WIDGET(window);
    input_ctx_t *ctx = g_new0(input_ctx_t, 1);
    ctx->widget = w;
    ctx->on_key = on_key;
    ctx->data = user_data;
    g_object_set_data_full(G_OBJECT(w), "tl-win-keys", ctx, free_input_ctx);

    GtkEventController *key_ctrl = gtk_event_controller_key_new();
    gtk_event_controller_set_propagation_phase(key_ctrl, GTK_PHASE_CAPTURE);
    g_signal_connect(key_ctrl, "key-pressed", G_CALLBACK(on_term_key_pressed), ctx);
    gtk_widget_add_controller(w, key_ctrl);
}

void tl_gtk_attach_mouse(void *widget, tl_mouse_btn_cb on_btn, tl_mouse_move_cb on_move,
                         tl_int_cb on_hover, void *user_data) {
    if (!widget) return;
    GtkWidget *w = GTK_WIDGET(widget);
    input_ctx_t *ctx = g_new0(input_ctx_t, 1);
    ctx->widget = w;
    ctx->on_btn = on_btn;
    ctx->on_move = on_move;
    ctx->on_hover = on_hover;
    ctx->data = user_data;
    g_object_set_data_full(G_OBJECT(w), "tl-mouse-ctx", ctx, free_input_ctx);

    if (on_btn) {
        GtkGesture *click = gtk_gesture_click_new();
        gtk_gesture_single_set_button(GTK_GESTURE_SINGLE(click), 0);
        g_signal_connect(click, "pressed", G_CALLBACK(on_click_pressed), ctx);
        g_signal_connect(click, "released", G_CALLBACK(on_click_released), ctx);
        gtk_widget_add_controller(w, GTK_EVENT_CONTROLLER(click));
    }
    if (on_move || on_hover) {
        GtkEventController *motion = gtk_event_controller_motion_new();
        if (on_move) g_signal_connect(motion, "motion", G_CALLBACK(on_motion_move), ctx);
        if (on_hover) {
            g_signal_connect(motion, "enter", G_CALLBACK(on_motion_enter), ctx);
            g_signal_connect(motion, "leave", G_CALLBACK(on_motion_leave), ctx);
        }
        gtk_widget_add_controller(w, motion);
    }
}

void tl_gtk_clipboard_set_text(const char *text) {
    GdkDisplay *display = gdk_display_get_default();
    if (!display) return;
    GdkClipboard *clip = gdk_display_get_clipboard(display);
    gdk_clipboard_set_text(clip, text ? text : "");
}

typedef struct { tl_text_cb cb; void *data; } clip_text_ctx_t;

static void on_clip_text_ready(GObject *src, GAsyncResult *res, gpointer raw) {
    clip_text_ctx_t *ctx = (clip_text_ctx_t *)raw;
    char *txt = gdk_clipboard_read_text_finish(GDK_CLIPBOARD(src), res, NULL);
    if (ctx->cb) ctx->cb(ctx->data, txt ? txt : "");
    g_free(txt);
    g_free(ctx);
}

void tl_gtk_clipboard_read_text(tl_text_cb cb, void *user_data) {
    GdkDisplay *display = gdk_display_get_default();
    if (!display) { if (cb) cb(user_data, ""); return; }
    clip_text_ctx_t *ctx = g_new0(clip_text_ctx_t, 1);
    ctx->cb = cb;
    ctx->data = user_data;
    gdk_clipboard_read_text_async(gdk_display_get_clipboard(display), NULL, on_clip_text_ready, ctx);
}

typedef struct { tl_bytes_cb cb; void *data; } async_bytes_ctx_t;

static void on_clip_tex_ready(GObject *src, GAsyncResult *res, gpointer raw) {
    async_bytes_ctx_t *ctx = (async_bytes_ctx_t *)raw;
    GError *err = NULL;
    GdkTexture *tex = gdk_clipboard_read_texture_finish(GDK_CLIPBOARD(src), res, &err);
    if (!tex) {
        if (ctx->cb) ctx->cb(ctx->data, NULL, 0, err ? err->message : "No image on clipboard");
        if (err) g_error_free(err);
        g_free(ctx);
        return;
    }
    GBytes *png = gdk_texture_save_to_png_bytes(tex);
    g_object_unref(tex);
    if (!png) {
        if (ctx->cb) ctx->cb(ctx->data, NULL, 0, "Failed to encode clipboard image");
        g_free(ctx);
        return;
    }
    gsize len = 0;
    const uint8_t *data = g_bytes_get_data(png, &len);
    if (ctx->cb) ctx->cb(ctx->data, data, (int)len, NULL);
    g_bytes_unref(png);
    g_free(ctx);
}

void tl_gtk_clipboard_read_image_png(tl_bytes_cb cb, void *user_data) {
    GdkDisplay *display = gdk_display_get_default();
    if (!display) { if (cb) cb(user_data, NULL, 0, "No display"); return; }
    async_bytes_ctx_t *ctx = g_new0(async_bytes_ctx_t, 1);
    ctx->cb = cb;
    ctx->data = user_data;
    gdk_clipboard_read_texture_async(gdk_display_get_clipboard(display), NULL, on_clip_tex_ready, ctx);
}

/* ============================================================================
 * 6. WEBKITGTK 6.0 EMBEDDED BROWSER
 * ============================================================================ */

typedef struct {
    char *downloads_dir;
} web_session_meta_t;

static gboolean on_download_decide_dest(WebKitDownload *dl, const gchar *suggested, gpointer raw) {
    web_session_meta_t *meta = (web_session_meta_t *)raw;
    const char *dir = (meta && meta->downloads_dir && meta->downloads_dir[0]) ? meta->downloads_dir : g_get_home_dir();
    g_mkdir_with_parents(dir, 0755);
    char *safe_name = g_path_get_basename((suggested && suggested[0]) ? suggested : "download");
    char *dest = g_build_filename(dir, safe_name, NULL);
    int counter = 1;
    while (g_file_test(dest, G_FILE_TEST_EXISTS)) {
        g_free(dest);
        char *numbered = g_strdup_printf("%d-%s", counter++, safe_name);
        dest = g_build_filename(dir, numbered, NULL);
        g_free(numbered);
    }
    webkit_download_set_destination(dl, dest);
    g_free(dest);
    g_free(safe_name);
    return TRUE;
}

static void on_download_started(WebKitNetworkSession *sess, WebKitDownload *dl, gpointer raw) {
    (void)sess;
    g_signal_connect(dl, "decide-destination", G_CALLBACK(on_download_decide_dest), raw);
}

static void free_session_meta(gpointer raw) {
    web_session_meta_t *m = (web_session_meta_t *)raw;
    g_free(m->downloads_dir);
    g_free(m);
}

void *tl_web_session_create(const char *data_dir, const char *cache_dir, const char *cookie_db_path, const char *downloads_dir) {
    if (data_dir) g_mkdir_with_parents(data_dir, 0700);
    if (cache_dir) g_mkdir_with_parents(cache_dir, 0700);
    WebKitNetworkSession *session = webkit_network_session_new(data_dir, cache_dir);
    if (cookie_db_path && cookie_db_path[0]) {
        WebKitCookieManager *cm = webkit_network_session_get_cookie_manager(session);
        webkit_cookie_manager_set_persistent_storage(cm, cookie_db_path, WEBKIT_COOKIE_PERSISTENT_STORAGE_SQLITE);
    }
    web_session_meta_t *meta = g_new0(web_session_meta_t, 1);
    meta->downloads_dir = g_strdup(downloads_dir ? downloads_dir : "");
    g_object_set_data_full(G_OBJECT(session), "tl-web-meta", meta, free_session_meta);
    g_signal_connect(session, "download-started", G_CALLBACK(on_download_started), meta);
    return session;
}

typedef struct {
    GtkWidget *webview;
    tl_web_state_cb on_state;
    tl_web_popup_cb on_popup;
    tl_void_cb on_close;
    tl_web_dialog_cb on_dialog;
    tl_web_nav_blocked_cb on_nav_blocked;
    char *locked_origin;
    void *data;
} web_view_ctx_t;

static void free_web_view_ctx(gpointer raw) {
    web_view_ctx_t *ctx = (web_view_ctx_t *)raw;
    g_free(ctx->locked_origin);
    g_free(ctx);
}

static void emit_web_state(web_view_ctx_t *ctx) {
    if (!ctx || !ctx->on_state || !ctx->webview) return;
    WebKitWebView *wv = WEBKIT_WEB_VIEW(ctx->webview);
    const char *uri = webkit_web_view_get_uri(wv);
    const char *title = webkit_web_view_get_title(wv);
    ctx->on_state(ctx->data,
                  uri ? uri : "about:blank",
                  title ? title : "",
                  webkit_web_view_can_go_back(wv) ? 1 : 0,
                  webkit_web_view_can_go_forward(wv) ? 1 : 0,
                  webkit_web_view_is_loading(wv) ? 1 : 0);
}

static void on_wv_prop_notify(GObject *obj, GParamSpec *pspec, gpointer raw) {
    (void)obj; (void)pspec;
    emit_web_state((web_view_ctx_t *)raw);
}

static void on_wv_load_changed(WebKitWebView *wv, WebKitLoadEvent ev, gpointer raw) {
    (void)wv; (void)ev;
    emit_web_state((web_view_ctx_t *)raw);
}

static GtkWidget *on_wv_create(WebKitWebView *wv, WebKitNavigationAction *action, gpointer raw) {
    (void)wv;
    web_view_ctx_t *ctx = (web_view_ctx_t *)raw;
    if (!ctx || !ctx->on_popup) return NULL;
    WebKitURIRequest *req = webkit_navigation_action_get_request(action);
    const char *uri = req ? webkit_uri_request_get_uri(req) : "about:blank";
    void *child = ctx->on_popup(ctx->data, uri ? uri : "about:blank");
    return child ? GTK_WIDGET(child) : NULL;
}

static void on_wv_close(WebKitWebView *wv, gpointer raw) {
    (void)wv;
    web_view_ctx_t *ctx = (web_view_ctx_t *)raw;
    if (ctx && ctx->on_close) ctx->on_close(ctx->data);
}

static char *extract_origin(const char *uri) {
    if (!uri) return NULL;
    GUri *g = g_uri_parse(uri, G_URI_FLAGS_NONE, NULL);
    if (!g) return NULL;
    const char *scheme = g_uri_get_scheme(g);
    const char *host = g_uri_get_host(g);
    int port = g_uri_get_port(g);
    char *origin = NULL;
    if (scheme && host && host[0]) {
        if (port > 0) origin = g_strdup_printf("%s://%s:%d", scheme, host, port);
        else origin = g_strdup_printf("%s://%s", scheme, host);
    }
    g_uri_unref(g);
    return origin;
}

static gboolean on_wv_decide_policy(WebKitWebView *wv, WebKitPolicyDecision *decision,
                                    WebKitPolicyDecisionType type, gpointer raw) {
    (void)wv;
    web_view_ctx_t *ctx = (web_view_ctx_t *)raw;
    if (type != WEBKIT_POLICY_DECISION_TYPE_NAVIGATION_ACTION &&
        type != WEBKIT_POLICY_DECISION_TYPE_NEW_WINDOW_ACTION)
        return FALSE;

    WebKitNavigationPolicyDecision *nav = WEBKIT_NAVIGATION_POLICY_DECISION(decision);
    WebKitNavigationAction *act = webkit_navigation_policy_decision_get_navigation_action(nav);
    WebKitURIRequest *req = webkit_navigation_action_get_request(act);
    const char *uri = req ? webkit_uri_request_get_uri(req) : NULL;
    if (!uri) return FALSE;

    if (strcmp(uri, "about:blank") != 0 &&
        !g_str_has_prefix(uri, "http://") &&
        !g_str_has_prefix(uri, "https://")) {
        webkit_policy_decision_ignore(decision);
        return TRUE;
    }

    if (ctx && ctx->locked_origin && ctx->locked_origin[0] &&
        type == WEBKIT_POLICY_DECISION_TYPE_NAVIGATION_ACTION &&
        strcmp(uri, "about:blank") != 0) {
        char *target_origin = extract_origin(uri);
        if (target_origin && g_ascii_strcasecmp(target_origin, ctx->locked_origin) != 0) {
            webkit_policy_decision_ignore(decision);
            if (ctx->on_nav_blocked)
                ctx->on_nav_blocked(ctx->data, target_origin, uri);
            g_free(target_origin);
            return TRUE;
        }
        g_free(target_origin);
    }
    return FALSE;
}

static gboolean on_wv_script_dialog(WebKitWebView *wv, WebKitScriptDialog *dialog, gpointer raw) {
    (void)wv;
    web_view_ctx_t *ctx = (web_view_ctx_t *)raw;
    if (!ctx || !ctx->on_dialog) return FALSE;
    webkit_script_dialog_ref(dialog);
    WebKitScriptDialogType dtype = webkit_script_dialog_get_dialog_type(dialog);
    const char *msg = webkit_script_dialog_get_message(dialog);
    const char *def = dtype == WEBKIT_SCRIPT_DIALOG_PROMPT
        ? webkit_script_dialog_prompt_get_default_text(dialog)
        : "";
    ctx->on_dialog(ctx->data, dialog, (int)dtype, msg ? msg : "", def ? def : "");
    return TRUE;
}

void *tl_web_view_create(void *network_session, void *related_webview,
                         tl_web_state_cb on_state, tl_web_popup_cb on_popup,
                         tl_void_cb on_close, tl_web_dialog_cb on_dialog,
                         tl_web_nav_blocked_cb on_nav_blocked, void *user_data) {
    WebKitSettings *settings = webkit_settings_new();
    webkit_settings_set_enable_javascript(settings, TRUE);
    webkit_settings_set_javascript_can_open_windows_automatically(settings, TRUE);
    webkit_settings_set_enable_developer_extras(settings, FALSE);

    WebKitUserContentManager *ucm = webkit_user_content_manager_new();
    GtkWidget *wv;
    if (related_webview) {
        wv = GTK_WIDGET(g_object_new(WEBKIT_TYPE_WEB_VIEW,
                                     "related-view", WEBKIT_WEB_VIEW(related_webview),
                                     "settings", settings,
                                     "user-content-manager", ucm,
                                     NULL));
    } else if (network_session) {
        wv = GTK_WIDGET(g_object_new(WEBKIT_TYPE_WEB_VIEW,
                                     "network-session", WEBKIT_NETWORK_SESSION(network_session),
                                     "settings", settings,
                                     "user-content-manager", ucm,
                                     NULL));
    } else {
        wv = GTK_WIDGET(g_object_new(WEBKIT_TYPE_WEB_VIEW,
                                     "settings", settings,
                                     "user-content-manager", ucm,
                                     NULL));
    }
    g_object_unref(ucm);
    g_object_unref(settings);

    web_view_ctx_t *ctx = g_new0(web_view_ctx_t, 1);
    ctx->webview = wv;
    ctx->on_state = on_state;
    ctx->on_popup = on_popup;
    ctx->on_close = on_close;
    ctx->on_dialog = on_dialog;
    ctx->on_nav_blocked = on_nav_blocked;
    ctx->data = user_data;
    g_object_set_data_full(G_OBJECT(wv), "tl-wv-ctx", ctx, free_web_view_ctx);

    g_signal_connect(wv, "notify::uri", G_CALLBACK(on_wv_prop_notify), ctx);
    g_signal_connect(wv, "notify::title", G_CALLBACK(on_wv_prop_notify), ctx);
    g_signal_connect(wv, "load-changed", G_CALLBACK(on_wv_load_changed), ctx);
    g_signal_connect(wv, "create", G_CALLBACK(on_wv_create), ctx);
    g_signal_connect(wv, "close", G_CALLBACK(on_wv_close), ctx);
    g_signal_connect(wv, "decide-policy", G_CALLBACK(on_wv_decide_policy), ctx);
    g_signal_connect(wv, "script-dialog", G_CALLBACK(on_wv_script_dialog), ctx);
    return wv;
}

void tl_web_load_uri(void *webview, const char *uri) {
    if (webview && uri) webkit_web_view_load_uri(WEBKIT_WEB_VIEW(webview), uri);
}

void tl_web_go_back(void *webview) {
    if (webview && webkit_web_view_can_go_back(WEBKIT_WEB_VIEW(webview)))
        webkit_web_view_go_back(WEBKIT_WEB_VIEW(webview));
}

void tl_web_go_forward(void *webview) {
    if (webview && webkit_web_view_can_go_forward(WEBKIT_WEB_VIEW(webview)))
        webkit_web_view_go_forward(WEBKIT_WEB_VIEW(webview));
}

void tl_web_reload(void *webview) {
    if (webview) webkit_web_view_reload(WEBKIT_WEB_VIEW(webview));
}

void tl_web_stop(void *webview) {
    if (webview) webkit_web_view_stop_loading(WEBKIT_WEB_VIEW(webview));
}

void tl_web_set_locked_origin(void *webview, const char *allowed_origin) {
    if (!webview) return;
    web_view_ctx_t *ctx = (web_view_ctx_t *)g_object_get_data(G_OBJECT(webview), "tl-wv-ctx");
    if (!ctx) return;
    g_free(ctx->locked_origin);
    ctx->locked_origin = (allowed_origin && allowed_origin[0]) ? g_strdup(allowed_origin) : NULL;
}

void tl_web_add_user_script(void *webview, const char *script, const char *world_name) {
    if (!webview || !script || !script[0]) return;
    WebKitUserContentManager *ucm = webkit_web_view_get_user_content_manager(WEBKIT_WEB_VIEW(webview));
    if (!ucm) return;
    WebKitUserScript *us = (world_name && world_name[0])
        ? webkit_user_script_new_for_world(script,
                                           WEBKIT_USER_CONTENT_INJECT_TOP_FRAME,
                                           WEBKIT_USER_SCRIPT_INJECT_AT_DOCUMENT_END,
                                           world_name, NULL, NULL)
        : webkit_user_script_new(script,
                                 WEBKIT_USER_CONTENT_INJECT_TOP_FRAME,
                                 WEBKIT_USER_SCRIPT_INJECT_AT_DOCUMENT_START,
                                 NULL, NULL);
    webkit_user_content_manager_add_script(ucm, us);
    webkit_user_script_unref(us);
}

static void on_js_eval_done(GObject *src, GAsyncResult *res, gpointer raw) {
    async_bytes_ctx_t *ctx = (async_bytes_ctx_t *)raw;
    GError *err = NULL;
    JSCValue *val = webkit_web_view_evaluate_javascript_finish(WEBKIT_WEB_VIEW(src), res, &err);
    if (!val) {
        if (ctx->cb) ctx->cb(ctx->data, NULL, 0, err ? err->message : "JavaScript evaluation failed");
        if (err) g_error_free(err);
        g_free(ctx);
        return;
    }
    char *json = NULL;
    if (jsc_value_is_undefined(val) || jsc_value_is_null(val)) {
        json = g_strdup("null");
    } else {
        json = jsc_value_to_json(val, 0);
        if (!json) {
            char *s = jsc_value_to_string(val);
            GString *gs = g_string_new("");
            json_append_escaped(gs, s ? s : "");
            g_free(s);
            json = g_string_free(gs, FALSE);
        }
    }
    g_object_unref(val);
    int len = json ? (int)strlen(json) : 0;
    if (ctx->cb) ctx->cb(ctx->data, (const uint8_t *)json, len, NULL);
    g_free(json);
    g_free(ctx);
}

void tl_web_eval_js(void *webview, const char *script, const char *world_name, tl_bytes_cb cb, void *user_data) {
    if (!webview || !script) {
        if (cb) cb(user_data, NULL, 0, "Invalid webview or script");
        return;
    }
    async_bytes_ctx_t *ctx = g_new0(async_bytes_ctx_t, 1);
    ctx->cb = cb;
    ctx->data = user_data;
    webkit_web_view_evaluate_javascript(WEBKIT_WEB_VIEW(webview),
                                        script, -1,
                                        (world_name && world_name[0]) ? world_name : NULL,
                                        NULL, NULL, on_js_eval_done, ctx);
}

static void on_async_js_done(GObject *src, GAsyncResult *res, gpointer raw) {
    async_bytes_ctx_t *ctx = (async_bytes_ctx_t *)raw;
    GError *err = NULL;
    JSCValue *val = webkit_web_view_call_async_javascript_function_finish(WEBKIT_WEB_VIEW(src), res, &err);
    if (!val) {
        if (ctx->cb) ctx->cb(ctx->data, NULL, 0, err ? err->message : "Async JavaScript evaluation failed");
        if (err) g_error_free(err);
        g_free(ctx);
        return;
    }
    char *json = NULL;
    if (jsc_value_is_undefined(val) || jsc_value_is_null(val)) {
        json = g_strdup("null");
    } else {
        json = jsc_value_to_json(val, 0);
        if (!json) {
            char *s = jsc_value_to_string(val);
            GString *gs = g_string_new("");
            json_append_escaped(gs, s ? s : "");
            g_free(s);
            json = g_string_free(gs, FALSE);
        }
    }
    g_object_unref(val);
    int len = json ? (int)strlen(json) : 0;
    if (ctx->cb) ctx->cb(ctx->data, (const uint8_t *)json, len, NULL);
    g_free(json);
    g_free(ctx);
}

void tl_web_call_async_js(void *webview, const char *body, const char *world_name, tl_bytes_cb cb, void *user_data) {
    if (!webview || !body) {
        if (cb) cb(user_data, NULL, 0, "Invalid webview or async JS body");
        return;
    }
    async_bytes_ctx_t *ctx = g_new0(async_bytes_ctx_t, 1);
    ctx->cb = cb;
    ctx->data = user_data;
    webkit_web_view_call_async_javascript_function(WEBKIT_WEB_VIEW(webview),
                                                   body, -1, NULL,
                                                   (world_name && world_name[0]) ? world_name : NULL,
                                                   NULL, NULL, on_async_js_done, ctx);
}

void tl_web_dialog_respond(void *dialog_handle, int accept, const char *prompt_text) {
    if (!dialog_handle) return;
    WebKitScriptDialog *dialog = (WebKitScriptDialog *)dialog_handle;
    WebKitScriptDialogType dtype = webkit_script_dialog_get_dialog_type(dialog);
    if (dtype == WEBKIT_SCRIPT_DIALOG_CONFIRM || dtype == WEBKIT_SCRIPT_DIALOG_BEFORE_UNLOAD_CONFIRM)
        webkit_script_dialog_confirm_set_confirmed(dialog, accept ? TRUE : FALSE);
    else if (dtype == WEBKIT_SCRIPT_DIALOG_PROMPT)
        webkit_script_dialog_prompt_set_text(dialog, accept ? (prompt_text ? prompt_text : "") : NULL);
    webkit_script_dialog_close(dialog);
    webkit_script_dialog_unref(dialog);
}

static void on_web_snap_done(GObject *src, GAsyncResult *res, gpointer raw) {
    async_bytes_ctx_t *ctx = (async_bytes_ctx_t *)raw;
    GError *err = NULL;
    GdkTexture *tex = webkit_web_view_get_snapshot_finish(WEBKIT_WEB_VIEW(src), res, &err);
    if (!tex) {
        if (ctx->cb) ctx->cb(ctx->data, NULL, 0, err ? err->message : "WebKit snapshot failed");
        if (err) g_error_free(err);
        g_free(ctx);
        return;
    }
    GBytes *png = gdk_texture_save_to_png_bytes(tex);
    g_object_unref(tex);
    if (!png) {
        if (ctx->cb) ctx->cb(ctx->data, NULL, 0, "PNG encoding failed");
        g_free(ctx);
        return;
    }
    gsize size = 0;
    const uint8_t *bytes = g_bytes_get_data(png, &size);
    if (ctx->cb) ctx->cb(ctx->data, bytes, (int)size, NULL);
    g_bytes_unref(png);
    g_free(ctx);
}

void tl_web_screenshot_png(void *webview, tl_bytes_cb cb, void *user_data) {
    if (!webview) {
        if (cb) cb(user_data, NULL, 0, "No webview");
        return;
    }
    async_bytes_ctx_t *ctx = g_new0(async_bytes_ctx_t, 1);
    ctx->cb = cb;
    ctx->data = user_data;
    webkit_web_view_get_snapshot(WEBKIT_WEB_VIEW(webview),
                                 WEBKIT_SNAPSHOT_REGION_VISIBLE,
                                 WEBKIT_SNAPSHOT_OPTIONS_NONE,
                                 NULL, on_web_snap_done, ctx);
}

static void on_cookies_loaded(GObject *src, GAsyncResult *res, gpointer raw) {
    async_bytes_ctx_t *ctx = (async_bytes_ctx_t *)raw;
    GError *err = NULL;
    GList *cookies = webkit_cookie_manager_get_all_cookies_finish(WEBKIT_COOKIE_MANAGER(src), res, &err);
    if (err) {
        if (ctx->cb) ctx->cb(ctx->data, NULL, 0, err->message);
        g_error_free(err);
        g_free(ctx);
        return;
    }
    GString *json = g_string_new("[");
    int first = 1;
    for (GList *l = cookies; l != NULL; l = l->next) {
        SoupCookie *c = (SoupCookie *)l->data;
        if (!c) continue;
        if (!first) g_string_append_c(json, ',');
        first = 0;
        GDateTime *exp = soup_cookie_get_expires(c);
        gint64 exp_unix = exp ? g_date_time_to_unix(exp) : -1;
        g_string_append(json, "{\"name\":");
        json_append_escaped(json, soup_cookie_get_name(c) ? soup_cookie_get_name(c) : "");
        g_string_append(json, ",\"value\":");
        json_append_escaped(json, soup_cookie_get_value(c) ? soup_cookie_get_value(c) : "");
        g_string_append(json, ",\"domain\":");
        json_append_escaped(json, soup_cookie_get_domain(c) ? soup_cookie_get_domain(c) : "");
        g_string_append(json, ",\"path\":");
        json_append_escaped(json, soup_cookie_get_path(c) ? soup_cookie_get_path(c) : "/");
        g_string_append_printf(json, ",\"secure\":%s,\"httpOnly\":%s,\"sameSite\":%d,\"expires\":%lld}",
                               soup_cookie_get_secure(c) ? "true" : "false",
                               soup_cookie_get_http_only(c) ? "true" : "false",
                               (int)soup_cookie_get_same_site_policy(c),
                               (long long)exp_unix);
    }
    g_string_append_c(json, ']');
    g_list_free_full(cookies, (GDestroyNotify)soup_cookie_free);

    if (ctx->cb) ctx->cb(ctx->data, (const uint8_t *)json->str, (int)json->len, NULL);
    g_string_free(json, TRUE);
    g_free(ctx);
}

void tl_web_cookies_export_json(void *network_session, tl_bytes_cb cb, void *user_data) {
    if (!network_session) {
        if (cb) cb(user_data, (const uint8_t *)"[]", 2, NULL);
        return;
    }
    WebKitCookieManager *cm = webkit_network_session_get_cookie_manager(WEBKIT_NETWORK_SESSION(network_session));
    async_bytes_ctx_t *ctx = g_new0(async_bytes_ctx_t, 1);
    ctx->cb = cb;
    ctx->data = user_data;
    webkit_cookie_manager_get_all_cookies(cm, NULL, on_cookies_loaded, ctx);
}

typedef struct {
    int remaining;
    tl_void_cb on_done;
    void *data;
} cookie_import_ctx_t;

static void on_one_cookie_added(GObject *src, GAsyncResult *res, gpointer raw) {
    cookie_import_ctx_t *ctx = (cookie_import_ctx_t *)raw;
    (void)webkit_cookie_manager_add_cookie_finish(WEBKIT_COOKIE_MANAGER(src), res, NULL);
    ctx->remaining--;
    if (ctx->remaining <= 0) {
        if (ctx->on_done) ctx->on_done(ctx->data);
        g_free(ctx);
    }
}

/* json_array is newline-separated TSV records from C# for zero-dependency C parsing:
   name \t value \t domain \t path \t secure(0/1) \t httpOnly(0/1) \t sameSite(int) \t expires(unix or -1) */
void tl_web_cookies_import_json(void *network_session, const char *records_tsv, tl_void_cb on_done, void *user_data) {
    if (!network_session || !records_tsv || !records_tsv[0]) {
        if (on_done) on_done(user_data);
        return;
    }
    WebKitCookieManager *cm = webkit_network_session_get_cookie_manager(WEBKIT_NETWORK_SESSION(network_session));
    char **lines = g_strsplit(records_tsv, "\n", -1);
    GPtrArray *parsed = g_ptr_array_new();
    for (int i = 0; lines && lines[i]; i++) {
        if (!lines[i][0]) continue;
        char **cols = g_strsplit(lines[i], "\t", 8);
        int ncols = 0;
        while (cols && cols[ncols]) ncols++;
        if (ncols >= 8 && cols[0][0] && cols[2][0]) {
            SoupCookie *c = soup_cookie_new(cols[0], cols[1], cols[2], cols[3][0] ? cols[3] : "/", -1);
            soup_cookie_set_secure(c, atoi(cols[4]) != 0);
            soup_cookie_set_http_only(c, atoi(cols[5]) != 0);
            soup_cookie_set_same_site_policy(c, (SoupSameSitePolicy)atoi(cols[6]));
            long long exp = atoll(cols[7]);
            if (exp > 0) {
                GDateTime *dt = g_date_time_new_from_unix_utc(exp);
                if (dt) { soup_cookie_set_expires(c, dt); g_date_time_unref(dt); }
            }
            g_ptr_array_add(parsed, c);
        }
        g_strfreev(cols);
    }
    g_strfreev(lines);

    if (parsed->len == 0) {
        g_ptr_array_free(parsed, TRUE);
        if (on_done) on_done(user_data);
        return;
    }

    cookie_import_ctx_t *ctx = g_new0(cookie_import_ctx_t, 1);
    ctx->remaining = (int)parsed->len;
    ctx->on_done = on_done;
    ctx->data = user_data;
    for (guint i = 0; i < parsed->len; i++) {
        SoupCookie *c = (SoupCookie *)g_ptr_array_index(parsed, i);
        webkit_cookie_manager_add_cookie(cm, c, NULL, on_one_cookie_added, ctx);
        soup_cookie_free(c);
    }
    g_ptr_array_free(parsed, TRUE);
}
