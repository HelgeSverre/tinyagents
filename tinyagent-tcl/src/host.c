#ifdef __APPLE__
#define _DARWIN_C_SOURCE
#else
#define _POSIX_C_SOURCE 200809L
#endif

#include <Tcl/tcl.h>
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

static int cmd_isatty(ClientData cd, Tcl_Interp *interp, int objc, Tcl_Obj *const objv[]) {
    (void)cd;
    int fd = 0;
    if (objc != 2 || Tcl_GetIntFromObj(interp, objv[1], &fd) != TCL_OK) return TCL_ERROR;
    Tcl_SetObjResult(interp, Tcl_NewBooleanObj(isatty(fd) ? 1 : 0));
    return TCL_OK;
}

static int cmd_term_save(ClientData cd, Tcl_Interp *interp, int objc, Tcl_Obj *const objv[]) {
    (void)cd; (void)objc; (void)objv;
    if (isatty(STDIN_FILENO) && tcgetattr(STDIN_FILENO, &g_saved_term) == 0) {
        g_term_saved = 1;
        Tcl_SetObjResult(interp, Tcl_NewBooleanObj(1));
    } else {
        Tcl_SetObjResult(interp, Tcl_NewBooleanObj(0));
    }
    return TCL_OK;
}

static int cmd_term_restore(ClientData cd, Tcl_Interp *interp, int objc, Tcl_Obj *const objv[]) {
    (void)cd; (void)interp; (void)objc; (void)objv;
    if (g_term_saved) tcsetattr(STDIN_FILENO, TCSANOW, &g_saved_term);
    return TCL_OK;
}

static int cmd_term_raw(ClientData cd, Tcl_Interp *interp, int objc, Tcl_Obj *const objv[]) {
    (void)cd; (void)interp; (void)objc; (void)objv;
    if (!g_term_saved) return TCL_OK;
    struct termios raw = g_saved_term;
    raw.c_iflag &= ~(unsigned long)(BRKINT | ICRNL | INPCK | ISTRIP | IXON);
    raw.c_oflag |= (unsigned long)(OPOST);
    raw.c_cflag |= (unsigned long)(CS8);
    raw.c_lflag &= ~(unsigned long)(ECHO | ICANON | IEXTEN | ISIG);
    raw.c_cc[VMIN] = 1;
    raw.c_cc[VTIME] = 0;
    tcsetattr(STDIN_FILENO, TCSANOW, &raw);
    return TCL_OK;
}

static int cmd_term_cooked_turn(ClientData cd, Tcl_Interp *interp, int objc, Tcl_Obj *const objv[]) {
    (void)cd; (void)interp; (void)objc; (void)objv;
    if (!g_term_saved) return TCL_OK;
    struct termios t = g_saved_term;
#ifdef ECHOCTL
    t.c_lflag &= ~(unsigned long)(ECHOCTL);
#endif
    tcsetattr(STDIN_FILENO, TCSANOW, &t);
    return TCL_OK;
}

static int cmd_term_cols(ClientData cd, Tcl_Interp *interp, int objc, Tcl_Obj *const objv[]) {
    (void)cd; (void)objc; (void)objv;
    struct winsize ws;
    if (isatty(STDOUT_FILENO) && ioctl(STDOUT_FILENO, TIOCGWINSZ, &ws) == 0 && ws.ws_col > 0) {
        Tcl_SetObjResult(interp, Tcl_NewIntObj(ws.ws_col));
        return TCL_OK;
    }
    if (isatty(STDIN_FILENO) && ioctl(STDIN_FILENO, TIOCGWINSZ, &ws) == 0 && ws.ws_col > 0) {
        Tcl_SetObjResult(interp, Tcl_NewIntObj(ws.ws_col));
        return TCL_OK;
    }
    const char *env = getenv("COLUMNS");
    if (env && *env) {
        long c = strtol(env, NULL, 10);
        if (c > 0) { Tcl_SetObjResult(interp, Tcl_NewIntObj((int)c)); return TCL_OK; }
    }
    Tcl_SetObjResult(interp, Tcl_NewIntObj(80));
    return TCL_OK;
}

