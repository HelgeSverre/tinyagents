#ifdef __APPLE__
#define _DARWIN_C_SOURCE
#else
#define _POSIX_C_SOURCE 200809L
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
#include <sys/types.h>
#include <sys/wait.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

static struct termios g_saved_term;
static int g_term_saved = 0;
static volatile sig_atomic_t g_sigint = 0;
static volatile sig_atomic_t g_active_child = 0;

long ta_isatty(long fd) { return isatty((int)fd) ? 1 : 0; }

long ta_term_save(void) {
    if (!isatty(STDIN_FILENO)) return 0;
    if (tcgetattr(STDIN_FILENO, &g_saved_term) == 0) {
        g_term_saved = 1;
        return 1;
    }
    return 0;
}

void ta_term_restore(void) {
    if (g_term_saved) {
        tcsetattr(STDIN_FILENO, TCSANOW, &g_saved_term);
    }
}

void ta_term_raw(void) {
    if (!g_term_saved) return;
    struct termios raw = g_saved_term;
    raw.c_iflag &= ~(unsigned long)(BRKINT | ICRNL | INPCK | ISTRIP | IXON);
    raw.c_oflag |= (unsigned long)(OPOST);
    raw.c_cflag |= (unsigned long)(CS8);
    raw.c_lflag &= ~(unsigned long)(ECHO | ICANON | IEXTEN | ISIG);
    raw.c_cc[VMIN] = 1;
    raw.c_cc[VTIME] = 0;
    tcsetattr(STDIN_FILENO, TCSANOW, &raw);
}

void ta_term_cooked_turn(void) {
    if (!g_term_saved) return;
    struct termios t = g_saved_term;
#ifdef ECHOCTL
    t.c_lflag &= ~(unsigned long)(ECHOCTL);
#endif
    tcsetattr(STDIN_FILENO, TCSANOW, &t);
}

long ta_term_cols(void) {
    struct winsize ws;
    if (isatty(STDOUT_FILENO) && ioctl(STDOUT_FILENO, TIOCGWINSZ, &ws) == 0 && ws.ws_col > 0) {
        return (long)ws.ws_col;
    }
    if (isatty(STDIN_FILENO) && ioctl(STDIN_FILENO, TIOCGWINSZ, &ws) == 0 && ws.ws_col > 0) {
        return (long)ws.ws_col;
    }
    const char *env = getenv("COLUMNS");
    if (env && *env) {
        long c = strtol(env, NULL, 10);
        if (c > 0) return c;
    }
    return 80;
}

static void on_sigint(int sig) {
    (void)sig;
    g_sigint = 1;
    pid_t p = (pid_t)g_active_child;
    if (p > 0) {
        kill(-p, SIGTERM);
    }
}

static void on_sigterm(int sig) {
    pid_t p = (pid_t)g_active_child;
    if (p > 0) kill(-p, SIGTERM);
    ta_term_restore();
    _exit(128 + sig);
}

void ta_install_signals(void) {
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = on_sigint;
    sigemptyset(&sa.sa_mask);
    sa.sa_flags = 0; /* no SA_RESTART so poll/read returns EINTR */
    sigaction(SIGINT, &sa, NULL);

    struct sigaction st;
    memset(&st, 0, sizeof(st));
    st.sa_handler = on_sigterm;
    sigemptyset(&st.sa_mask);
    sigaction(SIGTERM, &st, NULL);
    sigaction(SIGHUP, &st, NULL);

    signal(SIGPIPE, SIG_IGN);
}

long ta_sigint_flag(void) { return (long)g_sigint; }
void ta_sigint_clear(void) { g_sigint = 0; }
void ta_set_active_child(long pid) { g_active_child = (sig_atomic_t)pid; }

void ta_kill_pgrp(long pid, long grace_ms) {
    if (pid <= 0) return;
    kill(-(pid_t)pid, SIGTERM);
    int waited = 0;
    int status = 0;
    while (waited < grace_ms) {
        pid_t r = waitpid((pid_t)pid, &status, WNOHANG);
        if (r == (pid_t)pid || (r < 0 && errno == ECHILD)) return;
        struct timespec ts = {0, 20000000L}; /* 20ms */
        nanosleep(&ts, NULL);
        waited += 20;
    }
    kill(-(pid_t)pid, SIGKILL);
    waitpid((pid_t)pid, &status, 0);
}

/* Read one byte from stdin with timeout_ms (-1 = blocking).
   Returns 0..255 on byte, -1 on EOF, -2 on timeout, -3 on EINTR/sigint. */
