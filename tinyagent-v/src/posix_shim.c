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

int ta_isatty(int fd) { return isatty(fd) ? 1 : 0; }

int ta_term_save(void) {
    if (isatty(STDIN_FILENO) && tcgetattr(STDIN_FILENO, &g_saved_term) == 0) {
        g_term_saved = 1;
        return 1;
    }
    return 0;
}

void ta_term_restore(void) {
    if (g_term_saved) tcsetattr(STDIN_FILENO, TCSANOW, &g_saved_term);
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

int ta_term_cols(void) {
    struct winsize ws;
    if (isatty(STDOUT_FILENO) && ioctl(STDOUT_FILENO, TIOCGWINSZ, &ws) == 0 && ws.ws_col > 0)
        return (int)ws.ws_col;
    if (isatty(STDIN_FILENO) && ioctl(STDIN_FILENO, TIOCGWINSZ, &ws) == 0 && ws.ws_col > 0)
        return (int)ws.ws_col;
    const char *env = getenv("COLUMNS");
    if (env && *env) {
        long c = strtol(env, NULL, 10);
        if (c > 0) return (int)c;
    }
    return 80;
}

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

void ta_install_signals(void) {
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
}

int ta_sigint_flag(void) { return (int)g_sigint; }
void ta_sigint_clear(void) { g_sigint = 0; }
void ta_set_active_child(int pid) { g_active_child = (sig_atomic_t)pid; }

void ta_kill_pgrp(int pid, int grace_ms) {
    if (pid <= 0) return;
    kill(-(pid_t)pid, SIGTERM);
    int waited = 0, status = 0;
    while (waited < grace_ms) {
        pid_t r = waitpid((pid_t)pid, &status, WNOHANG);
        if (r == (pid_t)pid || (r < 0 && errno == ECHILD)) return;
        struct timespec ts = {0, 20000000L};
        nanosleep(&ts, NULL);
        waited += 20;
    }
    kill(-(pid_t)pid, SIGKILL);
    waitpid((pid_t)pid, &status, 0);
}

int ta_read_byte_timeout(int timeout_ms) {
    struct pollfd pfd = { .fd = STDIN_FILENO, .events = POLLIN, .revents = 0 };
    int pr = poll(&pfd, 1, timeout_ms);
    if (pr < 0) return (errno == EINTR) ? -3 : -1;
    if (pr == 0) return -2;
    unsigned char ch = 0;
    ssize_t n = read(STDIN_FILENO, &ch, 1);
    if (n == 1) return (int)ch;
    if (n < 0 && errno == EINTR) return -3;
    return -1;
}

int ta_write_fd(int fd, const unsigned char *buf, int len) {
    int off = 0;
    while (off < len) {
        ssize_t w = write(fd, buf + off, (size_t)(len - off));
        if (w < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        off += (int)w;
    }
    return off;
}

int64_t ta_now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    return (int64_t)ts.tv_sec * 1000LL + (int64_t)(ts.tv_nsec / 1000000L);
}

int ta_now_rfc3339(char *buf, int cap) {
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    struct tm tm;
    gmtime_r(&ts.tv_sec, &tm);
    return snprintf(buf, (size_t)cap, "%04d-%02d-%02dT%02d:%02d:%02d.%03dZ",
        tm.tm_year + 1900, tm.tm_mon + 1, tm.tm_mday,
        tm.tm_hour, tm.tm_min, tm.tm_sec, (int)(ts.tv_nsec / 1000000L));
}

int ta_today_iso(char *buf, int cap) {
    time_t now = time(NULL);
    struct tm tm;
    localtime_r(&now, &tm);
    return snprintf(buf, (size_t)cap, "%04d-%02d-%02d",
        tm.tm_year + 1900, tm.tm_mon + 1, tm.tm_mday);
}

void ta_random_bytes(unsigned char *buf, int len) {
#ifdef __APPLE__
    arc4random_buf(buf, (size_t)len);
#else
    int fd = open("/dev/urandom", O_RDONLY);
    if (fd >= 0) { ssize_t _r = read(fd, buf, (size_t)len); (void)_r; close(fd); }
#endif
}

int ta_mkdir_p_0700(const char *path) {
    char *s = strdup(path);
    if (!s) return -1;
    for (char *p = s + 1; *p; p++) {
        if (*p == '/') { *p = '\0'; mkdir(s, 0700); *p = '/'; }
    }
    int rc = mkdir(s, 0700);
    if (rc < 0 && errno == EEXIST) rc = 0;
    chmod(s, 0700);
    free(s);
    return rc;
}

int ta_write_file_mode(const char *path, const unsigned char *data, int len, int mode) {
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, (mode_t)mode);
    if (fd < 0) return -1;
    fchmod(fd, (mode_t)mode);
    int w = ta_write_fd(fd, data, len);
    close(fd);
    return (w == len) ? 0 : -1;
}

