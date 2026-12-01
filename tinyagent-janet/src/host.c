#ifdef __APPLE__
#define _DARWIN_C_SOURCE
#else
#define _POSIX_C_SOURCE 200809L
#endif

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <janet.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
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

#include "bundle.h"

static struct termios g_saved_term;
static int g_term_saved = 0;
static volatile sig_atomic_t g_sigint = 0;
static volatile sig_atomic_t g_active_child = 0;

static void on_sigint(int sig) {
    (void)sig;
    g_sigint = 1;
    pid_t p = (pid_t)g_active_child;
    if (p > 0) kill(-p, SIGTERM);
}

static void on_sigterm(int sig) {
    pid_t p = (pid_t)g_active_child;
    if (p > 0) kill(-p, SIGTERM);
    if (g_term_saved) tcsetattr(STDIN_FILENO, TCSANOW, &g_saved_term);
    _exit(128 + sig);
}

static Janet cfun_isatty(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    int fd = janet_getinteger(argv, 0);
    return janet_wrap_boolean(isatty(fd) ? 1 : 0);
}

static Janet cfun_term_save(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 0);
    (void)argv;
    if (isatty(STDIN_FILENO) && tcgetattr(STDIN_FILENO, &g_saved_term) == 0) {
        g_term_saved = 1;
        return janet_wrap_true();
    }
    return janet_wrap_false();
}

static Janet cfun_term_restore(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 0);
    (void)argv;
    if (g_term_saved) tcsetattr(STDIN_FILENO, TCSANOW, &g_saved_term);
    return janet_wrap_nil();
}

static Janet cfun_term_raw(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 0);
    (void)argv;
    if (!g_term_saved) return janet_wrap_nil();
    struct termios raw = g_saved_term;
    raw.c_iflag &= ~(unsigned long)(BRKINT | ICRNL | INPCK | ISTRIP | IXON);
    raw.c_oflag |= (unsigned long)(OPOST);
    raw.c_cflag |= (unsigned long)(CS8);
    raw.c_lflag &= ~(unsigned long)(ECHO | ICANON | IEXTEN | ISIG);
    raw.c_cc[VMIN] = 1;
    raw.c_cc[VTIME] = 0;
    tcsetattr(STDIN_FILENO, TCSANOW, &raw);
    return janet_wrap_nil();
}

static Janet cfun_term_cooked_turn(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 0);
    (void)argv;
    if (!g_term_saved) return janet_wrap_nil();
    struct termios t = g_saved_term;
#ifdef ECHOCTL
    t.c_lflag &= ~(unsigned long)(ECHOCTL);
#endif
    tcsetattr(STDIN_FILENO, TCSANOW, &t);
    return janet_wrap_nil();
}

static Janet cfun_term_cols(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 0);
    (void)argv;
    struct winsize ws;
    if (isatty(STDOUT_FILENO) && ioctl(STDOUT_FILENO, TIOCGWINSZ, &ws) == 0 && ws.ws_col > 0)
        return janet_wrap_integer(ws.ws_col);
    if (isatty(STDIN_FILENO) && ioctl(STDIN_FILENO, TIOCGWINSZ, &ws) == 0 && ws.ws_col > 0)
        return janet_wrap_integer(ws.ws_col);
    const char *env = getenv("COLUMNS");
    if (env && *env) {
        long c = strtol(env, NULL, 10);
        if (c > 0) return janet_wrap_integer((int32_t)c);
    }
    return janet_wrap_integer(80);
}

static Janet cfun_install_signals(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 0);
    (void)argv;
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = on_sigint;
    sigemptyset(&sa.sa_mask);
    sa.sa_flags = 0;
    sigaction(SIGINT, &sa, NULL);

    struct sigaction st;
    memset(&st, 0, sizeof(st));
    st.sa_handler = on_sigterm;
    sigemptyset(&st.sa_mask);
    sigaction(SIGTERM, &st, NULL);
    sigaction(SIGHUP, &st, NULL);
    signal(SIGPIPE, SIG_IGN);
    return janet_wrap_nil();
}

static Janet cfun_sigint_flag(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 0);
    (void)argv;
    return janet_wrap_boolean(g_sigint ? 1 : 0);
}