long ta_read_byte_timeout(long timeout_ms) {
    struct pollfd pfd;
    pfd.fd = STDIN_FILENO;
    pfd.events = POLLIN;
    pfd.revents = 0;
    int pr = poll(&pfd, 1, (int)timeout_ms);
    if (pr < 0) {
        if (errno == EINTR) return -3;
        return -1;
    }
    if (pr == 0) return -2;
    unsigned char ch = 0;
    ssize_t n = read(STDIN_FILENO, &ch, 1);
    if (n == 1) return (long)ch;
    if (n < 0 && errno == EINTR) return -3;
    return -1;
}

long ta_write_fd(long fd, const char *buf, long len) {
    long off = 0;
    while (off < len) {
        ssize_t w = write((int)fd, buf + off, (size_t)(len - off));
        if (w < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        off += (long)w;
    }
    return off;
}

long ta_now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    return (long)ts.tv_sec * 1000L + (long)(ts.tv_nsec / 1000000L);
}

long ta_now_rfc3339_ms(char *buf, long cap) {
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    struct tm tm;
    gmtime_r(&ts.tv_sec, &tm);
    int n = snprintf(buf, (size_t)cap, "%04d-%02d-%02dT%02d:%02d:%02d.%03dZ",
        tm.tm_year + 1900, tm.tm_mon + 1, tm.tm_mday,
        tm.tm_hour, tm.tm_min, tm.tm_sec, (int)(ts.tv_nsec / 1000000L));
    return (long)n;
}

long ta_today_iso(char *buf, long cap) {
    time_t now = time(NULL);
    struct tm tm;
    localtime_r(&now, &tm);
    int n = snprintf(buf, (size_t)cap, "%04d-%02d-%02d",
        tm.tm_year + 1900, tm.tm_mon + 1, tm.tm_mday);
    return (long)n;
}

void ta_random_bytes(unsigned char *buf, long len) {
#ifdef __APPLE__
    arc4random_buf(buf, (size_t)len);
#else
    int fd = open("/dev/urandom", O_RDONLY);
    if (fd >= 0) {
        ssize_t _r = read(fd, buf, (size_t)len);
        (void)_r;
        close(fd);
    }
#endif
}

/* Helper to copy Forth (addr, len) to NUL-terminated C string */
static char *ta_cstr(const char *p, long n) {
    char *s = (char *)malloc((size_t)n + 1);
    if (!s) return NULL;
    if (n > 0) memcpy(s, p, (size_t)n);
    s[n] = '\0';
    return s;
}

long ta_mkdir_p_0700(const char *path, long len) {
    char *s = ta_cstr(path, len);
    if (!s) return -1;
    for (char *p = s + 1; *p; p++) {
        if (*p == '/') {
            *p = '\0';
            mkdir(s, 0700);
            *p = '/';
        }
    }
    int rc = mkdir(s, 0700);
    if (rc < 0 && errno == EEXIST) rc = 0;
    chmod(s, 0700);
    free(s);
    return (long)rc;
}

long ta_file_exists(const char *path, long len) {
    char *s = ta_cstr(path, len);
    if (!s) return 0;
    struct stat st;
    int ok = (stat(s, &st) == 0 && S_ISREG(st.st_mode));
    free(s);
    return ok ? 1 : 0;
}

long ta_dir_exists(const char *path, long len) {
    char *s = ta_cstr(path, len);
    if (!s) return 0;
    struct stat st;
    int ok = (stat(s, &st) == 0 && S_ISDIR(st.st_mode));
    free(s);
    return ok ? 1 : 0;
}

long ta_getcwd(char *buf, long cap) {
    if (!getcwd(buf, (size_t)cap)) return 0;
    return (long)strlen(buf);
}

long ta_chdir(const char *path, long len) {
    char *s = ta_cstr(path, len);
    if (!s) return -1;
    int rc = chdir(s);
    free(s);
    return (long)rc;
}

long ta_unlink(const char *path, long len) {
    char *s = ta_cstr(path, len);
    if (!s) return -1;
    int rc = unlink(s);
    free(s);
    return (long)rc;
}

long ta_file_size(const char *path, long len) {
    char *s = ta_cstr(path, len);
    if (!s) return -1;
    struct stat st;
    long sz = (stat(s, &st) == 0) ? (long)st.st_size : -1;
    free(s);
    return sz;
}

/* Read entire file into malloc'd buffer (caller frees via ta_free).
   Returns length >= 0 on success, -1 on error. Writes ptr into *out_ptr. */
