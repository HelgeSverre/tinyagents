#ifdef __APPLE__
#define _DARWIN_C_SOURCE
#else
#define _POSIX_C_SOURCE 200809L
#endif

#include <lua.h>
#include <lauxlib.h>
#include <lualib.h>

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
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

static int l_isatty(lua_State *L) {
    int fd = (int)luaL_checkinteger(L, 1);
    lua_pushboolean(L, isatty(fd) ? 1 : 0);
    return 1;
}

static int l_term_save(lua_State *L) {
    if (isatty(STDIN_FILENO) && tcgetattr(STDIN_FILENO, &g_saved_term) == 0) {
        g_term_saved = 1;
        lua_pushboolean(L, 1);
    } else {
        lua_pushboolean(L, 0);
    }
    return 1;
}

static int l_term_restore(lua_State *L) {
    (void)L;
    if (g_term_saved) tcsetattr(STDIN_FILENO, TCSANOW, &g_saved_term);
    return 0;
}

static int l_term_raw(lua_State *L) {
    (void)L;
    if (!g_term_saved) return 0;
    struct termios raw = g_saved_term;
    raw.c_iflag &= ~(unsigned long)(BRKINT | ICRNL | INPCK | ISTRIP | IXON);
    raw.c_oflag |= (unsigned long)(OPOST);
    raw.c_cflag |= (unsigned long)(CS8);
    raw.c_lflag &= ~(unsigned long)(ECHO | ICANON | IEXTEN | ISIG);
    raw.c_cc[VMIN] = 1;
    raw.c_cc[VTIME] = 0;
    tcsetattr(STDIN_FILENO, TCSANOW, &raw);
    return 0;
}

static int l_term_cooked_turn(lua_State *L) {
    (void)L;
    if (!g_term_saved) return 0;
    struct termios t = g_saved_term;
#ifdef ECHOCTL
    t.c_lflag &= ~(unsigned long)(ECHOCTL);
#endif
    tcsetattr(STDIN_FILENO, TCSANOW, &t);
    return 0;
}

static int l_term_cols(lua_State *L) {
    struct winsize ws;
    if (isatty(STDOUT_FILENO) && ioctl(STDOUT_FILENO, TIOCGWINSZ, &ws) == 0 && ws.ws_col > 0) {
        lua_pushinteger(L, ws.ws_col);
        return 1;
    }
    if (isatty(STDIN_FILENO) && ioctl(STDIN_FILENO, TIOCGWINSZ, &ws) == 0 && ws.ws_col > 0) {
        lua_pushinteger(L, ws.ws_col);
        return 1;
    }
    const char *env = getenv("COLUMNS");
    if (env && *env) {
        long c = strtol(env, NULL, 10);
        if (c > 0) {
            lua_pushinteger(L, (lua_Integer)c);
            return 1;
        }
    }
    lua_pushinteger(L, 80);
    return 1;
}

static int l_install_signals(lua_State *L) {
    struct sigaction sa, old_sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = on_sigint;
    sigemptyset(&sa.sa_mask);
    sa.sa_flags = 0;
    int was_ignored = 0;
    if (sigaction(SIGINT, &sa, &old_sa) == 0 && old_sa.sa_handler == SIG_IGN) {
        was_ignored = 1;
    }

    struct sigaction st;
    memset(&st, 0, sizeof(st));
    st.sa_handler = on_sigterm;
    sigemptyset(&st.sa_mask);
    sigaction(SIGTERM, &st, NULL);
    sigaction(SIGHUP, &st, NULL);
    signal(SIGPIPE, SIG_IGN);

    lua_pushboolean(L, was_ignored);
    return 1;
}

static int l_sigint_flag(lua_State *L) {
    lua_pushboolean(L, g_sigint ? 1 : 0);
    return 1;
}

static int l_sigint_clear(lua_State *L) {
    (void)L;
    g_sigint = 0;
    return 0;
}

static int l_set_active_child(lua_State *L) {
    int pid = (int)luaL_checkinteger(L, 1);
    g_active_child = (sig_atomic_t)pid;
    return 0;
}