int ta_append_file_0600(const char *path, const unsigned char *data, int len) {
    int fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0600);
    if (fd < 0) return -1;
    fchmod(fd, 0600);
    int w = ta_write_fd(fd, data, len);
    close(fd);
    return (w == len) ? 0 : -1;
}

typedef struct { char *name; time_t mtime; long nsec; } DirEnt;
static int cmp_de(const void *a, const void *b) {
    const DirEnt *x = (const DirEnt *)a, *y = (const DirEnt *)b;
    if (y->mtime != x->mtime) return (y->mtime > x->mtime) ? 1 : -1;
    if (y->nsec != x->nsec) return (y->nsec > x->nsec) ? 1 : -1;
    return strcmp(y->name, x->name);
}

char *ta_list_jsonl_desc(const char *dir) {
    DIR *dp = opendir(dir);
    if (!dp) return strdup("");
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
    if (count == 0) { free(arr); return strdup(""); }
    qsort(arr, count, sizeof(DirEnt), cmp_de);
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
    return out;
}

int ta_mktemp_0600(char *buf, int cap) {
    const char *tmp = getenv("TMPDIR");
    if (!tmp || !*tmp) tmp = "/tmp";
    int n = snprintf(buf, (size_t)cap, "%s/tinyagent-v-XXXXXX", tmp);
    if (n <= 0 || n >= cap) return -1;
    int fd = mkstemp(buf);
    if (fd < 0) return -1;
    fchmod(fd, 0600);
    close(fd);
    return (int)strlen(buf);
}

int ta_spawn_bash(const char *cmd, int *out_fd) {
    int pfd[2];
    if (pipe(pfd) != 0) return -1;
    pid_t pid = fork();
    if (pid < 0) { close(pfd[0]); close(pfd[1]); return -1; }
    if (pid == 0) {
        setpgid(0, 0);
        int dn = open("/dev/null", O_RDONLY);
        if (dn >= 0) { dup2(dn, STDIN_FILENO); close(dn); }
        dup2(pfd[1], STDOUT_FILENO);
        dup2(pfd[1], STDERR_FILENO);
        close(pfd[0]); close(pfd[1]);
        char *argv[] = { "bash", "-c", (char *)cmd, NULL };
        execvp("bash", argv);
        _exit(127);
    }
    setpgid(pid, pid);
    close(pfd[1]);
    *out_fd = pfd[0];
    return (int)pid;
}

int ta_spawn_curl(int *out_in, int *out_out, int *out_err) {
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
        close(pin[0]); close(pin[1]); close(pout[0]); close(pout[1]); close(perr[0]); close(perr[1]);
        char *argv[] = { "curl", "-sS", "-N", "-i", "--connect-timeout", "30", "-K", "-", NULL };
        execvp("curl", argv);
        _exit(127);
    }
    setpgid(pid, pid);
    close(pin[0]); close(pout[1]); close(perr[1]);
    *out_in = pin[1];
    *out_out = pout[0];
    *out_err = perr[0];
    return (int)pid;
}

int ta_poll_read(int fd, unsigned char *buf, int cap, int timeout_ms) {
    struct pollfd pfd = { .fd = fd, .events = POLLIN, .revents = 0 };
    int pr = poll(&pfd, 1, timeout_ms);
    if (pr < 0) return (errno == EINTR) ? -2 : 0;
    if (pr == 0) return -1;
    ssize_t n = read(fd, buf, (size_t)cap);
    if (n < 0) return (errno == EINTR) ? -2 : 0;
    return (int)n;
}

void ta_close_fd(int fd) { if (fd >= 0) close(fd); }

int ta_waitpid(int pid) {
    if (pid <= 0) return 0;
    int status = 0;
    while (waitpid((pid_t)pid, &status, 0) < 0) {
        if (errno == EINTR) continue;
        return 1;
    }
    if (WIFEXITED(status)) return WEXITSTATUS(status);
    if (WIFSIGNALED(status)) return 128 + WTERMSIG(status);
    return 1;
}