static Janet cfun_sigint_clear(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 0);
    (void)argv;
    g_sigint = 0;
    return janet_wrap_nil();
}

static Janet cfun_set_active_child(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    g_active_child = (sig_atomic_t)janet_getinteger(argv, 0);
    return janet_wrap_nil();
}

static Janet cfun_kill_pgrp(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    pid_t pid = (pid_t)janet_getinteger(argv, 0);
    int grace_ms = janet_getinteger(argv, 1);
    if (pid <= 0) return janet_wrap_nil();
    kill(-pid, SIGTERM);
    int waited = 0, status = 0;
    while (waited < grace_ms) {
        pid_t r = waitpid(pid, &status, WNOHANG);
        if (r == pid || (r < 0 && errno == ECHILD)) return janet_wrap_nil();
        struct timespec ts = {0, 20000000L};
        nanosleep(&ts, NULL);
        waited += 20;
    }
    kill(-pid, SIGKILL);
    waitpid(pid, &status, 0);
    return janet_wrap_nil();
}

/* Returns 0..255 on byte, -1 on EOF, -2 on timeout, -3 on EINTR */
static Janet cfun_read_byte_timeout(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    int timeout_ms = janet_getinteger(argv, 0);
    struct pollfd pfd = { .fd = STDIN_FILENO, .events = POLLIN, .revents = 0 };
    int pr = poll(&pfd, 1, timeout_ms);
    if (pr < 0) return janet_wrap_integer(errno == EINTR ? -3 : -1);
    if (pr == 0) return janet_wrap_integer(-2);
    unsigned char ch = 0;
    ssize_t n = read(STDIN_FILENO, &ch, 1);
    if (n == 1) return janet_wrap_integer((int32_t)ch);
    if (n < 0 && errno == EINTR) return janet_wrap_integer(-3);
    return janet_wrap_integer(-1);
}

static Janet cfun_write_fd(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    int fd = janet_getinteger(argv, 0);
    JanetByteView bv = janet_getbytes(argv, 1);
    int32_t off = 0;
    while (off < bv.len) {
        ssize_t w = write(fd, bv.bytes + off, (size_t)(bv.len - off));
        if (w < 0) {
            if (errno == EINTR) continue;
            return janet_wrap_integer(-1);
        }
        off += (int32_t)w;
    }
    return janet_wrap_integer(off);
}

static Janet cfun_now_ms(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 0);
    (void)argv;
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    double ms = (double)ts.tv_sec * 1000.0 + (double)(ts.tv_nsec / 1000000L);
    return janet_wrap_number(ms);
}

static Janet cfun_now_rfc3339(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 0);
    (void)argv;
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    struct tm tm;
    gmtime_r(&ts.tv_sec, &tm);
    char buf[64];
    int n = snprintf(buf, sizeof(buf), "%04d-%02d-%02dT%02d:%02d:%02d.%03dZ",
        tm.tm_year + 1900, tm.tm_mon + 1, tm.tm_mday,
        tm.tm_hour, tm.tm_min, tm.tm_sec, (int)(ts.tv_nsec / 1000000L));
    return janet_stringv((const uint8_t *)buf, n);
}

static Janet cfun_today_iso(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 0);
    (void)argv;
    time_t now = time(NULL);
    struct tm tm;
    localtime_r(&now, &tm);
    char buf[32];
    int n = snprintf(buf, sizeof(buf), "%04d-%02d-%02d",
        tm.tm_year + 1900, tm.tm_mon + 1, tm.tm_mday);
    return janet_stringv((const uint8_t *)buf, n);
}

static Janet cfun_random_bytes(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    int32_t n = janet_getinteger(argv, 0);
    if (n <= 0) return janet_stringv((const uint8_t *)"", 0);
    uint8_t *buf = janet_string_begin(n);
#ifdef __APPLE__
    arc4random_buf(buf, (size_t)n);
#else
    int fd = open("/dev/urandom", O_RDONLY);
    if (fd >= 0) { ssize_t _r = read(fd, buf, (size_t)n); (void)_r; close(fd); }
#endif
    return janet_wrap_string(janet_string_end(buf));
}