static int l_kill_pgrp(lua_State *L) {
    int pid = (int)luaL_checkinteger(L, 1);
    int grace_ms = (int)luaL_optinteger(L, 2, 500);
    if (pid <= 0) return 0;
    kill(-(pid_t)pid, SIGTERM);
    int waited = 0, status = 0;
    while (waited < grace_ms) {
        pid_t r = waitpid((pid_t)pid, &status, WNOHANG);
        if (r == (pid_t)pid || (r < 0 && errno == ECHILD)) return 0;
        struct timespec ts = {0, 20000000L};
        nanosleep(&ts, NULL);
        waited += 20;
    }
    kill(-(pid_t)pid, SIGKILL);
    waitpid((pid_t)pid, &status, 0);
    return 0;
}

static int l_read_byte_timeout(lua_State *L) {
    int timeout_ms = (int)luaL_checkinteger(L, 1);
    struct pollfd pfd = { .fd = STDIN_FILENO, .events = POLLIN, .revents = 0 };
    int pr = poll(&pfd, 1, timeout_ms);
    if (pr < 0) {
        lua_pushinteger(L, errno == EINTR ? -3 : -1);
        return 1;
    }
    if (pr == 0) {
        lua_pushinteger(L, -2);
        return 1;
    }
    unsigned char ch = 0;
    ssize_t n = read(STDIN_FILENO, &ch, 1);
    if (n == 1) {
        lua_pushinteger(L, (lua_Integer)ch);
        return 1;
    }
    if (n < 0 && errno == EINTR) {
        lua_pushinteger(L, -3);
        return 1;
    }
    lua_pushinteger(L, -1);
    return 1;
}

static int l_write_fd(lua_State *L) {
    int fd = (int)luaL_checkinteger(L, 1);
    size_t len = 0;
    const char *bytes = luaL_checklstring(L, 2, &len);
    size_t off = 0;
    while (off < len) {
        ssize_t w = write(fd, bytes + off, len - off);
        if (w < 0) {
            if (errno == EINTR) continue;
            lua_pushinteger(L, -1);
            return 1;
        }
        off += (size_t)w;
    }
    lua_pushinteger(L, (lua_Integer)off);
    return 1;
}

static int l_now_ms(lua_State *L) {
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    lua_Integer ms = (lua_Integer)ts.tv_sec * 1000 + (lua_Integer)(ts.tv_nsec / 1000000L);
    lua_pushinteger(L, ms);
    return 1;
}

static int l_now_rfc3339(lua_State *L) {
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    struct tm tm;
    gmtime_r(&ts.tv_sec, &tm);
    char buf[64];
    int n = snprintf(buf, sizeof(buf), "%04d-%02d-%02dT%02d:%02d:%02d.%03dZ",
        tm.tm_year + 1900, tm.tm_mon + 1, tm.tm_mday,
        tm.tm_hour, tm.tm_min, tm.tm_sec, (int)(ts.tv_nsec / 1000000L));
    lua_pushlstring(L, buf, (size_t)n);
    return 1;
}

static int l_today_iso(lua_State *L) {
    time_t now = time(NULL);
    struct tm tm;
    localtime_r(&now, &tm);
    char buf[32];
    int n = snprintf(buf, sizeof(buf), "%04d-%02d-%02d",
        tm.tm_year + 1900, tm.tm_mon + 1, tm.tm_mday);
    lua_pushlstring(L, buf, (size_t)n);
    return 1;
}

static int l_random_bytes(lua_State *L) {
    lua_Integer n = luaL_checkinteger(L, 1);
    if (n <= 0) {
        lua_pushliteral(L, "");
        return 1;
    }
    unsigned char *buf = (unsigned char *)malloc((size_t)n);
    if (!buf) return luaL_error(L, "out of memory");
#ifdef __APPLE__
    arc4random_buf(buf, (size_t)n);
#else
    int fd = open("/dev/urandom", O_RDONLY);
    if (fd >= 0) {
        ssize_t r = read(fd, buf, (size_t)n);
        (void)r;
        close(fd);
    }
#endif
    lua_pushlstring(L, (const char *)buf, (size_t)n);
    free(buf);
    return 1;
}

static int l_getcwd(lua_State *L) {
    char buf[PATH_MAX];
    if (getcwd(buf, sizeof(buf))) {
        lua_pushstring(L, buf);
    } else {
        lua_pushliteral(L, ".");
    }
    return 1;
}

static int l_chdir(lua_State *L) {
    const char *path = luaL_checkstring(L, 1);
    lua_pushboolean(L, chdir(path) == 0);
    return 1;
}