long ta_read_file_all(const char *path, long len, long *out_ptr) {
    char *s = ta_cstr(path, len);
    if (!s) return -1;
    int fd = open(s, O_RDONLY);
    free(s);
    if (fd < 0) return -1;
    size_t cap = 4096, sz = 0;
    char *buf = (char *)malloc(cap + 1);
    if (!buf) { close(fd); return -1; }
    for (;;) {
        if (sz + 4096 > cap) {
            cap *= 2;
            char *nb = (char *)realloc(buf, cap + 1);
            if (!nb) { free(buf); close(fd); return -1; }
            buf = nb;
        }
        ssize_t n = read(fd, buf + sz, cap - sz);
        if (n < 0) {
            if (errno == EINTR) continue;
            free(buf); close(fd); return -1;
        }
        if (n == 0) break;
        sz += (size_t)n;
    }
    close(fd);
    buf[sz] = '\0';
    *out_ptr = (long)(intptr_t)buf;
    return (long)sz;
}

void ta_free(long ptr) {
    if (ptr) free((void *)(intptr_t)ptr);
}

long ta_write_file_0600(const char *path, long plen, const char *data, long dlen) {
    char *s = ta_cstr(path, plen);
    if (!s) return -1;
    int fd = open(s, O_WRONLY | O_CREAT | O_TRUNC, 0600);
    if (fd < 0) { free(s); return -1; }
    fchmod(fd, 0600);
    long w = ta_write_fd(fd, data, dlen);
    close(fd);
    free(s);
    return (w == dlen) ? 0 : -1;
}

long ta_write_file_0644(const char *path, long plen, const char *data, long dlen) {
    char *s = ta_cstr(path, plen);
    if (!s) return -1;
    int fd = open(s, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) { free(s); return -1; }
    long w = ta_write_fd(fd, data, dlen);
    close(fd);
    free(s);
    return (w == dlen) ? 0 : -1;
}

long ta_append_file_0600(const char *path, long plen, const char *data, long dlen) {
    char *s = ta_cstr(path, plen);
    if (!s) return -1;
    int fd = open(s, O_WRONLY | O_CREAT | O_APPEND, 0600);
    if (fd < 0) { free(s); return -1; }
    fchmod(fd, 0600);
    long w = ta_write_fd(fd, data, dlen);
    close(fd);
    free(s);
    return (w == dlen) ? 0 : -1;
}

/* List *.jsonl files in dir, sorted descending by mtime (newest first), newline-separated.
   Writes malloc'd buffer into *out_ptr, returns byte length. */
typedef struct { char *name; time_t mtime; long nsec; } DirEnt;
static int cmp_dirent_desc(const void *a, const void *b) {
    const DirEnt *x = (const DirEnt *)a;
    const DirEnt *y = (const DirEnt *)b;
    if (y->mtime != x->mtime) return (y->mtime > x->mtime) ? 1 : -1;
    if (y->nsec != x->nsec) return (y->nsec > x->nsec) ? 1 : -1;
    return strcmp(y->name, x->name);
}