static int cmd_install_signals(ClientData cd, Tcl_Interp *interp, int objc, Tcl_Obj *const objv[]) {
    (void)cd; (void)interp; (void)objc; (void)objv;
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
    return TCL_OK;
}

static int cmd_sigint_flag(ClientData cd, Tcl_Interp *interp, int objc, Tcl_Obj *const objv[]) {
    (void)cd; (void)objc; (void)objv;
    Tcl_SetObjResult(interp, Tcl_NewBooleanObj(g_sigint ? 1 : 0));
    return TCL_OK;
}

static int cmd_sigint_clear(ClientData cd, Tcl_Interp *interp, int objc, Tcl_Obj *const objv[]) {
    (void)cd; (void)interp; (void)objc; (void)objv;
    g_sigint = 0;
    return TCL_OK;
}

static int cmd_set_active_child(ClientData cd, Tcl_Interp *interp, int objc, Tcl_Obj *const objv[]) {
    (void)cd;
    int pid = 0;
    if (objc != 2 || Tcl_GetIntFromObj(interp, objv[1], &pid) != TCL_OK) return TCL_ERROR;
    g_active_child = (sig_atomic_t)pid;
    return TCL_OK;
}

static int cmd_kill_pgrp(ClientData cd, Tcl_Interp *interp, int objc, Tcl_Obj *const objv[]) {
    (void)cd;
    int pid = 0, grace_ms = 500;
    if (objc != 3 || Tcl_GetIntFromObj(interp, objv[1], &pid) != TCL_OK ||
        Tcl_GetIntFromObj(interp, objv[2], &grace_ms) != TCL_OK) return TCL_ERROR;
    if (pid <= 0) return TCL_OK;
    kill(-(pid_t)pid, SIGTERM);
    int waited = 0, status = 0;
    while (waited < grace_ms) {
        pid_t r = waitpid((pid_t)pid, &status, WNOHANG);
        if (r == (pid_t)pid || (r < 0 && errno == ECHILD)) return TCL_OK;
        struct timespec ts = {0, 20000000L};
        nanosleep(&ts, NULL);
        waited += 20;
    }
    kill(-(pid_t)pid, SIGKILL);
    waitpid((pid_t)pid, &status, 0);
    return TCL_OK;
}

static int cmd_read_byte_timeout(ClientData cd, Tcl_Interp *interp, int objc, Tcl_Obj *const objv[]) {
    (void)cd;
    int timeout_ms = -1;
    if (objc != 2 || Tcl_GetIntFromObj(interp, objv[1], &timeout_ms) != TCL_OK) return TCL_ERROR;
    struct pollfd pfd = { .fd = STDIN_FILENO, .events = POLLIN, .revents = 0 };
    int pr = poll(&pfd, 1, timeout_ms);
    if (pr < 0) { Tcl_SetObjResult(interp, Tcl_NewIntObj(errno == EINTR ? -3 : -1)); return TCL_OK; }
    if (pr == 0) { Tcl_SetObjResult(interp, Tcl_NewIntObj(-2)); return TCL_OK; }
    unsigned char ch = 0;
    ssize_t n = read(STDIN_FILENO, &ch, 1);
    if (n == 1) { Tcl_SetObjResult(interp, Tcl_NewIntObj((int)ch)); return TCL_OK; }
    if (n < 0 && errno == EINTR) { Tcl_SetObjResult(interp, Tcl_NewIntObj(-3)); return TCL_OK; }
    Tcl_SetObjResult(interp, Tcl_NewIntObj(-1));
    return TCL_OK;
}

static int cmd_write_fd(ClientData cd, Tcl_Interp *interp, int objc, Tcl_Obj *const objv[]) {
    (void)cd;
    int fd = 1, len = 0;
    if (objc != 3 || Tcl_GetIntFromObj(interp, objv[1], &fd) != TCL_OK) return TCL_ERROR;
    const unsigned char *bytes = Tcl_GetByteArrayFromObj(objv[2], &len);
    int off = 0;
    while (off < len) {
        ssize_t w = write(fd, bytes + off, (size_t)(len - off));
        if (w < 0) { if (errno == EINTR) continue; Tcl_SetObjResult(interp, Tcl_NewIntObj(-1)); return TCL_OK; }
        off += (int)w;
    }
    Tcl_SetObjResult(interp, Tcl_NewIntObj(off));
    return TCL_OK;
}