static int l_mkdir_p(lua_State *L) {
    const char *path = luaL_checkstring(L, 1);
    int mode = (int)luaL_optinteger(L, 2, 0755);
    char *s = strdup(path);
    if (!s) return luaL_error(L, "out of memory");
    for (char *p = s + 1; *p; p++) {
        if (*p == '/') {
            *p = '\0';
            mkdir(s, (mode_t)mode);
            *p = '/';
        }
    }
    int rc = mkdir(s, (mode_t)mode);
    if (rc < 0 && errno == EEXIST) rc = 0;
    if (mode == 0700) chmod(s, 0700);
    free(s);
    lua_pushboolean(L, rc == 0);
    return 1;
}

static int l_write_file_mode(lua_State *L) {
    const char *path = luaL_checkstring(L, 1);
    size_t len = 0;
    const char *bytes = luaL_checklstring(L, 2, &len);
    int mode = (int)luaL_optinteger(L, 3, 0644);
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, (mode_t)mode);
    if (fd < 0) {
        lua_pushboolean(L, 0);
        lua_pushstring(L, strerror(errno));
        return 2;
    }
    if (mode == 0600) fchmod(fd, 0600);
    size_t off = 0;
    while (off < len) {
        ssize_t w = write(fd, bytes + off, len - off);
        if (w < 0) {
            if (errno == EINTR) continue;
            int e = errno;
            close(fd);
            lua_pushboolean(L, 0);
            lua_pushstring(L, strerror(e));
            return 2;
        }
        off += (size_t)w;
    }
    close(fd);
    lua_pushboolean(L, 1);
    return 1;
}

static int l_append_file_0600(lua_State *L) {
    const char *path = luaL_checkstring(L, 1);
    size_t len = 0;
    const char *bytes = luaL_checklstring(L, 2, &len);
    int fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0600);
    if (fd < 0) {
        lua_pushboolean(L, 0);
        lua_pushstring(L, strerror(errno));
        return 2;
    }
    fchmod(fd, 0600);
    size_t off = 0;
    while (off < len) {
        ssize_t w = write(fd, bytes + off, len - off);
        if (w < 0) {
            if (errno == EINTR) continue;
            int e = errno;
            close(fd);
            lua_pushboolean(L, 0);
            lua_pushstring(L, strerror(e));
            return 2;
        }
        off += (size_t)w;
    }
    close(fd);
    lua_pushboolean(L, 1);
    return 1;
}

static int l_read_file_bytes(lua_State *L) {
    const char *path = luaL_checkstring(L, 1);
    int fd = open(path, O_RDONLY);
    if (fd < 0) {
        lua_pushnil(L);
        lua_pushstring(L, strerror(errno));
        return 2;
    }
    struct stat st;
    if (fstat(fd, &st) == 0 && S_ISDIR(st.st_mode)) {
        close(fd);
        lua_pushnil(L);
        lua_pushliteral(L, "Is a directory");
        return 2;
    }
    size_t cap = 4096, sz = 0;
    char *buf = (char *)malloc(cap);
    if (!buf) {
        close(fd);
        return luaL_error(L, "out of memory");
    }
    for (;;) {
        if (sz + 4096 > cap) {
            cap *= 2;
            char *nb = (char *)realloc(buf, cap);
            if (!nb) {
                free(buf);
                close(fd);
                return luaL_error(L, "out of memory");
            }
            buf = nb;
        }
        ssize_t n = read(fd, buf + sz, cap - sz);
        if (n < 0) {
            if (errno == EINTR) continue;
            int e = errno;
            close(fd);
            free(buf);
            lua_pushnil(L);
            lua_pushstring(L, strerror(e));
            return 2;
        }
        if (n == 0) break;
        sz += (size_t)n;
    }
    close(fd);
    lua_pushlstring(L, buf, sz);
    free(buf);
    return 1;
}

static int l_file_exists(lua_State *L) {
    const char *path = luaL_checkstring(L, 1);
    struct stat st;
    lua_pushboolean(L, stat(path, &st) == 0);
    return 1;
}

static int l_is_dir(lua_State *L) {
    const char *path = luaL_checkstring(L, 1);
    struct stat st;
    lua_pushboolean(L, stat(path, &st) == 0 && S_ISDIR(st.st_mode));
    return 1;
}