long ta_list_jsonl_desc(const char *dir, long dlen, long *out_ptr) {
    char *ds = ta_cstr(dir, dlen);
    if (!ds) return 0;
    DIR *dp = opendir(ds);
    if (!dp) { free(ds); *out_ptr = 0; return 0; }
    DirEnt *arr = NULL;
    size_t count = 0, cap = 0;
    struct dirent *de;
    while ((de = readdir(dp)) != NULL) {
        size_t nl = strlen(de->d_name);
        if (nl < 7 || strcmp(de->d_name + nl - 6, ".jsonl") != 0) continue;
        char full[4096];
        snprintf(full, sizeof(full), "%s/%s", ds, de->d_name);
        struct stat st;
        if (stat(full, &st) != 0) continue;
        if (count == cap) {
            cap = cap ? cap * 2 : 16;
            arr = (DirEnt *)realloc(arr, cap * sizeof(DirEnt));
        }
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
    free(ds);
    if (count == 0) { free(arr); *out_ptr = 0; return 0; }
    qsort(arr, count, sizeof(DirEnt), cmp_dirent_desc);
    size_t total = 0;
    for (size_t i = 0; i < count; i++) total += strlen(arr[i].name) + 1;
    char *out = (char *)malloc(total + 1);
    size_t pos = 0;
    for (size_t i = 0; i < count; i++) {
        size_t nl = strlen(arr[i].name);
        memcpy(out + pos, arr[i].name, nl);
        pos += nl;
        out[pos++] = '\n';
        free(arr[i].name);
    }
    out[pos] = '\0';
    free(arr);
    *out_ptr = (long)(intptr_t)out;
    return (long)pos;
}

/* Spawn /bin/bash -c <cmd> in its own process group with stdout+stderr merged to pipe.
   Writes read_fd into *out_fd, returns pid (>0) or -1. */
long ta_spawn_bash(const char *cmd, long clen, long *out_fd) {
    char *cs = ta_cstr(cmd, clen);
    if (!cs) return -1;
    int pfd[2];
    if (pipe(pfd) != 0) { free(cs); return -1; }
    pid_t pid = fork();
    if (pid < 0) {
        close(pfd[0]); close(pfd[1]); free(cs); return -1;
    }
    if (pid == 0) {
        setpgid(0, 0);
        int dn = open("/dev/null", O_RDONLY);
        if (dn >= 0) { dup2(dn, STDIN_FILENO); close(dn); }
        dup2(pfd[1], STDOUT_FILENO);
        dup2(pfd[1], STDERR_FILENO);
        close(pfd[0]); close(pfd[1]);
        char *argv[] = { "bash", "-c", cs, NULL };
        execvp("bash", argv);
        _exit(127);
    }
    setpgid(pid, pid);
    close(pfd[1]);
    free(cs);
    *out_fd = (long)pfd[0];
    return (long)pid;
}

/* Spawn curl -sS -N -i --connect-timeout 30 -K - in its own process group.
   Writes stdin_fd, stdout_fd, stderr_fd into out pointers. Returns pid or -1. */
long ta_spawn_curl(long *out_in, long *out_out, long *out_err) {
    int pin[2], pout[2], perr[2];
    if (pipe(pin) != 0) return -1;
    if (pipe(pout) != 0) { close(pin[0]); close(pin[1]); return -1; }
    if (pipe(perr) != 0) { close(pin[0]); close(pin[1]); close(pout[0]); close(pout[1]); return -1; }
    pid_t pid = fork();
    if (pid < 0) {
        close(pin[0]); close(pin[1]); close(pout[0]); close(pout[1]); close(perr[0]); close(perr[1]);
        return -1;
    }
    if (pid == 0) {
        setpgid(0, 0);
        dup2(pin[0], STDIN_FILENO);
        dup2(pout[1], STDOUT_FILENO);
        dup2(perr[1], STDERR_FILENO);
        close(pin[0]); close(pin[1]);
        close(pout[0]); close(pout[1]);
        close(perr[0]); close(perr[1]);
        char *argv[] = { "curl", "-sS", "-N", "-i", "--connect-timeout", "30", "-K", "-", NULL };
        execvp("curl", argv);
        _exit(127);
    }
    setpgid(pid, pid);
    close(pin[0]);
    close(pout[1]);
    close(perr[1]);
    *out_in = (long)pin[1];
    *out_out = (long)pout[0];
    *out_err = (long)perr[0];
    return (long)pid;
}

/* Poll fd for timeout_ms and read up to cap bytes into buf.
   Returns >0 bytes read, 0 on EOF, -1 on timeout, -2 on EINTR/sigint. */
long ta_poll_read(long fd, char *buf, long cap, long timeout_ms) {
    struct pollfd pfd;
    pfd.fd = (int)fd;
    pfd.events = POLLIN;
    pfd.revents = 0;
    int pr = poll(&pfd, 1, (int)timeout_ms);
    if (pr < 0) {
        if (errno == EINTR) return -2;
        return 0;
    }
    if (pr == 0) return -1;
    ssize_t n = read((int)fd, buf, (size_t)cap);
    if (n < 0) {
        if (errno == EINTR) return -2;
        return 0;
    }
    return (long)n;
}

void ta_close_fd(long fd) {
    if (fd >= 0) close((int)fd);
}

long ta_waitpid(long pid) {
    if (pid <= 0) return 0;
    int status = 0;
    while (waitpid((pid_t)pid, &status, 0) < 0) {
        if (errno == EINTR) continue;
        return 1;
    }
    if (WIFEXITED(status)) return (long)WEXITSTATUS(status);
    if (WIFSIGNALED(status)) return (long)(128 + WTERMSIG(status));
    return 1;
}

long ta_getenv(const char *name, long nlen, char *buf, long cap) {
    char *s = ta_cstr(name, nlen);
    if (!s) return -1;
    const char *v = getenv(s);
    free(s);
    if (!v) return -1;
    long l = (long)strlen(v);
    if (l > cap) l = cap;
    memcpy(buf, v, (size_t)l);
    return l;
}

long ta_mktemp_0600(char *buf, long cap) {
    const char *tmp = getenv("TMPDIR");
    if (!tmp || !*tmp) tmp = "/tmp";
    int n = snprintf(buf, (size_t)cap, "%s/tinyagent-forth-XXXXXX", tmp);
    if (n <= 0 || n >= cap) return -1;
    int fd = mkstemp(buf);
    if (fd < 0) return -1;
    fchmod(fd, 0600);
    close(fd);
    return (long)strlen(buf);
}
