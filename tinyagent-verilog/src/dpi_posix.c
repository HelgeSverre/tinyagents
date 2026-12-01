#ifdef __APPLE__
#define _DARWIN_C_SOURCE
#else
#define _POSIX_C_SOURCE 200809L
#define _DEFAULT_SOURCE
#endif

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/wait.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

#ifndef __APPLE__
#include <sys/random.h>
#endif

#ifdef __cplusplus
extern "C" {
#endif

static int g_argc = 0;
static char **g_argv = NULL;

static struct termios g_saved_term;
static int g_has_saved_term = 0;
static int g_in_raw = 0;
static int g_paste_on = 0;

static volatile sig_atomic_t g_interrupted = 0;
static volatile sig_atomic_t g_active_pgid = 0;

static char *g_ret_buf = NULL;
static size_t g_ret_cap = 0;

static const char *set_ret_buf(const char *data, size_t len) {
    if (len + 1 > g_ret_cap) {
        size_t nc = (len + 1) < 4096 ? 4096 : (len + 1) * 2;
        char *nb = (char *)realloc(g_ret_buf, nc);
        if (!nb) return "";
        g_ret_buf = nb;
        g_ret_cap = nc;
    }
    if (len > 0) memcpy(g_ret_buf, data, len);
    g_ret_buf[len] = '\0';
    return g_ret_buf;
}

static void write_all_fd(int fd, const char *buf, size_t len) {
    size_t off = 0;
    while (off < len) {
        ssize_t n = write(fd, buf + off, len - off);
        if (n < 0) {
            if (errno == EINTR) continue;
            return;
        }
        if (n == 0) return;
        off += (size_t)n;
    }
}

void dpi_set_args(int argc, char **argv) {
    g_argc = argc;
    g_argv = argv;
}

int dpi_argc(void) { return g_argc; }

const char *dpi_argv(int i) {
    if (i < 0 || i >= g_argc || !g_argv) return "";
    return g_argv[i] ? g_argv[i] : "";
}

int dpi_env_is_set(const char *name) {
    return getenv(name) != NULL ? 1 : 0;
}

const char *dpi_env_get(const char *name) {
    const char *v = getenv(name);
    return v ? v : "";
}

void dpi_term_restore_exact(void) {
    if (!g_has_saved_term) return;
    if (g_paste_on) {
        write_all_fd(STDOUT_FILENO, "\x1b[?2004l", 8);
        g_paste_on = 0;
    }
    tcsetattr(STDIN_FILENO, TCSANOW, &g_saved_term);
    g_in_raw = 0;
}

static void handle_sigint(int sig) {
    (void)sig;
    g_interrupted = 1;
    pid_t pg = (pid_t)g_active_pgid;
    if (pg > 0) kill(-pg, SIGTERM);
}

static void handle_sigterm(int sig) {
    dpi_term_restore_exact();
    _exit(128 + sig);
}

int dpi_isatty(int fd) { return isatty(fd) ? 1 : 0; }

int dpi_term_init(void) {
    if (isatty(STDIN_FILENO) && tcgetattr(STDIN_FILENO, &g_saved_term) == 0) {
        g_has_saved_term = 1;
        return 1;
    }
    return 0;
}

void dpi_term_enter_raw(void) {
    if (!g_has_saved_term || g_in_raw) return;
    struct termios raw = g_saved_term;
    raw.c_lflag &= ~(tcflag_t)(ICANON | ECHO | ISIG | IEXTEN);
    raw.c_iflag &= ~(tcflag_t)(IXON | ICRNL | BRKINT);
    raw.c_oflag |= (tcflag_t)OPOST;
    raw.c_cc[VMIN] = 1;
    raw.c_cc[VTIME] = 0;
    if (tcsetattr(STDIN_FILENO, TCSANOW, &raw) == 0) {
        g_in_raw = 1;
        write_all_fd(STDOUT_FILENO, "\x1b[?2004h", 8);
        g_paste_on = 1;
    }
}

void dpi_term_enter_cooked_turn(void) {
    if (!g_has_saved_term) return;
    if (g_paste_on) {
        write_all_fd(STDOUT_FILENO, "\x1b[?2004l", 8);
        g_paste_on = 0;
    }
    struct termios cooked = g_saved_term;
#ifdef ECHOCTL
    cooked.c_lflag &= ~(tcflag_t)ECHOCTL;
#endif
    tcsetattr(STDIN_FILENO, TCSANOW, &cooked);
    g_in_raw = 0;
}

int dpi_term_get_cols(void) {
    struct winsize ws;
    memset(&ws, 0, sizeof(ws));
    if (ioctl(STDOUT_FILENO, TIOCGWINSZ, &ws) == 0 && ws.ws_col > 0) {
        return (int)ws.ws_col;
    }
    return 80;
}

int dpi_install_signals(int stdin_is_tty) {
    int was_ignored = 0;
    struct sigaction old_act;
    if (sigaction(SIGINT, NULL, &old_act) == 0) {
        if (old_act.sa_handler == SIG_IGN && stdin_is_tty) was_ignored = 1;
    }
    struct sigaction sa_int;
    memset(&sa_int, 0, sizeof(sa_int));
    sa_int.sa_handler = handle_sigint;
    sigemptyset(&sa_int.sa_mask);
    sa_int.sa_flags = 0;
    sigaction(SIGINT, &sa_int, NULL);

    struct sigaction sa_term;
    memset(&sa_term, 0, sizeof(sa_term));
    sa_term.sa_handler = handle_sigterm;
    sigemptyset(&sa_term.sa_mask);
    sa_term.sa_flags = 0;
    sigaction(SIGTERM, &sa_term, NULL);
    sigaction(SIGHUP, &sa_term, NULL);
    return was_ignored;
}

int dpi_is_interrupted(void) { return (int)g_interrupted; }
void dpi_clear_interrupted(void) { g_interrupted = 0; }
void dpi_set_active_pgid(int pgid) { g_active_pgid = (sig_atomic_t)pgid; }

void dpi_write_stdout(const char *s) {
    if (s) write_all_fd(STDOUT_FILENO, s, strlen(s));
}

void dpi_write_stderr(const char *s) {
    if (s) write_all_fd(STDERR_FILENO, s, strlen(s));
}

/* Returns: >=0 byte value (0..255), -1 = timeout, -2 = EOF/interrupted */
int dpi_read_byte(int timeout_ms) {
    for (;;) {
        if (timeout_ms >= 0) {
            struct pollfd pfd;
            pfd.fd = STDIN_FILENO;
            pfd.events = POLLIN;
            pfd.revents = 0;
            int rc = poll(&pfd, 1, timeout_ms);
            if (rc < 0) {
                if (errno == EINTR) {
                    if (g_interrupted) return -2;
                    continue;
                }
                return -2;
            }
            if (rc == 0) return -1;
        }
        unsigned char ch = 0;
        ssize_t n = read(STDIN_FILENO, &ch, 1);
        if (n < 0) {
            if (errno == EINTR) {
                if (g_interrupted) return -2;
                continue;
            }
            return -2;
        }
        if (n == 0) return -2;
        return (int)ch;
    }
}

static char g_chunk_buf[8193];

/* Returns: >0 bytes read (available via dpi_last_chunk), 0 = timeout, -1 = EOF, -2 = interrupted */
int dpi_poll_read(int fd, int timeout_ms) {
    if (g_interrupted) return -2;
    struct pollfd pfd;
    pfd.fd = fd;
    pfd.events = POLLIN;
    pfd.revents = 0;
    int rc = poll(&pfd, 1, timeout_ms);
    if (g_interrupted) return -2;
    if (rc < 0) {
        if (errno == EINTR) return 0;
        return -1;
    }
    if (rc == 0) return 0;
    ssize_t n = read(fd, g_chunk_buf, 8192);
    if (n < 0) {
        if (errno == EINTR) return g_interrupted ? -2 : 0;
        return -1;
    }
    if (n == 0) return -1;
    for (ssize_t i = 0; i < n; i++) {
        if (g_chunk_buf[i] == '\0') g_chunk_buf[i] = ' ';
    }
    g_chunk_buf[n] = '\0';
    return (int)n;
}

const char *dpi_last_chunk(void) { return g_chunk_buf; }

void dpi_close_fd(int fd) {
    if (fd >= 0) close(fd);
}

/* Spawn argv builder */
static char *g_spawn_argv[64];
static int g_spawn_argc = 0;

void dpi_argv_clear(void) {
    for (int i = 0; i < g_spawn_argc; i++) {
        free(g_spawn_argv[i]);
        g_spawn_argv[i] = NULL;
    }
    g_spawn_argc = 0;
}

void dpi_argv_push(const char *arg) {
    if (g_spawn_argc < 62) {
        g_spawn_argv[g_spawn_argc++] = strdup(arg ? arg : "");
        g_spawn_argv[g_spawn_argc] = NULL;
    }
}

int dpi_spawn_merged(int *out_fd) {
    if (g_spawn_argc == 0) return -1;
    int p[2];
    if (pipe(p) != 0) return -1;
    pid_t pid = fork();
    if (pid < 0) { close(p[0]); close(p[1]); return -1; }
    if (pid == 0) {
        setpgid(0, 0);
        signal(SIGINT, SIG_DFL);
        int devnull = open("/dev/null", O_RDONLY);
        if (devnull >= 0) {
            dup2(devnull, STDIN_FILENO);
            if (devnull != STDIN_FILENO) close(devnull);
        }
        dup2(p[1], STDOUT_FILENO);
        dup2(p[1], STDERR_FILENO);
        close(p[0]);
        close(p[1]);
        execvp(g_spawn_argv[0], g_spawn_argv);
        _exit(127);
    }
    setpgid(pid, pid);
    close(p[1]);
    *out_fd = p[0];
    return (int)pid;
}

int dpi_spawn_curl(const char *cfg_data, int *out_fd, int *err_fd) {
    int in_p[2], out_p[2], err_p[2];
    if (pipe(in_p) != 0) return -1;
    if (pipe(out_p) != 0) { close(in_p[0]); close(in_p[1]); return -1; }
    if (pipe(err_p) != 0) {
        close(in_p[0]); close(in_p[1]);
        close(out_p[0]); close(out_p[1]);
        return -1;
    }
    pid_t pid = fork();
    if (pid < 0) {
        close(in_p[0]); close(in_p[1]);
        close(out_p[0]); close(out_p[1]);
        close(err_p[0]); close(err_p[1]);
        return -1;
    }
    if (pid == 0) {
        setpgid(0, 0);
        signal(SIGINT, SIG_DFL);
        dup2(in_p[0], STDIN_FILENO);
        dup2(out_p[1], STDOUT_FILENO);
        dup2(err_p[1], STDERR_FILENO);
        close(in_p[0]); close(in_p[1]);
        close(out_p[0]); close(out_p[1]);
        close(err_p[0]); close(err_p[1]);
        char *argv[] = {(char *)"curl", (char *)"-sS", (char *)"-N", (char *)"-i",
                        (char *)"--connect-timeout", (char *)"30", (char *)"-K", (char *)"-", NULL};
        execvp("curl", argv);
        _exit(127);
    }
    setpgid(pid, pid);
    close(in_p[0]);
    close(out_p[1]);
    close(err_p[1]);
    if (cfg_data) write_all_fd(in_p[1], cfg_data, strlen(cfg_data));
    close(in_p[1]);
    *out_fd = out_p[0];
    *err_fd = err_p[0];
    return (int)pid;
}

void dpi_kill_group_and_reap(int pid, int grace_ms) {
    if (pid <= 0) return;
    kill(-(pid_t)pid, SIGTERM);
    int steps = grace_ms / 50;
    if (steps < 1) steps = 1;
    for (int i = 0; i < steps; i++) {
        int st = 0;
        pid_t r = waitpid((pid_t)pid, &st, WNOHANG);
        if (r == (pid_t)pid || r < 0) return;
        struct timespec ts = {0, 50000000L};
        nanosleep(&ts, NULL);
    }
    kill(-(pid_t)pid, SIGKILL);
    int st = 0;
    while (waitpid((pid_t)pid, &st, 0) < 0 && errno == EINTR) {}
}

int dpi_reap_child(int pid) {
    if (pid <= 0) return 0;
    int st = 0;
    while (waitpid((pid_t)pid, &st, 0) < 0) {
        if (errno == EINTR) continue;
        return 1;
    }
    if (WIFEXITED(st)) return WEXITSTATUS(st);
    if (WIFSIGNALED(st)) return 128 + WTERMSIG(st);
    return 1;
}

/* Filesystem helpers */
int dpi_mkdir_p(const char *path, int mode) {
    char *tmp = strdup(path);
    if (!tmp) return -1;
    size_t len = strlen(tmp);
    if (len > 1 && tmp[len - 1] == '/') tmp[len - 1] = '\0';
    for (char *p = tmp + 1; *p; p++) {
        if (*p == '/') {
            *p = '\0';
            mkdir(tmp, (mode_t)mode);
            *p = '/';
        }
    }
    int rc = mkdir(tmp, (mode_t)mode);
    if (rc != 0 && errno == EEXIST) rc = 0;
    if (rc == 0 && mode == 0700) chmod(tmp, 0700);
    free(tmp);
    return rc;
}

int dpi_is_dir(const char *path) {
    struct stat st;
    return (stat(path, &st) == 0 && S_ISDIR(st.st_mode)) ? 1 : 0;
}

int dpi_is_file(const char *path) {
    struct stat st;
    return (stat(path, &st) == 0 && S_ISREG(st.st_mode)) ? 1 : 0;
}

int dpi_file_has_nul(const char *path) {
    int fd = open(path, O_RDONLY);
    if (fd < 0) return 0;
    unsigned char buf[8192];
    ssize_t n = read(fd, buf, sizeof(buf));
    close(fd);
    for (ssize_t i = 0; i < n; i++) {
        if (buf[i] == 0) return 1;
    }
    return 0;
}

long long dpi_file_mtime_ns(const char *path) {
    struct stat st;
    if (stat(path, &st) != 0) return -1;
#ifdef __APPLE__
    return (long long)st.st_mtimespec.tv_sec * 1000000000LL + (long long)st.st_mtimespec.tv_nsec;
#else
    return (long long)st.st_mtim.tv_sec * 1000000000LL + (long long)st.st_mtim.tv_nsec;
#endif
}

int dpi_read_file(const char *path) {
    struct stat st;
    if (stat(path, &st) != 0) return -1;
    size_t sz = (size_t)st.st_size;
    if (sz == 0) {
        set_ret_buf("", 0);
        return 0;
    }
    char *buf = (char *)malloc(sz + 1);
    if (!buf) return -1;
    int fd = open(path, O_RDONLY);
    if (fd < 0) { free(buf); return -1; }
    size_t off = 0;
    while (off < sz) {
        ssize_t n = read(fd, buf + off, sz - off);
        if (n < 0) {
            if (errno == EINTR) continue;
            close(fd); free(buf); return -1;
        }
        if (n == 0) break;
        off += (size_t)n;
    }
    close(fd);
    set_ret_buf(buf, off);
    free(buf);
    return (int)off;
}

const char *dpi_ret_str(void) { return g_ret_buf ? g_ret_buf : ""; }

int dpi_write_file(const char *path, const char *content, int mode, int append_mode) {
    int flags = O_CREAT | O_WRONLY | (append_mode ? O_APPEND : O_TRUNC);
    int fd = open(path, flags, (mode_t)mode);
    if (fd < 0) return -1;
    if (content) write_all_fd(fd, content, strlen(content));
    close(fd);
    return 0;
}

int dpi_rename(const char *src, const char *dst) { return rename(src, dst) == 0 ? 0 : -1; }
int dpi_remove(const char *path) { return unlink(path) == 0 ? 0 : -1; }
int dpi_chdir(const char *path) { return chdir(path) == 0 ? 0 : -1; }

const char *dpi_getcwd(void) {
    char buf[4096];
    if (!getcwd(buf, sizeof(buf))) return "/";
    return set_ret_buf(buf, strlen(buf));
}

const char *dpi_list_dir(const char *dir_path) {
    DIR *d = opendir(dir_path);
    if (!d) return "";
    size_t cap = 4096, len = 0;
    char *out = (char *)malloc(cap);
    if (!out) { closedir(d); return ""; }
    struct dirent *ent;
    while ((ent = readdir(d)) != NULL) {
        if (ent->d_name[0] == '.' && (ent->d_name[1] == '\0' || (ent->d_name[1] == '.' && ent->d_name[2] == '\0')))
            continue;
        size_t nl = strlen(ent->d_name);
        if (len + nl + 2 > cap) {
            cap = (len + nl + 2) * 2;
            out = (char *)realloc(out, cap);
        }
        memcpy(out + len, ent->d_name, nl);
        len += nl;
        out[len++] = '\n';
    }
    closedir(d);
    const char *res = set_ret_buf(out, len);
    free(out);
    return res;
}

unsigned int dpi_rand_u32(void) {
    unsigned int v = 0;
#ifdef __APPLE__
    arc4random_buf(&v, sizeof(v));
#else
    if (getrandom(&v, sizeof(v), 0) != sizeof(v)) {
        int fd = open("/dev/urandom", O_RDONLY);
        if (fd >= 0) { read(fd, &v, sizeof(v)); close(fd); }
    }
#endif
    return v;
}

long long dpi_unix_ms(void) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    return (long long)tv.tv_sec * 1000LL + (long long)(tv.tv_usec / 1000);
}

long long dpi_monotonic_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (long long)ts.tv_sec * 1000LL + (long long)(ts.tv_nsec / 1000000);
}

void dpi_utc_parts(int *yr, int *mo, int *dy, int *hr, int *mn, int *sc, int *ms) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    time_t t = tv.tv_sec;
    struct tm g;
    gmtime_r(&t, &g);
    *yr = g.tm_year + 1900;
    *mo = g.tm_mon + 1;
    *dy = g.tm_mday;
    *hr = g.tm_hour;
    *mn = g.tm_min;
    *sc = g.tm_sec;
    *ms = (int)(tv.tv_usec / 1000);
}

#ifdef __cplusplus
}
#endif