static int l_list_dir(lua_State *L) {
    const char *dir = luaL_checkstring(L, 1);
    lua_newtable(L);
    DIR *dp = opendir(dir);
    if (!dp) return 1;
    struct dirent *de;
    lua_Integer i = 1;
    while ((de = readdir(dp)) != NULL) {
        if (strcmp(de->d_name, ".") == 0 || strcmp(de->d_name, "..") == 0) continue;
        lua_pushstring(L, de->d_name);
        lua_rawseti(L, -2, i++);
    }
    closedir(dp);
    return 1;
}

typedef struct { char *name; time_t mtime; long nsec; } DirEnt;
static int cmp_de(const void *a, const void *b) {
    const DirEnt *x = (const DirEnt *)a, *y = (const DirEnt *)b;
    if (y->mtime != x->mtime) return (y->mtime > x->mtime) ? 1 : -1;
    if (y->nsec != x->nsec) return (y->nsec > x->nsec) ? 1 : -1;
    return strcmp(y->name, x->name);
}

static int l_list_jsonl_desc(lua_State *L) {
    const char *dir = luaL_checkstring(L, 1);
    lua_newtable(L);
    DIR *dp = opendir(dir);
    if (!dp) return 1;
    DirEnt *arr = NULL;
    size_t count = 0, cap = 0;
    struct dirent *de;
    while ((de = readdir(dp)) != NULL) {
        size_t nl = strlen(de->d_name);
        if (nl < 7 || strcmp(de->d_name + nl - 6, ".jsonl") != 0) continue;
        char full[PATH_MAX];
        snprintf(full, sizeof(full), "%s/%s", dir, de->d_name);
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
    if (count > 0) {
        qsort(arr, count, sizeof(DirEnt), cmp_de);
        for (size_t i = 0; i < count; i++) {
            lua_pushstring(L, arr[i].name);
            lua_rawseti(L, -2, (lua_Integer)(i + 1));
            free(arr[i].name);
        }
        free(arr);
    }
    return 1;
}

static int l_rename(lua_State *L) {
    const char *src = luaL_checkstring(L, 1);
    const char *dst = luaL_checkstring(L, 2);
    if (rename(src, dst) == 0) {
        lua_pushboolean(L, 1);
        return 1;
    }
    lua_pushboolean(L, 0);
    lua_pushstring(L, strerror(errno));
    return 2;
}

static int l_remove(lua_State *L) {
    const char *path = luaL_checkstring(L, 1);
    lua_pushboolean(L, unlink(path) == 0);
    return 1;
}

static int l_mktemp_0600(lua_State *L) {
    const char *tmp = getenv("TMPDIR");
    if (!tmp || !*tmp) tmp = "/tmp";
    char buf[512];
    snprintf(buf, sizeof(buf), "%s/tinyagent-lua-XXXXXX", tmp);
    int fd = mkstemp(buf);
    if (fd < 0) {
        lua_pushnil(L);
        return 1;
    }
    fchmod(fd, 0600);
    close(fd);
    lua_pushstring(L, buf);
    return 1;
}

static int l_spawn_bash(lua_State *L) {
    const char *cmd = luaL_checkstring(L, 1);
    int pfd[2];
    if (pipe(pfd) != 0) {
        lua_pushnil(L);
        return 1;
    }
    pid_t pid = fork();
    if (pid < 0) {
        close(pfd[0]); close(pfd[1]);
        lua_pushnil(L);
        return 1;
    }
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
    lua_pushinteger(L, (lua_Integer)pid);
    lua_pushinteger(L, (lua_Integer)pfd[0]);
    return 2;
}

static int l_spawn_argv(lua_State *L) {
    luaL_checktype(L, 1, LUA_TTABLE);
    lua_Integer n = luaL_len(L, 1);
    if (n <= 0) {
        lua_pushnil(L);
        return 1;
    }
    char **c_argv = (char **)malloc(((size_t)n + 1) * sizeof(char *));
    if (!c_argv) return luaL_error(L, "out of memory");
    for (lua_Integer i = 1; i <= n; i++) {
        lua_rawgeti(L, 1, i);
        const char *s = lua_tostring(L, -1);
        c_argv[i - 1] = strdup(s ? s : "");
        lua_pop(L, 1);
    }
    c_argv[n] = NULL;

    int pfd[2];
    if (pipe(pfd) != 0) {
        for (lua_Integer i = 0; i < n; i++) free(c_argv[i]);
        free(c_argv);
        lua_pushnil(L);
        return 1;
    }
    pid_t pid = fork();
    if (pid < 0) {
        close(pfd[0]); close(pfd[1]);
        for (lua_Integer i = 0; i < n; i++) free(c_argv[i]);
        free(c_argv);
        lua_pushnil(L);
        return 1;
    }
    if (pid == 0) {
        setpgid(0, 0);
        int dn = open("/dev/null", O_RDONLY);
        if (dn >= 0) { dup2(dn, STDIN_FILENO); close(dn); }
        dup2(pfd[1], STDOUT_FILENO);
        dup2(pfd[1], STDERR_FILENO);
        close(pfd[0]); close(pfd[1]);
        execvp(c_argv[0], c_argv);
        _exit(127);
    }
    setpgid(pid, pid);
    close(pfd[1]);
    for (lua_Integer i = 0; i < n; i++) free(c_argv[i]);
    free(c_argv);
    lua_pushinteger(L, (lua_Integer)pid);
    lua_pushinteger(L, (lua_Integer)pfd[0]);
    return 2;
}

static int l_spawn_curl(lua_State *L) {
    int pin[2], pout[2], perr[2];
    if (pipe(pin) != 0) { lua_pushnil(L); return 1; }
    if (pipe(pout) != 0) { close(pin[0]); close(pin[1]); lua_pushnil(L); return 1; }
    if (pipe(perr) != 0) {
        close(pin[0]); close(pin[1]); close(pout[0]); close(pout[1]);
        lua_pushnil(L); return 1;
    }
    pid_t pid = fork();
    if (pid < 0) {
        close(pin[0]); close(pin[1]); close(pout[0]); close(pout[1]); close(perr[0]); close(perr[1]);
        lua_pushnil(L); return 1;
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
    lua_pushinteger(L, (lua_Integer)pid);
    lua_pushinteger(L, (lua_Integer)pin[1]);
    lua_pushinteger(L, (lua_Integer)pout[0]);
    lua_pushinteger(L, (lua_Integer)perr[0]);
    return 4;
}

static int l_poll_read(lua_State *L) {
    int fd = (int)luaL_checkinteger(L, 1);
    int timeout_ms = (int)luaL_optinteger(L, 2, 50);
    struct pollfd pfd = { .fd = fd, .events = POLLIN, .revents = 0 };
    int pr = poll(&pfd, 1, timeout_ms);
    if (pr < 0) {
        lua_pushstring(L, errno == EINTR ? "eintr" : "eof");
        lua_pushliteral(L, "");
        return 2;
    }
    if (pr == 0) {
        lua_pushliteral(L, "timeout");
        lua_pushliteral(L, "");
        return 2;
    }
    char buf[4096];
    ssize_t n = read(fd, buf, sizeof(buf));
    if (n < 0) {
        lua_pushstring(L, errno == EINTR ? "eintr" : "eof");
        lua_pushliteral(L, "");
        return 2;
    }
    if (n == 0) {
        lua_pushliteral(L, "eof");
        lua_pushliteral(L, "");
        return 2;
    }
    lua_pushliteral(L, "data");
    lua_pushlstring(L, buf, (size_t)n);
    return 2;
}

static int l_close_fd(lua_State *L) {
    int fd = (int)luaL_checkinteger(L, 1);
    if (fd >= 0) close(fd);
    return 0;
}

static int l_waitpid(lua_State *L) {
    int pid = (int)luaL_checkinteger(L, 1);
    if (pid <= 0) {
        lua_pushinteger(L, 0);
        return 1;
    }
    int status = 0;
    while (waitpid((pid_t)pid, &status, 0) < 0) {
        if (errno == EINTR) continue;
        lua_pushinteger(L, 1);
        return 1;
    }
    int code = WIFEXITED(status) ? WEXITSTATUS(status)
             : (WIFSIGNALED(status) ? 128 + WTERMSIG(status) : 1);
    lua_pushinteger(L, code);
    return 1;
}

static int l_exit(lua_State *L) {
    int code = (int)luaL_optinteger(L, 1, 0);
    if (g_term_saved) tcsetattr(STDIN_FILENO, TCSANOW, &g_saved_term);
    exit(code);
    return 0;
}

static const luaL_Reg ta_funcs[] = {
    {"isatty", l_isatty},
    {"term_save", l_term_save},
    {"term_restore", l_term_restore},
    {"term_raw", l_term_raw},
    {"term_cooked_turn", l_term_cooked_turn},
    {"term_cols", l_term_cols},
    {"install_signals", l_install_signals},
    {"sigint_flag", l_sigint_flag},
    {"sigint_clear", l_sigint_clear},
    {"set_active_child", l_set_active_child},
    {"kill_pgrp", l_kill_pgrp},
    {"read_byte_timeout", l_read_byte_timeout},
    {"write_fd", l_write_fd},
    {"now_ms", l_now_ms},
    {"now_rfc3339", l_now_rfc3339},
    {"today_iso", l_today_iso},
    {"random_bytes", l_random_bytes},
    {"getcwd", l_getcwd},
    {"chdir", l_chdir},
    {"mkdir_p", l_mkdir_p},
    {"write_file_mode", l_write_file_mode},
    {"append_file_0600", l_append_file_0600},
    {"read_file_bytes", l_read_file_bytes},
    {"file_exists", l_file_exists},
    {"is_dir", l_is_dir},
    {"list_dir", l_list_dir},
    {"list_jsonl_desc", l_list_jsonl_desc},
    {"rename", l_rename},
    {"remove", l_remove},
    {"mktemp_0600", l_mktemp_0600},
    {"spawn_bash", l_spawn_bash},
    {"spawn_argv", l_spawn_argv},
    {"spawn_curl", l_spawn_curl},
    {"poll_read", l_poll_read},
    {"close_fd", l_close_fd},
    {"waitpid", l_waitpid},
    {"exit", l_exit},
    {NULL, NULL}
};

static int preload_embedded(lua_State *L) {
    const TaAsset *a = (const TaAsset *)lua_touserdata(L, lua_upvalueindex(1));
    char chunkname[128];
    snprintf(chunkname, sizeof(chunkname), "@src/%s.lua", a->name);
    if (luaL_loadbufferx(L, (const char *)a->data, a->len, chunkname, "t") != LUA_OK) {
        return lua_error(L);
    }
    lua_call(L, 0, 1);
    return 1;
}

static int traceback_handler(lua_State *L) {
    const char *msg = lua_tostring(L, 1);
    if (msg) {
        luaL_traceback(L, L, msg, 1);
    } else {
        lua_pushliteral(L, "(error object is not a string)");
    }
    return 1;
}

int main(int argc, char **argv) {
    lua_State *L = luaL_newstate();
    if (!L) {
        fprintf(stderr, "tinyagent-lua: failed to create Lua state\n");
        return 1;
    }
    luaL_openlibs(L);

    /* Register global `ta` table */
    luaL_newlib(L, ta_funcs);

    /* ta.args */
    lua_newtable(L);
    for (int i = 1; i < argc; i++) {
        lua_pushstring(L, argv[i]);
        lua_rawseti(L, -2, i);
    }
    lua_setfield(L, -2, "args");

    /* ta.prompts */
    lua_newtable(L);
    for (int i = 0; ta_prompts[i].name != NULL; i++) {
        lua_pushlstring(L, (const char *)ta_prompts[i].data, ta_prompts[i].len);
        lua_setfield(L, -2, ta_prompts[i].name);
    }
    lua_setfield(L, -2, "prompts");

    lua_setglobal(L, "ta");

    /* Register bundled Lua modules into package.preload */
    lua_getglobal(L, "package");
    lua_getfield(L, -1, "preload");
    for (int i = 0; ta_modules[i].name != NULL; i++) {
        lua_pushlightuserdata(L, (void *)&ta_modules[i]);
        lua_pushcclosure(L, preload_embedded, 1);
        lua_setfield(L, -2, ta_modules[i].name);
    }
    lua_pop(L, 2);

    /* Run require("main") */
    lua_pushcfunction(L, traceback_handler);
    int errfunc = lua_gettop(L);
    lua_getglobal(L, "require");
    lua_pushliteral(L, "main");
    int rc = lua_pcall(L, 1, 0, errfunc);
    if (rc != LUA_OK) {
        const char *err = lua_tostring(L, -1);
        fprintf(stderr, "lua error: %s\n", err ? err : "(unknown)");
        if (g_term_saved) tcsetattr(STDIN_FILENO, TCSANOW, &g_saved_term);
        lua_close(L);
        return 1;
    }

    if (g_term_saved) tcsetattr(STDIN_FILENO, TCSANOW, &g_saved_term);
    lua_close(L);
    return 0;
}