static Janet cfun_mkdir_p_0700(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    const char *path = janet_getcstring(argv, 0);
    char *s = strdup(path);
    for (char *p = s + 1; *p; p++) {
        if (*p == '/') { *p = '\0'; mkdir(s, 0700); *p = '/'; }
    }
    int rc = mkdir(s, 0700);
    if (rc < 0 && errno == EEXIST) rc = 0;
    chmod(s, 0700);
    free(s);
    return janet_wrap_boolean(rc == 0);
}

static Janet cfun_write_file_mode(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 3);
    const char *path = janet_getcstring(argv, 0);
    JanetByteView bv = janet_getbytes(argv, 1);
    int mode = janet_getinteger(argv, 2);
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, (mode_t)mode);
    if (fd < 0) return janet_wrap_false();
    fchmod(fd, (mode_t)mode);
    int32_t off = 0;
    while (off < bv.len) {
        ssize_t w = write(fd, bv.bytes + off, (size_t)(bv.len - off));
        if (w < 0) { if (errno == EINTR) continue; close(fd); return janet_wrap_false(); }
        off += (int32_t)w;
    }
    close(fd);
    return janet_wrap_true();
}

static Janet cfun_append_file_0600(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    const char *path = janet_getcstring(argv, 0);
    JanetByteView bv = janet_getbytes(argv, 1);
    int fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0600);
    if (fd < 0) return janet_wrap_false();
    fchmod(fd, 0600);
    int32_t off = 0;
    while (off < bv.len) {
        ssize_t w = write(fd, bv.bytes + off, (size_t)(bv.len - off));
        if (w < 0) { if (errno == EINTR) continue; close(fd); return janet_wrap_false(); }
        off += (int32_t)w;
    }
    close(fd);
    return janet_wrap_true();
}

static Janet cfun_read_file_all(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    const char *path = janet_getcstring(argv, 0);
    int fd = open(path, O_RDONLY);
    if (fd < 0) return janet_wrap_nil();
    JanetBuffer *b = janet_buffer(4096);
    uint8_t tmp[4096];
    for (;;) {
        ssize_t n = read(fd, tmp, sizeof(tmp));
        if (n < 0) { if (errno == EINTR) continue; close(fd); return janet_wrap_nil(); }
        if (n == 0) break;
        janet_buffer_push_bytes(b, tmp, (int32_t)n);
    }
    close(fd);
    return janet_stringv(b->data, b->count);
}

typedef struct { char *name; time_t mtime; long nsec; } DirEnt;
static int cmp_de(const void *a, const void *b) {
    const DirEnt *x = (const DirEnt *)a, *y = (const DirEnt *)b;
    if (y->mtime != x->mtime) return (y->mtime > x->mtime) ? 1 : -1;
    if (y->nsec != x->nsec) return (y->nsec > x->nsec) ? 1 : -1;
    return strcmp(y->name, x->name);
}

static Janet cfun_list_jsonl_desc(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    const char *dir = janet_getcstring(argv, 0);
    JanetArray *res = janet_array(8);
    DIR *dp = opendir(dir);
    if (!dp) return janet_wrap_array(res);
    DirEnt *arr = NULL;
    size_t count = 0, cap = 0;
    struct dirent *de;
    while ((de = readdir(dp)) != NULL) {
        size_t nl = strlen(de->d_name);
        if (nl < 7 || strcmp(de->d_name + nl - 6, ".jsonl") != 0) continue;
        char full[4096];
        snprintf(full, sizeof(full), "%s/%s", dir, de->d_name);
        struct stat st;
        if (stat(full, &st) != 0) continue;
        if (count == cap) { cap = cap ? cap * 2 : 16; arr = realloc(arr, cap * sizeof(DirEnt)); }
        arr[count].name = strdup(de->d_name);
#ifdef __APPLE__
        arr[count].mtime = st.st_mtimespec.tv_sec;
        arr[count].nsec = st.st_mtimespec.tv_nsec;
#else
        arr[count].mtime = st.st_mtim.tv_sec;
        arr[count].nsec = st.st_mtim.tv_nsec;
#endif
        count++;
    }
    closedir(dp);
    if (count > 0) {
        qsort(arr, count, sizeof(DirEnt), cmp_de);
        for (size_t i = 0; i < count; i++) {
            janet_array_push(res, janet_cstringv(arr[i].name));
            free(arr[i].name);
        }
        free(arr);
    }
    return janet_wrap_array(res);
}