static int cmd_now_ms(ClientData cd, Tcl_Interp *interp, int objc, Tcl_Obj *const objv[]) {
    (void)cd; (void)objc; (void)objv;
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    Tcl_WideInt ms = (Tcl_WideInt)ts.tv_sec * 1000 + (Tcl_WideInt)(ts.tv_nsec / 1000000L);
    Tcl_SetObjResult(interp, Tcl_NewWideIntObj(ms));
    return TCL_OK;
}

static int cmd_now_rfc3339(ClientData cd, Tcl_Interp *interp, int objc, Tcl_Obj *const objv[]) {
    (void)cd; (void)objc; (void)objv;
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    struct tm tm;
    gmtime_r(&ts.tv_sec, &tm);
    char buf[64];
    int n = snprintf(buf, sizeof(buf), "%04d-%02d-%02dT%02d:%02d:%02d.%03dZ",
        tm.tm_year + 1900, tm.tm_mon + 1, tm.tm_mday,
        tm.tm_hour, tm.tm_min, tm.tm_sec, (int)(ts.tv_nsec / 1000000L));
    Tcl_SetObjResult(interp, Tcl_NewStringObj(buf, n));
    return TCL_OK;
}

static int cmd_today_iso(ClientData cd, Tcl_Interp *interp, int objc, Tcl_Obj *const objv[]) {
    (void)cd; (void)objc; (void)objv;
    time_t now = time(NULL);
    struct tm tm;
    localtime_r(&now, &tm);
    char buf[32];
    int n = snprintf(buf, sizeof(buf), "%04d-%02d-%02d",
        tm.tm_year + 1900, tm.tm_mon + 1, tm.tm_mday);
    Tcl_SetObjResult(interp, Tcl_NewStringObj(buf, n));
    return TCL_OK;
}

static int cmd_random_bytes(ClientData cd, Tcl_Interp *interp, int objc, Tcl_Obj *const objv[]) {
    (void)cd;
    int n = 0;
    if (objc != 2 || Tcl_GetIntFromObj(interp, objv[1], &n) != TCL_OK) return TCL_ERROR;
    if (n <= 0) { Tcl_SetObjResult(interp, Tcl_NewByteArrayObj(NULL, 0)); return TCL_OK; }
    unsigned char *buf = (unsigned char *)malloc((size_t)n);
#ifdef __APPLE__
    arc4random_buf(buf, (size_t)n);
#else
    int fd = open("/dev/urandom", O_RDONLY);
    if (fd >= 0) { ssize_t _r = read(fd, buf, (size_t)n); (void)_r; close(fd); }
#endif
    Tcl_SetObjResult(interp, Tcl_NewByteArrayObj(buf, n));
    free(buf);
    return TCL_OK;
}

static int cmd_mkdir_p_0700(ClientData cd, Tcl_Interp *interp, int objc, Tcl_Obj *const objv[]) {
    (void)cd;
    if (objc != 2) return TCL_ERROR;
    char *s = strdup(Tcl_GetString(objv[1]));
    for (char *p = s + 1; *p; p++) {
        if (*p == '/') { *p = '\0'; mkdir(s, 0700); *p = '/'; }
    }
    int rc = mkdir(s, 0700);
    if (rc < 0 && errno == EEXIST) rc = 0;
    chmod(s, 0700);
    free(s);
    Tcl_SetObjResult(interp, Tcl_NewBooleanObj(rc == 0));
    return TCL_OK;
}

