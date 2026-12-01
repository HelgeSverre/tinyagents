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

#ifdef __APPLE__
#include <stdlib.h> /* arc4random_buf */
#else
#include <sys/random.h>
#endif

static struct termios g_saved_term;
static int g_has_saved_term = 0;
static int g_in_raw = 0;
static int g_paste_on = 0;

static volatile sig_atomic_t g_interrupted = 0;
static volatile sig_atomic_t g_active_pgid = 0;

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

void ta_term_restore_exact(void) {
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
    if (pg > 0) {
        kill(-pg, SIGTERM);
    }
}

static void handle_sigterm(int sig) {
    ta_term_restore_exact();
    _exit(128 + sig);
}

int ta_isatty(int fd) {
    return isatty(fd) ? 1 : 0;
}

int ta_term_init(void) {
    if (isatty(STDIN_FILENO)) {
        if (tcgetattr(STDIN_FILENO, &g_saved_term) == 0) {
            g_has_saved_term = 1;
            return 1;
        }
    }
    return 0;
}

void ta_term_enter_raw(void) {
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

void ta_term_enter_cooked_turn(void) {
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

int ta_term_get_cols(void) {
    struct winsize ws;
    memset(&ws, 0, sizeof(ws));
    if (ioctl(STDOUT_FILENO, TIOCGWINSZ, &ws) == 0 && ws.ws_col > 0) {
        return (int)ws.ws_col;
    }
    return 80;
}

int ta_install_signals(int stdin_is_tty) {
    int was_ignored = 0;
    struct sigaction old_act;
    if (sigaction(SIGINT, NULL, &old_act) == 0) {
        if (old_act.sa_handler == SIG_IGN && stdin_is_tty) {
            was_ignored = 1;
        }
    }
    struct sigaction sa_int;
    memset(&sa_int, 0, sizeof(sa_int));
    sa_int.sa_handler = handle_sigint;
    sigemptyset(&sa_int.sa_mask);
    sa_int.sa_flags = 0; /* no SA_RESTART */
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

int ta_is_interrupted(void) { return (int)g_interrupted; }
void ta_clear_interrupted(void) { g_interrupted = 0; }
void ta_set_active_pgid(int pgid) { g_active_pgid = (sig_atomic_t)pgid; }

void ta_write_fd(int fd, const char *buf, int len) {
    if (len > 0) write_all_fd(fd, buf, (size_t)len);
}

/* Returns: 1 = byte read, 0 = timeout, -1 = EOF/error/interrupted */
int ta_read_byte_timeout(int fd, int timeout_ms, unsigned char *out_byte) {
    for (;;) {
        if (timeout_ms >= 0) {
            struct pollfd pfd;
            pfd.fd = fd;
            pfd.events = POLLIN;
            pfd.revents = 0;
            int rc = poll(&pfd, 1, timeout_ms);
            if (rc < 0) {
                if (errno == EINTR) {
                    if (g_interrupted) return -1;
                    continue;
                }
                return -1;
            }
            if (rc == 0) return 0;
        }
        ssize_t n = read(fd, out_byte, 1);
        if (n < 0) {
            if (errno == EINTR) {
                if (g_interrupted) return -1;
                continue;
            }
            return -1;
        }
        if (n == 0) return -1;
        return 1;
    }
}

/* Poll + read chunk from pipe fd.
 * Returns: >0 bytes read, 0 = timeout, -1 = EOF, -2 = interrupted */
int ta_poll_read(int fd, int timeout_ms, char *buf, int buf_cap) {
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
    ssize_t n = read(fd, buf, (size_t)buf_cap);
    if (n < 0) {
        if (errno == EINTR) return g_interrupted ? -2 : 0;
        return -1;
    }
    if (n == 0) return -1;
    return (int)n;
}

void ta_close_fd(int fd) {
    if (fd >= 0) close(fd);
}

/* Spawn command with stdin=/dev/null, merged stdout+stderr on out_fd, own process group.
 * argv_flat is NUL-separated strings terminated by empty string (double NUL). */
int ta_spawn_merged(const char *argv_flat, int argc, int *out_fd) {
    int p[2];
    if (pipe(p) != 0) return -1;

    char **argv = (char **)calloc((size_t)argc + 1, sizeof(char *));
    if (!argv) { close(p[0]); close(p[1]); return -1; }
    const char *cur = argv_flat;
    for (int i = 0; i < argc; i++) {
        argv[i] = (char *)cur;
        cur += strlen(cur) + 1;
    }
    argv[argc] = NULL;

    pid_t pid = fork();
    if (pid < 0) {
        free(argv);
        close(p[0]); close(p[1]);
        return -1;
    }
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
        execvp(argv[0], argv);
        _exit(127);
    }
    setpgid(pid, pid);
    free(argv);
    close(p[1]);
    *out_fd = p[0];
    return (int)pid;
}

/* Spawn curl -sS -N -i --connect-timeout 30 -K - feeding config_data to its stdin. */
int ta_spawn_curl(const char *cfg_data, int cfg_len, int *out_fd, int *err_fd) {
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
        char *argv[] = {"curl", "-sS", "-N", "-i", "--connect-timeout", "30", "-K", "-", NULL};
        execvp("curl", argv);
        _exit(127);
    }
    setpgid(pid, pid);
    close(in_p[0]);
    close(out_p[1]);
    close(err_p[1]);
    if (cfg_len > 0) write_all_fd(in_p[1], cfg_data, (size_t)cfg_len);
    close(in_p[1]);
    *out_fd = out_p[0];
    *err_fd = err_p[0];
    return (int)pid;
}

void ta_kill_group_and_reap(int pid, int grace_ms) {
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

int ta_reap_child(int pid) {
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

/* Filesystem & time helpers */
int ta_mkdir_p(const char *path, int mode) {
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

int ta_is_dir(const char *path) {
    struct stat st;
    return (stat(path, &st) == 0 && S_ISDIR(st.st_mode)) ? 1 : 0;
}

int ta_is_file(const char *path) {
    struct stat st;
    return (stat(path, &st) == 0 && S_ISREG(st.st_mode)) ? 1 : 0;
}

int64_t ta_file_size(const char *path) {
    struct stat st;
    if (stat(path, &st) != 0) return -1;
    return (int64_t)st.st_size;
}

int64_t ta_file_mtime_ns(const char *path) {
    struct stat st;
    if (stat(path, &st) != 0) return -1;
#ifdef __APPLE__
    return (int64_t)st.st_mtimespec.tv_sec * 1000000000LL + (int64_t)st.st_mtimespec.tv_nsec;
#else
    return (int64_t)st.st_mtim.tv_sec * 1000000000LL + (int64_t)st.st_mtim.tv_nsec;
#endif
}

int ta_read_file_bytes(const char *path, char *buf, int64_t cap) {
    int fd = open(path, O_RDONLY);
    if (fd < 0) return -1;
    int64_t off = 0;
    while (off < cap) {
        ssize_t n = read(fd, buf + off, (size_t)(cap - off));
        if (n < 0) {
            if (errno == EINTR) continue;
            close(fd);
            return -1;
        }
        if (n == 0) break;
        off += n;
    }
    close(fd);
    return (int)off;
}

int ta_write_file_bytes(const char *path, const char *buf, int len, int mode, int append_mode) {
    int flags = O_CREAT | O_WRONLY | (append_mode ? O_APPEND : O_TRUNC);
    int fd = open(path, flags, (mode_t)mode);
    if (fd < 0) return -1;
    if (len > 0) write_all_fd(fd, buf, (size_t)len);
    close(fd);
    return 0;
}

int ta_rename_file(const char *src, const char *dst) {
    return rename(src, dst) == 0 ? 0 : -1;
}

int ta_remove_file(const char *path) {
    return unlink(path) == 0 ? 0 : -1;
}

int ta_chdir(const char *path) {
    return chdir(path) == 0 ? 0 : -1;
}

int ta_getcwd(char *buf, int cap) {
    if (!getcwd(buf, (size_t)cap)) return -1;
    return (int)strlen(buf);
}

/* List regular file names in dir, separated by '\n'. Returns length written or -1. */
int ta_list_dir_files(const char *dir_path, char *buf, int cap) {
    DIR *d = opendir(dir_path);
    if (!d) return -1;
    int off = 0;
    struct dirent *ent;
    while ((ent = readdir(d)) != NULL) {
        if (ent->d_name[0] == '.' && (ent->d_name[1] == '\0' || (ent->d_name[1] == '.' && ent->d_name[2] == '\0')))
            continue;
        size_t nlen = strlen(ent->d_name);
        if (off + (int)nlen + 1 >= cap) break;
        memcpy(buf + off, ent->d_name, nlen);
        off += (int)nlen;
        buf[off++] = '\n';
    }
    closedir(d);
    return off;
}

void ta_rand_bytes(unsigned char *buf, int n) {
#ifdef __APPLE__
    arc4random_buf(buf, (size_t)n);
#else
    ssize_t r = getrandom(buf, (size_t)n, 0);
    if (r != n) {
        int fd = open("/dev/urandom", O_RDONLY);
        if (fd >= 0) {
            ssize_t got = 0;
            while (got < n) {
                ssize_t k = read(fd, buf + got, (size_t)(n - got));
                if (k <= 0) break;
                got += k;
            }
            close(fd);
        }
    }
#endif
}

int64_t ta_unix_ms(void) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    return (int64_t)tv.tv_sec * 1000LL + (int64_t)(tv.tv_usec / 1000);
}

int64_t ta_monotonic_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000LL + (int64_t)(ts.tv_nsec / 1000000);
}

void ta_utc_parts(int *year, int *mon, int *day, int *hour, int *min, int *sec, int *ms) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    time_t t = tv.tv_sec;
    struct tm g;
    gmtime_r(&t, &g);
    *year = g.tm_year + 1900;
    *mon  = g.tm_mon + 1;
    *day  = g.tm_mday;
    *hour = g.tm_hour;
    *min  = g.tm_min;
    *sec  = g.tm_sec;
    *ms   = (int)(tv.tv_usec / 1000);
}

void ta_exit(int code) {
    ta_term_restore_exact();
    _exit(code);
}