static Janet cfun_dir_exists(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    struct stat st;
    return janet_wrap_boolean(stat(janet_getcstring(argv, 0), &st) == 0 && S_ISDIR(st.st_mode));
}

static Janet cfun_mktemp_0600(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 0);
    (void)argv;
    const char *tmp = getenv("TMPDIR");
    if (!tmp || !*tmp) tmp = "/tmp";
    char buf[512];
    snprintf(buf, sizeof(buf), "%s/tinyagent-janet-XXXXXX", tmp);
    int fd = mkstemp(buf);
    if (fd < 0) return janet_wrap_nil();
    fchmod(fd, 0600);
    close(fd);
    return janet_cstringv(buf);
}

static Janet cfun_spawn_bash(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    const char *cmd = janet_getcstring(argv, 0);
    int pfd[2];
    if (pipe(pfd) != 0) return janet_wrap_nil();
    pid_t pid = fork();
    if (pid < 0) { close(pfd[0]); close(pfd[1]); return janet_wrap_nil(); }
    if (pid == 0) {
        setpgid(0, 0);
        int dn = open("/dev/null", O_RDONLY);
        if (dn >= 0) { dup2(dn, STDIN_FILENO); close(dn); }
        dup2(pfd[1], STDOUT_FILENO);
        dup2(pfd[1], STDERR_FILENO);
        close(pfd[0]); close(pfd[1]);
        char *c_argv[] = { "bash", "-c", (char *)cmd, NULL };
        execvp("bash", c_argv);
        _exit(127);
    }
    setpgid(pid, pid);
    close(pfd[1]);
    Janet tup[2] = { janet_wrap_integer((int32_t)pid), janet_wrap_integer(pfd[0]) };
    return janet_wrap_tuple(janet_tuple_n(tup, 2));
}

static Janet cfun_spawn_curl(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 0);
    (void)argv;
    int pin[2], pout[2], perr[2];
    if (pipe(pin) != 0) return janet_wrap_nil();
    if (pipe(pout) != 0) { close(pin[0]); close(pin[1]); return janet_wrap_nil(); }
    if (pipe(perr) != 0) { close(pin[0]); close(pin[1]); close(pout[0]); close(pout[1]); return janet_wrap_nil(); }
    pid_t pid = fork();
    if (pid < 0) {
        close(pin[0]); close(pin[1]); close(pout[0]); close(pout[1]); close(perr[0]); close(perr[1]);
        return janet_wrap_nil();
    }
    if (pid == 0) {
        setpgid(0, 0);
        dup2(pin[0], STDIN_FILENO);
        dup2(pout[1], STDOUT_FILENO);
        dup2(perr[1], STDERR_FILENO);
        close(pin[0]); close(pin[1]); close(pout[0]); close(pout[1]); close(perr[0]); close(perr[1]);
        char *c_argv[] = { "curl", "-sS", "-N", "-i", "--connect-timeout", "30", "-K", "-", NULL };
        execvp("curl", c_argv);
        _exit(127);
    }
    setpgid(pid, pid);
    close(pin[0]); close(pout[1]); close(perr[1]);
    Janet tup[4] = {
        janet_wrap_integer((int32_t)pid),
        janet_wrap_integer(pin[1]),
        janet_wrap_integer(pout[0]),
        janet_wrap_integer(perr[0])
    };
    return janet_wrap_tuple(janet_tuple_n(tup, 4));
}

/* Returns: string (chunk >0 bytes), :eof, :timeout, or :eintr */
static Janet cfun_poll_read(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    int fd = janet_getinteger(argv, 0);
    int timeout_ms = janet_getinteger(argv, 1);
    struct pollfd pfd = { .fd = fd, .events = POLLIN, .revents = 0 };
    int pr = poll(&pfd, 1, timeout_ms);
    if (pr < 0) return janet_ckeywordv(errno == EINTR ? "eintr" : "eof");
    if (pr == 0) return janet_ckeywordv("timeout");
    uint8_t buf[4096];
    ssize_t n = read(fd, buf, sizeof(buf));
    if (n < 0) return janet_ckeywordv(errno == EINTR ? "eintr" : "eof");
    if (n == 0) return janet_ckeywordv("eof");
    return janet_stringv(buf, (int32_t)n);
}