static int cmd_write_file_mode(ClientData cd, Tcl_Interp *interp, int objc, Tcl_Obj *const objv[]) {
    (void)cd;
    int mode = 0644, len = 0;
    if (objc != 4 || Tcl_GetIntFromObj(interp, objv[3], &mode) != TCL_OK) return TCL_ERROR;
    const char *path = Tcl_GetString(objv[1]);
    const unsigned char *bytes = Tcl_GetByteArrayFromObj(objv[2], &len);
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, (mode_t)mode);
    if (fd < 0) { Tcl_SetObjResult(interp, Tcl_NewBooleanObj(0)); return TCL_OK; }
    fchmod(fd, (mode_t)mode);
    int off = 0;
    while (off < len) {
        ssize_t w = write(fd, bytes + off, (size_t)(len - off));
        if (w < 0) { if (errno == EINTR) continue; close(fd); Tcl_SetObjResult(interp, Tcl_NewBooleanObj(0)); return TCL_OK; }
        off += (int)w;
    }
    close(fd);
    Tcl_SetObjResult(interp, Tcl_NewBooleanObj(1));
    return TCL_OK;
}

static int cmd_append_file_0600(ClientData cd, Tcl_Interp *interp, int objc, Tcl_Obj *const objv[]) {
    (void)cd;
    int len = 0;
    if (objc != 3) return TCL_ERROR;
    const char *path = Tcl_GetString(objv[1]);
    const unsigned char *bytes = Tcl_GetByteArrayFromObj(objv[2], &len);
    int fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0600);
    if (fd < 0) { Tcl_SetObjResult(interp, Tcl_NewBooleanObj(0)); return TCL_OK; }
    fchmod(fd, 0600);
    int off = 0;
    while (off < len) {
        ssize_t w = write(fd, bytes + off, (size_t)(len - off));
        if (w < 0) { if (errno == EINTR) continue; close(fd); Tcl_SetObjResult(interp, Tcl_NewBooleanObj(0)); return TCL_OK; }
        off += (int)w;
    }
    close(fd);
    Tcl_SetObjResult(interp, Tcl_NewBooleanObj(1));
    return TCL_OK;
}

static int cmd_read_file_bytes(ClientData cd, Tcl_Interp *interp, int objc, Tcl_Obj *const objv[]) {
    (void)cd;
    if (objc != 2) return TCL_ERROR;
    int fd = open(Tcl_GetString(objv[1]), O_RDONLY);
    if (fd < 0) {
        Tcl_Obj *fail[2] = { Tcl_NewBooleanObj(0), Tcl_NewByteArrayObj(NULL, 0) };
        Tcl_SetObjResult(interp, Tcl_NewListObj(2, fail));
        return TCL_OK;
    }
    size_t cap = 4096, sz = 0;
    unsigned char *buf = (unsigned char *)malloc(cap);
    for (;;) {
        if (sz + 4096 > cap) { cap *= 2; buf = (unsigned char *)realloc(buf, cap); }
        ssize_t n = read(fd, buf + sz, cap - sz);
        if (n < 0) {
            if (errno == EINTR) continue;
            close(fd); free(buf);
            Tcl_Obj *fail[2] = { Tcl_NewBooleanObj(0), Tcl_NewByteArrayObj(NULL, 0) };
            Tcl_SetObjResult(interp, Tcl_NewListObj(2, fail));
            return TCL_OK;
        }
        if (n == 0) break;
        sz += (size_t)n;
    }
    close(fd);
    Tcl_Obj *pair[2] = { Tcl_NewBooleanObj(1), Tcl_NewByteArrayObj(buf, (int)sz) };
    free(buf);
    Tcl_SetObjResult(interp, Tcl_NewListObj(2, pair));
    return TCL_OK;
}

typedef struct { char *name; time_t mtime; long nsec; } DirEnt;
static int cmp_de(const void *a, const void *b) {
    const DirEnt *x = (const DirEnt *)a, *y = (const DirEnt *)b;
    if (y->mtime != x->mtime) return (y->mtime > x->mtime) ? 1 : -1;
    if (y->nsec != x->nsec) return (y->nsec > x->nsec) ? 1 : -1;
    return strcmp(y->name, x->name);
}

static int cmd_list_jsonl_desc(ClientData cd, Tcl_Interp *interp, int objc, Tcl_Obj *const objv[]) {
    (void)cd;
    if (objc != 2) return TCL_ERROR;
    const char *dir = Tcl_GetString(objv[1]);
    Tcl_Obj *res = Tcl_NewListObj(0, NULL);
    DIR *dp = opendir(dir);
    if (!dp) { Tcl_SetObjResult(interp, res); return TCL_OK; }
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
            Tcl_ListObjAppendElement(interp, res, Tcl_NewStringObj(arr[i].name, -1));
            free(arr[i].name);
        }
        free(arr);
    }
    Tcl_SetObjResult(interp, res);
    return TCL_OK;
}

static int cmd_mktemp_0600(ClientData cd, Tcl_Interp *interp, int objc, Tcl_Obj *const objv[]) {
    (void)cd; (void)objc; (void)objv;
    const char *tmp = getenv("TMPDIR");
    if (!tmp || !*tmp) tmp = "/tmp";
    char buf[512];
    snprintf(buf, sizeof(buf), "%s/tinyagent-tcl-XXXXXX", tmp);
    int fd = mkstemp(buf);
    if (fd < 0) { Tcl_SetObjResult(interp, Tcl_NewStringObj("", 0)); return TCL_OK; }
    fchmod(fd, 0600);
    close(fd);
    Tcl_SetObjResult(interp, Tcl_NewStringObj(buf, -1));
    return TCL_OK;
}

static int cmd_spawn_bash(ClientData cd, Tcl_Interp *interp, int objc, Tcl_Obj *const objv[]) {
    (void)cd;
    if (objc != 2) return TCL_ERROR;
    const char *cmd = Tcl_GetString(objv[1]);
    int pfd[2];
    if (pipe(pfd) != 0) { Tcl_SetObjResult(interp, Tcl_NewListObj(0, NULL)); return TCL_OK; }
    pid_t pid = fork();
    if (pid < 0) { close(pfd[0]); close(pfd[1]); Tcl_SetObjResult(interp, Tcl_NewListObj(0, NULL)); return TCL_OK; }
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
    Tcl_Obj *pair[2] = { Tcl_NewIntObj((int)pid), Tcl_NewIntObj(pfd[0]) };
    Tcl_SetObjResult(interp, Tcl_NewListObj(2, pair));
    return TCL_OK;
}