static Janet cfun_close_fd(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    int fd = janet_getinteger(argv, 0);
    if (fd >= 0) close(fd);
    return janet_wrap_nil();
}

static Janet cfun_waitpid(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    pid_t pid = (pid_t)janet_getinteger(argv, 0);
    if (pid <= 0) return janet_wrap_integer(0);
    int status = 0;
    while (waitpid(pid, &status, 0) < 0) {
        if (errno == EINTR) continue;
        return janet_wrap_integer(1);
    }
    if (WIFEXITED(status)) return janet_wrap_integer(WEXITSTATUS(status));
    if (WIFSIGNALED(status)) return janet_wrap_integer(128 + WTERMSIG(status));
    return janet_wrap_integer(1);
}

static Janet cfun_exit(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    int code = janet_getinteger(argv, 0);
    if (g_term_saved) tcsetattr(STDIN_FILENO, TCSANOW, &g_saved_term);
    exit(code);
}

static const JanetReg ta_cfuns[] = {
    {"ta/isatty", cfun_isatty, NULL},
    {"ta/term-save", cfun_term_save, NULL},
    {"ta/term-restore", cfun_term_restore, NULL},
    {"ta/term-raw", cfun_term_raw, NULL},
    {"ta/term-cooked-turn", cfun_term_cooked_turn, NULL},
    {"ta/term-cols", cfun_term_cols, NULL},
    {"ta/install-signals", cfun_install_signals, NULL},
    {"ta/sigint-flag", cfun_sigint_flag, NULL},
    {"ta/sigint-clear", cfun_sigint_clear, NULL},
    {"ta/set-active-child", cfun_set_active_child, NULL},
    {"ta/kill-pgrp", cfun_kill_pgrp, NULL},
    {"ta/read-byte-timeout", cfun_read_byte_timeout, NULL},
    {"ta/write-fd", cfun_write_fd, NULL},
    {"ta/now-ms", cfun_now_ms, NULL},
    {"ta/now-rfc3339", cfun_now_rfc3339, NULL},
    {"ta/today-iso", cfun_today_iso, NULL},
    {"ta/random-bytes", cfun_random_bytes, NULL},
    {"ta/mkdir-p-0700", cfun_mkdir_p_0700, NULL},
    {"ta/write-file-mode", cfun_write_file_mode, NULL},
    {"ta/append-file-0600", cfun_append_file_0600, NULL},
    {"ta/read-file-all", cfun_read_file_all, NULL},
    {"ta/list-jsonl-desc", cfun_list_jsonl_desc, NULL},
    {"ta/dir-exists", cfun_dir_exists, NULL},
    {"ta/mktemp-0600", cfun_mktemp_0600, NULL},
    {"ta/spawn-bash", cfun_spawn_bash, NULL},
    {"ta/spawn-curl", cfun_spawn_curl, NULL},
    {"ta/poll-read", cfun_poll_read, NULL},
    {"ta/close-fd", cfun_close_fd, NULL},
    {"ta/waitpid", cfun_waitpid, NULL},
    {"ta/exit", cfun_exit, NULL},
    {NULL, NULL, NULL}
};

int main(int argc, char **argv) {
    janet_init();
    JanetTable *env = janet_core_env(NULL);
    janet_cfuns(env, NULL, ta_cfuns);

    /* Expose CLI args as `cli-args` tuple */
    JanetArray *args = janet_array(argc > 1 ? argc - 1 : 0);
    for (int i = 1; i < argc; i++) {
        janet_array_push(args, janet_cstringv(argv[i]));
    }
    janet_def(env, "cli-args", janet_wrap_array(args), NULL);

    Janet out;
    int rc = janet_dobytes(env, ta_janet_bundle, (int32_t)ta_janet_bundle_len, "tinyagent", &out);
    if (g_term_saved) tcsetattr(STDIN_FILENO, TCSANOW, &g_saved_term);
    janet_deinit();
    return rc ? 1 : 0;
}