static int cmd_spawn_curl(ClientData cd, Tcl_Interp *interp, int objc, Tcl_Obj *const objv[]) {
    (void)cd; (void)objc; (void)objv;
    int pin[2], pout[2], perr[2];
    if (pipe(pin) != 0) { Tcl_SetObjResult(interp, Tcl_NewListObj(0, NULL)); return TCL_OK; }
    if (pipe(pout) != 0) { close(pin[0]); close(pin[1]); Tcl_SetObjResult(interp, Tcl_NewListObj(0, NULL)); return TCL_OK; }
    if (pipe(perr) != 0) { close(pin[0]); close(pin[1]); close(pout[0]); close(pout[1]); Tcl_SetObjResult(interp, Tcl_NewListObj(0, NULL)); return TCL_OK; }
    pid_t pid = fork();
    if (pid < 0) {
        close(pin[0]); close(pin[1]); close(pout[0]); close(pout[1]); close(perr[0]); close(perr[1]);
        Tcl_SetObjResult(interp, Tcl_NewListObj(0, NULL)); return TCL_OK;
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
    Tcl_Obj *res[4] = {
        Tcl_NewIntObj((int)pid), Tcl_NewIntObj(pin[1]),
        Tcl_NewIntObj(pout[0]), Tcl_NewIntObj(perr[0])
    };
    Tcl_SetObjResult(interp, Tcl_NewListObj(4, res));
    return TCL_OK;
}

/* Returns [status data] where status is "data" | "eof" | "timeout" | "eintr" */
static int cmd_poll_read(ClientData cd, Tcl_Interp *interp, int objc, Tcl_Obj *const objv[]) {
    (void)cd;
    int fd = 0, timeout_ms = 50;
    if (objc != 3 || Tcl_GetIntFromObj(interp, objv[1], &fd) != TCL_OK ||
        Tcl_GetIntFromObj(interp, objv[2], &timeout_ms) != TCL_OK) return TCL_ERROR;
    struct pollfd pfd = { .fd = fd, .events = POLLIN, .revents = 0 };
    int pr = poll(&pfd, 1, timeout_ms);
    if (pr < 0) {
        Tcl_Obj *r[2] = { Tcl_NewStringObj(errno == EINTR ? "eintr" : "eof", -1), Tcl_NewByteArrayObj(NULL, 0) };
        Tcl_SetObjResult(interp, Tcl_NewListObj(2, r)); return TCL_OK;
    }
    if (pr == 0) {
        Tcl_Obj *r[2] = { Tcl_NewStringObj("timeout", -1), Tcl_NewByteArrayObj(NULL, 0) };
        Tcl_SetObjResult(interp, Tcl_NewListObj(2, r)); return TCL_OK;
    }
    unsigned char buf[4096];
    ssize_t n = read(fd, buf, sizeof(buf));
    if (n < 0) {
        Tcl_Obj *r[2] = { Tcl_NewStringObj(errno == EINTR ? "eintr" : "eof", -1), Tcl_NewByteArrayObj(NULL, 0) };
        Tcl_SetObjResult(interp, Tcl_NewListObj(2, r)); return TCL_OK;
    }
    if (n == 0) {
        Tcl_Obj *r[2] = { Tcl_NewStringObj("eof", -1), Tcl_NewByteArrayObj(NULL, 0) };
        Tcl_SetObjResult(interp, Tcl_NewListObj(2, r)); return TCL_OK;
    }
    Tcl_Obj *r[2] = { Tcl_NewStringObj("data", -1), Tcl_NewByteArrayObj(buf, (int)n) };
    Tcl_SetObjResult(interp, Tcl_NewListObj(2, r));
    return TCL_OK;
}

static int cmd_close_fd(ClientData cd, Tcl_Interp *interp, int objc, Tcl_Obj *const objv[]) {
    (void)cd;
    int fd = -1;
    if (objc != 2 || Tcl_GetIntFromObj(interp, objv[1], &fd) != TCL_OK) return TCL_ERROR;
    if (fd >= 0) close(fd);
    return TCL_OK;
}

static int cmd_waitpid(ClientData cd, Tcl_Interp *interp, int objc, Tcl_Obj *const objv[]) {
    (void)cd;
    int pid = 0;
    if (objc != 2 || Tcl_GetIntFromObj(interp, objv[1], &pid) != TCL_OK) return TCL_ERROR;
    if (pid <= 0) { Tcl_SetObjResult(interp, Tcl_NewIntObj(0)); return TCL_OK; }
    int status = 0;
    while (waitpid((pid_t)pid, &status, 0) < 0) {
        if (errno == EINTR) continue;
        Tcl_SetObjResult(interp, Tcl_NewIntObj(1)); return TCL_OK;
    }
    int code = WIFEXITED(status) ? WEXITSTATUS(status) : (WIFSIGNALED(status) ? 128 + WTERMSIG(status) : 1);
    Tcl_SetObjResult(interp, Tcl_NewIntObj(code));
    return TCL_OK;
}

static int cmd_exit(ClientData cd, Tcl_Interp *interp, int objc, Tcl_Obj *const objv[]) {
    (void)cd;
    int code = 0;
    if (objc >= 2) Tcl_GetIntFromObj(interp, objv[1], &code);
    if (g_term_saved) tcsetattr(STDIN_FILENO, TCSANOW, &g_saved_term);
    exit(code);
}

int main(int argc, char **argv) {
    Tcl_FindExecutable(argv[0]);
    Tcl_Interp *interp = Tcl_CreateInterp();
    if (Tcl_Init(interp) != TCL_OK) {
        fprintf(stderr, "Tcl_Init failed: %s\n", Tcl_GetStringResult(interp));
        return 1;
    }

    Tcl_CreateObjCommand(interp, "::ta::isatty", cmd_isatty, NULL, NULL);
    Tcl_CreateObjCommand(interp, "::ta::term_save", cmd_term_save, NULL, NULL);
    Tcl_CreateObjCommand(interp, "::ta::term_restore", cmd_term_restore, NULL, NULL);
    Tcl_CreateObjCommand(interp, "::ta::term_raw", cmd_term_raw, NULL, NULL);
    Tcl_CreateObjCommand(interp, "::ta::term_cooked_turn", cmd_term_cooked_turn, NULL, NULL);
    Tcl_CreateObjCommand(interp, "::ta::term_cols", cmd_term_cols, NULL, NULL);
    Tcl_CreateObjCommand(interp, "::ta::install_signals", cmd_install_signals, NULL, NULL);
    Tcl_CreateObjCommand(interp, "::ta::sigint_flag", cmd_sigint_flag, NULL, NULL);
    Tcl_CreateObjCommand(interp, "::ta::sigint_clear", cmd_sigint_clear, NULL, NULL);
    Tcl_CreateObjCommand(interp, "::ta::set_active_child", cmd_set_active_child, NULL, NULL);
    Tcl_CreateObjCommand(interp, "::ta::kill_pgrp", cmd_kill_pgrp, NULL, NULL);
    Tcl_CreateObjCommand(interp, "::ta::read_byte_timeout", cmd_read_byte_timeout, NULL, NULL);
    Tcl_CreateObjCommand(interp, "::ta::write_fd", cmd_write_fd, NULL, NULL);
    Tcl_CreateObjCommand(interp, "::ta::now_ms", cmd_now_ms, NULL, NULL);
    Tcl_CreateObjCommand(interp, "::ta::now_rfc3339", cmd_now_rfc3339, NULL, NULL);
    Tcl_CreateObjCommand(interp, "::ta::today_iso", cmd_today_iso, NULL, NULL);
    Tcl_CreateObjCommand(interp, "::ta::random_bytes", cmd_random_bytes, NULL, NULL);
    Tcl_CreateObjCommand(interp, "::ta::mkdir_p_0700", cmd_mkdir_p_0700, NULL, NULL);
    Tcl_CreateObjCommand(interp, "::ta::write_file_mode", cmd_write_file_mode, NULL, NULL);
    Tcl_CreateObjCommand(interp, "::ta::append_file_0600", cmd_append_file_0600, NULL, NULL);
    Tcl_CreateObjCommand(interp, "::ta::read_file_bytes", cmd_read_file_bytes, NULL, NULL);
    Tcl_CreateObjCommand(interp, "::ta::list_jsonl_desc", cmd_list_jsonl_desc, NULL, NULL);
    Tcl_CreateObjCommand(interp, "::ta::mktemp_0600", cmd_mktemp_0600, NULL, NULL);
    Tcl_CreateObjCommand(interp, "::ta::spawn_bash", cmd_spawn_bash, NULL, NULL);
    Tcl_CreateObjCommand(interp, "::ta::spawn_curl", cmd_spawn_curl, NULL, NULL);
    Tcl_CreateObjCommand(interp, "::ta::poll_read", cmd_poll_read, NULL, NULL);
    Tcl_CreateObjCommand(interp, "::ta::close_fd", cmd_close_fd, NULL, NULL);
    Tcl_CreateObjCommand(interp, "::ta::waitpid", cmd_waitpid, NULL, NULL);
    Tcl_CreateObjCommand(interp, "::ta::exit", cmd_exit, NULL, NULL);

    /* Expose argv as ::argv */
    Tcl_Obj *argvList = Tcl_NewListObj(0, NULL);
    for (int i = 1; i < argc; i++) {
        Tcl_ListObjAppendElement(interp, argvList, Tcl_NewStringObj(argv[i], -1));
    }
    Tcl_SetVar2Ex(interp, "argv", NULL, argvList, TCL_GLOBAL_ONLY);
    Tcl_SetVar2Ex(interp, "argc", NULL, Tcl_NewIntObj(argc - 1), TCL_GLOBAL_ONLY);

    int rc = Tcl_EvalEx(interp, (const char *)ta_tcl_bundle, (int)ta_tcl_bundle_len, TCL_EVAL_GLOBAL);
    if (rc != TCL_OK) {
        const char *ei = Tcl_GetVar(interp, "errorInfo", TCL_GLOBAL_ONLY);
        fprintf(stderr, "tcl error: %s\n", ei ? ei : Tcl_GetStringResult(interp));
        if (g_term_saved) tcsetattr(STDIN_FILENO, TCSANOW, &g_saved_term);
        Tcl_DeleteInterp(interp);
        return 1;
    }
    if (g_term_saved) tcsetattr(STDIN_FILENO, TCSANOW, &g_saved_term);
    Tcl_DeleteInterp(interp);
    return 0;
}
