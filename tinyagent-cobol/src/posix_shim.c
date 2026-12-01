#ifdef __APPLE__
#define _DARWIN_C_SOURCE
#else
#define _POSIX_C_SOURCE 200809L
#endif

#include <ctype.h>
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

/* ── Dynamic byte buffer ─────────────────────────────────────────────────── */
typedef struct {
    char *data;
    size_t len;
    size_t cap;
} Buf;

static void buf_init(Buf *b, size_t cap) {
    if (cap < 64) cap = 64;
    b->data = (char *)malloc(cap);
    b->len = 0;
    b->cap = cap;
    b->data[0] = '\0';
}

static void buf_free(Buf *b) {
    free(b->data);
    b->data = NULL;
    b->len = b->cap = 0;
}

static void buf_clear(Buf *b) {
    b->len = 0;
    if (b->data) b->data[0] = '\0';
}

static void buf_grow(Buf *b, size_t need) {
    if (b->len + need + 1 <= b->cap) return;
    size_t nc = b->cap ? b->cap : 64;
    while (nc < b->len + need + 1) nc *= 2;
    b->data = (char *)realloc(b->data, nc);
    b->cap = nc;
}

static void buf_push(Buf *b, char c) {
    buf_grow(b, 1);
    b->data[b->len++] = c;
    b->data[b->len] = '\0';
}

static void buf_app(Buf *b, const char *s, size_t n) {
    if (!s || n == 0) return;
    buf_grow(b, n);
    memcpy(b->data + b->len, s, n);
    b->len += n;
    b->data[b->len] = '\0';
}

static void buf_apps(Buf *b, const char *s) {
    if (s) buf_app(b, s, strlen(s));
}

static void buf_app_int(Buf *b, long long v) {
    char tmp[32];
    int n = snprintf(tmp, sizeof(tmp), "%lld", v);
    if (n > 0) buf_app(b, tmp, (size_t)n);
}

static void buf_json_str(Buf *b, const char *s, size_t n) {
    buf_push(b, '"');
    for (size_t i = 0; i < n; i++) {
        unsigned char c = (unsigned char)s[i];
        switch (c) {
            case '"':  buf_apps(b, "\\\""); break;
            case '\\': buf_apps(b, "\\\\"); break;
            case '\b': buf_apps(b, "\\b"); break;
            case '\f': buf_apps(b, "\\f"); break;
            case '\n': buf_apps(b, "\\n"); break;
            case '\r': buf_apps(b, "\\r"); break;
            case '\t': buf_apps(b, "\\t"); break;
            default:
                if (c < 32) {
                    char u[8];
                    snprintf(u, sizeof(u), "\\u%04x", (unsigned)c);
                    buf_apps(b, u);
                } else {
                    buf_push(b, (char)c);
                }
        }
    }
    buf_push(b, '"');
}

static void buf_json_strs(Buf *b, const char *s) {
    buf_json_str(b, s ? s : "", s ? strlen(s) : 0);
}

static char *dup_slice(const char *p, int len) {
    if (len < 0) len = 0;
    char *s = (char *)malloc((size_t)len + 1);
    if (len > 0) memcpy(s, p, (size_t)len);
    s[len] = '\0';
    return s;
}

static int copy_to_cobol(const char *src, size_t slen, char *dst, int cap) {
    if (cap <= 0) return 0;
    size_t n = slen < (size_t)cap ? slen : (size_t)cap;
    if (n > 0) memcpy(dst, src, n);
    if (n < (size_t)cap) memset(dst + n, ' ', (size_t)cap - n);
    return (int)n;
}

/* ── POSIX Terminal & Signals ────────────────────────────────────────────── */
static struct termios g_saved_term;
static int g_term_saved = 0;
static volatile sig_atomic_t g_sigint = 0;
static volatile sig_atomic_t g_active_child = 0;

int32_t ta_isatty(int32_t fd) { return isatty(fd) ? 1 : 0; }

int32_t ta_term_save(void) {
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

int32_t ta_term_cols(void) {
    struct winsize ws;
    if (isatty(STDOUT_FILENO) && ioctl(STDOUT_FILENO, TIOCGWINSZ, &ws) == 0 && ws.ws_col > 0)
        return (int32_t)ws.ws_col;
    if (isatty(STDIN_FILENO) && ioctl(STDIN_FILENO, TIOCGWINSZ, &ws) == 0 && ws.ws_col > 0)
        return (int32_t)ws.ws_col;
    const char *env = getenv("COLUMNS");
    if (env && *env) {
        long c = strtol(env, NULL, 10);
        if (c > 0) return (int32_t)c;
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

int32_t ta_sigint_flag(void) { return (int32_t)g_sigint; }
void ta_sigint_clear(void) { g_sigint = 0; }
void ta_exit(int32_t code) { ta_term_restore(); exit(code); }

static void kill_pgrp(pid_t pid, int grace_ms) {
    if (pid <= 0) return;
    kill(-pid, SIGTERM);
    int waited = 0, status = 0;
    while (waited < grace_ms) {
        pid_t r = waitpid(pid, &status, WNOHANG);
        if (r == pid || (r < 0 && errno == ECHILD)) return;
        struct timespec ts = {0, 20000000L};
        nanosleep(&ts, NULL);
        waited += 20;
    }
    kill(-pid, SIGKILL);
    waitpid(pid, &status, 0);
}

int32_t ta_read_byte_timeout(int32_t timeout_ms) {
    struct pollfd pfd = { .fd = STDIN_FILENO, .events = POLLIN, .revents = 0 };
    int pr = poll(&pfd, 1, timeout_ms);
    if (pr < 0) return (errno == EINTR) ? -3 : -1;
    if (pr == 0) return -2;
    unsigned char ch = 0;
    ssize_t n = read(STDIN_FILENO, &ch, 1);
    if (n == 1) return (int32_t)ch;
    if (n < 0 && errno == EINTR) return -3;
    return -1;
}

int32_t ta_write_fd(int32_t fd, const char *buf, int32_t len) {
    int32_t off = 0;
    while (off < len) {
        ssize_t w = write(fd, buf + off, (size_t)(len - off));
        if (w < 0) { if (errno == EINTR) continue; return -1; }
        off += (int32_t)w;
    }
    return off;
}

int64_t ta_now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    return (int64_t)ts.tv_sec * 1000LL + (int64_t)(ts.tv_nsec / 1000000L);
}

int32_t ta_now_rfc3339(char *buf, int32_t cap) {
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    struct tm tm;
    gmtime_r(&ts.tv_sec, &tm);
    char tmp[64];
    int n = snprintf(tmp, sizeof(tmp), "%04d-%02d-%02dT%02d:%02d:%02d.%03dZ",
        tm.tm_year + 1900, tm.tm_mon + 1, tm.tm_mday,
        tm.tm_hour, tm.tm_min, tm.tm_sec, (int)(ts.tv_nsec / 1000000L));
    return copy_to_cobol(tmp, (size_t)n, buf, cap);
}

int32_t ta_today_iso(char *buf, int32_t cap) {
    time_t now = time(NULL);
    struct tm tm;
    localtime_r(&now, &tm);
    char tmp[32];
    int n = snprintf(tmp, sizeof(tmp), "%04d-%02d-%02d",
        tm.tm_year + 1900, tm.tm_mon + 1, tm.tm_mday);
    return copy_to_cobol(tmp, (size_t)n, buf, cap);
}

void ta_random_bytes(unsigned char *buf, int32_t len) {
#ifdef __APPLE__
    arc4random_buf(buf, (size_t)len);
#else
    int fd = open("/dev/urandom", O_RDONLY);
    if (fd >= 0) { ssize_t _r = read(fd, buf, (size_t)len); (void)_r; close(fd); }
#endif
}

int32_t ta_getenv(const char *name, int32_t nlen, char *out, int32_t cap) {
    char *k = dup_slice(name, nlen);
    const char *v = getenv(k);
    free(k);
    if (!v) return 0;
    return copy_to_cobol(v, strlen(v), out, cap);
}

int32_t ta_getcwd(char *out, int32_t cap) {
    char tmp[4096];
    if (!getcwd(tmp, sizeof(tmp))) return 0;
    return copy_to_cobol(tmp, strlen(tmp), out, cap);
}

int32_t ta_chdir(const char *p, int32_t plen) {
    char *s = dup_slice(p, plen);
    int rc = chdir(s);
    free(s);
    return rc == 0 ? 1 : 0;
}

int32_t ta_dir_exists(const char *p, int32_t plen) {
    char *s = dup_slice(p, plen);
    struct stat st;
    int ok = (stat(s, &st) == 0 && S_ISDIR(st.st_mode));
    free(s);
    return ok ? 1 : 0;
}

static void mkdir_p_0700_c(const char *path) {
    char *s = strdup(path);
    for (char *p = s + 1; *p; p++) {
        if (*p == '/') { *p = '\0'; mkdir(s, 0700); *p = '/'; }
    }
    mkdir(s, 0700);
    chmod(s, 0700);
    free(s);
}

static void ensure_parent_0700(const char *path) {
    const char *sl = strrchr(path, '/');
    if (sl && sl > path) {
        char *dir = dup_slice(path, (int)(sl - path));
        mkdir_p_0700_c(dir);
        free(dir);
    }
}

static int write_file_mode_c(const char *path, const char *data, size_t len, int mode) {
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, (mode_t)mode);
    if (fd < 0) return -1;
    fchmod(fd, (mode_t)mode);
    int w = ta_write_fd(fd, data, (int32_t)len);
    close(fd);
    return (w == (int32_t)len) ? 0 : -1;
}

static int append_file_0600_c(const char *path, const char *data, size_t len) {
    int fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0600);
    if (fd < 0) return -1;
    fchmod(fd, 0600);
    int w = ta_write_fd(fd, data, (int32_t)len);
    close(fd);
    return (w == (int32_t)len) ? 0 : -1;
}

int32_t ta_write_file_0600(const char *p, int32_t plen, const char *d, int32_t dlen) {
    char *ps = dup_slice(p, plen);
    ensure_parent_0700(ps);
    int rc = write_file_mode_c(ps, d, (size_t)dlen, 0600);
    free(ps);
    return rc == 0 ? 1 : 0;
}

/* ── Minimal JSON Parser (DOM) ───────────────────────────────────────────── */
typedef enum { J_NULL, J_BOOL, J_INT, J_STR, J_ARR, J_OBJ } JType;
typedef struct JVal JVal;
typedef struct { char *k; JVal *v; } JPair;
struct JVal {
    JType type;
    long long ival;
    char *sval;
    size_t slen;
    JVal **items;
    size_t count;
    JPair *pairs;
};

static void j_free(JVal *v) {
    if (!v) return;
    if (v->type == J_STR) free(v->sval);
    else if (v->type == J_ARR) {
        for (size_t i = 0; i < v->count; i++) j_free(v->items[i]);
        free(v->items);
    } else if (v->type == J_OBJ) {
        for (size_t i = 0; i < v->count; i++) { free(v->pairs[i].k); j_free(v->pairs[i].v); }
        free(v->pairs);
    }
    free(v);
}

static JVal *j_new(JType t) { JVal *v = (JVal *)calloc(1, sizeof(JVal)); v->type = t; return v; }

static void utf8_push(Buf *b, unsigned cp) {
    if (cp < 0x80) buf_push(b, (char)cp);
    else if (cp < 0x800) { buf_push(b, (char)(0xc0 | (cp >> 6))); buf_push(b, (char)(0x80 | (cp & 0x3f))); }
    else if (cp < 0x10000) {
        buf_push(b, (char)(0xe0 | (cp >> 12)));
        buf_push(b, (char)(0x80 | ((cp >> 6) & 0x3f)));
        buf_push(b, (char)(0x80 | (cp & 0x3f)));
    } else {
        buf_push(b, (char)(0xf0 | (cp >> 18)));
        buf_push(b, (char)(0x80 | ((cp >> 12) & 0x3f)));
        buf_push(b, (char)(0x80 | ((cp >> 6) & 0x3f)));
        buf_push(b, (char)(0x80 | (cp & 0x3f)));
    }
}

typedef struct { const char *s; size_t n; size_t i; } JP;
static void jp_ws(JP *p) { while (p->i < p->n && isspace((unsigned char)p->s[p->i])) p->i++; }
static int hexv(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}
static int jp_hex4(JP *p, unsigned *out) {
    if (p->i + 4 > p->n) return 0;
    unsigned v = 0;
    for (int k = 0; k < 4; k++) {
        int h = hexv(p->s[p->i++]);
        if (h < 0) return 0;
        v = (v << 4) | (unsigned)h;
    }
    *out = v;
    return 1;
}

static char *jp_str_raw(JP *p, size_t *out_len) {
    if (p->i >= p->n || p->s[p->i] != '"') return NULL;
    p->i++;
    Buf b; buf_init(&b, 64);
    while (p->i < p->n) {
        char c = p->s[p->i++];
        if (c == '"') { *out_len = b.len; return b.data; }
        if (c == '\\') {
            if (p->i >= p->n) { buf_free(&b); return NULL; }
            char e = p->s[p->i++];
            switch (e) {
                case '"': buf_push(&b, '"'); break;
                case '\\': buf_push(&b, '\\'); break;
                case '/': buf_push(&b, '/'); break;
                case 'b': buf_push(&b, '\b'); break;
                case 'f': buf_push(&b, '\f'); break;
                case 'n': buf_push(&b, '\n'); break;
                case 'r': buf_push(&b, '\r'); break;
                case 't': buf_push(&b, '\t'); break;
                case 'u': {
                    unsigned cp = 0;
                    if (!jp_hex4(p, &cp)) { buf_free(&b); return NULL; }
                    if (cp >= 0xd800 && cp <= 0xdbff && p->i + 6 <= p->n && p->s[p->i] == '\\' && p->s[p->i+1] == 'u') {
                        p->i += 2;
                        unsigned lo = 0;
                        if (jp_hex4(p, &lo) && lo >= 0xdc00 && lo <= 0xdfff) {
                            cp = 0x10000 + ((cp - 0xd800) << 10) + (lo - 0xdc00);
                        }
                    }
                    utf8_push(&b, cp);
                    break;
                }
                default: buf_push(&b, e); break;
            }
        } else {
            buf_push(&b, c);
        }
    }
    buf_free(&b);
    return NULL;
}

static JVal *jp_val(JP *p);
static JVal *jp_val(JP *p) {
    jp_ws(p);
    if (p->i >= p->n) return NULL;
    char c = p->s[p->i];
    if (c == '"') {
        size_t sl = 0; char *st = jp_str_raw(p, &sl);
        if (!st) return NULL;
        JVal *v = j_new(J_STR); v->sval = st; v->slen = sl; return v;
    }
    if (c == '[') {
        p->i++;
        JVal *a = j_new(J_ARR);
        size_t cap = 0;
        jp_ws(p);
        if (p->i < p->n && p->s[p->i] == ']') { p->i++; return a; }
        for (;;) {
            JVal *el = jp_val(p);
            if (!el) { j_free(a); return NULL; }
            if (a->count == cap) { cap = cap ? cap * 2 : 8; a->items = realloc(a->items, cap * sizeof(JVal *)); }
            a->items[a->count++] = el;
            jp_ws(p);
            if (p->i < p->n && p->s[p->i] == ',') { p->i++; continue; }
            if (p->i < p->n && p->s[p->i] == ']') { p->i++; return a; }
            j_free(a); return NULL;
        }
    }
    if (c == '{') {
        p->i++;
        JVal *o = j_new(J_OBJ);
        size_t cap = 0;
        jp_ws(p);
        if (p->i < p->n && p->s[p->i] == '}') { p->i++; return o; }
        for (;;) {
            jp_ws(p);
            size_t kl = 0; char *k = jp_str_raw(p, &kl);
            if (!k) { j_free(o); return NULL; }
            jp_ws(p);
            if (p->i >= p->n || p->s[p->i] != ':') { free(k); j_free(o); return NULL; }
            p->i++;
            JVal *val = jp_val(p);
            if (!val) { free(k); j_free(o); return NULL; }
            if (o->count == cap) { cap = cap ? cap * 2 : 8; o->pairs = realloc(o->pairs, cap * sizeof(JPair)); }
            o->pairs[o->count].k = k; o->pairs[o->count].v = val; o->count++;
            jp_ws(p);
            if (p->i < p->n && p->s[p->i] == ',') { p->i++; continue; }
            if (p->i < p->n && p->s[p->i] == '}') { p->i++; return o; }
            j_free(o); return NULL;
        }
    }
    if (c == 't' && p->i + 4 <= p->n && memcmp(p->s + p->i, "true", 4) == 0) {
        p->i += 4; JVal *v = j_new(J_BOOL); v->ival = 1; return v;
    }
    if (c == 'f' && p->i + 5 <= p->n && memcmp(p->s + p->i, "false", 5) == 0) {
        p->i += 5; JVal *v = j_new(J_BOOL); v->ival = 0; return v;
    }
    if (c == 'n' && p->i + 4 <= p->n && memcmp(p->s + p->i, "null", 4) == 0) {
        p->i += 4; return j_new(J_NULL);
    }
    if (c == '-' || (c >= '0' && c <= '9')) {
        size_t st = p->i;
        if (p->s[p->i] == '-') p->i++;
        while (p->i < p->n && isdigit((unsigned char)p->s[p->i])) p->i++;
        long long iv = strtoll(p->s + st, NULL, 10);
        if (p->i < p->n && p->s[p->i] == '.') { p->i++; while (p->i < p->n && isdigit((unsigned char)p->s[p->i])) p->i++; }
        if (p->i < p->n && (p->s[p->i] == 'e' || p->s[p->i] == 'E')) {
            p->i++;
            if (p->i < p->n && (p->s[p->i] == '+' || p->s[p->i] == '-')) p->i++;
            while (p->i < p->n && isdigit((unsigned char)p->s[p->i])) p->i++;
        }
        JVal *v = j_new(J_INT); v->ival = iv; return v;
    }
    return NULL;
}

static JVal *j_parse_c(const char *s, size_t n) {
    JP p = { s, n, 0 };
    return jp_val(&p);
}

static JVal *j_get(JVal *o, const char *k) {
    if (!o || o->type != J_OBJ) return NULL;
    for (size_t i = 0; i < o->count; i++) {
        if (strcmp(o->pairs[i].k, k) == 0) return o->pairs[i].v;
    }
    return NULL;
}

static const char *j_str(JVal *o, const char *k) {
    JVal *v = j_get(o, k);
    return (v && v->type == J_STR) ? v->sval : "";
}

static long long j_int(JVal *o, const char *k, long long defv) {
    JVal *v = j_get(o, k);
    return (v && v->type == J_INT) ? v->ival : defv;
}

static int j_bool(JVal *o, const char *k, int defv) {
    JVal *v = j_get(o, k);
    return (v && v->type == J_BOOL) ? (int)v->ival : defv;
}

static void j_encode_buf(JVal *v, Buf *b) {
    if (!v || v->type == J_NULL) { buf_apps(b, "null"); return; }
    if (v->type == J_BOOL) { buf_apps(b, v->ival ? "true" : "false"); return; }
    if (v->type == J_INT) { buf_app_int(b, v->ival); return; }
    if (v->type == J_STR) { buf_json_str(b, v->sval, v->slen); return; }
    if (v->type == J_ARR) {
        buf_push(b, '[');
        for (size_t i = 0; i < v->count; i++) {
            if (i > 0) buf_push(b, ',');
            j_encode_buf(v->items[i], b);
        }
        buf_push(b, ']');
        return;
    }
    if (v->type == J_OBJ) {
        buf_push(b, '{');
        for (size_t i = 0; i < v->count; i++) {
            if (i > 0) buf_push(b, ',');
            buf_json_strs(b, v->pairs[i].k);
            buf_push(b, ':');
            j_encode_buf(v->pairs[i].v, b);
        }
        buf_push(b, '}');
    }
}

/* ── Session JSONL Store (entries held dynamically in C, driven by COBOL) ── */
static char *g_sess_path = NULL;
static int g_sess_created = 0;
static char *g_sess_start_json = NULL;
static char **g_entries = NULL;
static size_t g_entries_cnt = 0, g_entries_cap = 0;

static void sess_clear_entries(void) {
    for (size_t i = 0; i < g_entries_cnt; i++) free(g_entries[i]);
    g_entries_cnt = 0;
}

static void sess_push_entry(const char *json_line) {
    if (g_entries_cnt == g_entries_cap) {
        g_entries_cap = g_entries_cap ? g_entries_cap * 2 : 64;
        g_entries = (char **)realloc(g_entries, g_entries_cap * sizeof(char *));
    }
    g_entries[g_entries_cnt++] = strdup(json_line);
}

void ta_sess_init(const char *path, int32_t plen,
                  const char *id, int32_t idlen,
                  const char *cwd, int32_t cwdlen,
                  const char *branch, int32_t brlen,
                  const char *agent, int32_t aglen,
                  const char *model, int32_t modlen) {
    free(g_sess_path);
    g_sess_path = dup_slice(path, plen);
    g_sess_created = 0;
    sess_clear_entries();
    Buf b; buf_init(&b, 256);
    char ts[64];
    int tsn = ta_now_rfc3339(ts, sizeof(ts));
    buf_apps(&b, "{\"type\":\"session_start\",\"id\":");
    buf_json_str(&b, id, (size_t)idlen);
    buf_apps(&b, ",\"ts\":");
    buf_json_str(&b, ts, (size_t)tsn);
    buf_apps(&b, ",\"cwd\":");
    buf_json_str(&b, cwd, (size_t)cwdlen);
    buf_apps(&b, ",\"git_branch\":");
    if (brlen > 0) buf_json_str(&b, branch, (size_t)brlen);
    else buf_apps(&b, "null");
    buf_apps(&b, ",\"agent\":");
    buf_json_str(&b, agent, (size_t)aglen);
    buf_apps(&b, ",\"model\":");
    buf_json_str(&b, model, (size_t)modlen);
    buf_push(&b, '}');
    free(g_sess_start_json);
    g_sess_start_json = b.data;
}

static void sess_append_raw(const char *json_obj) {
    if (!g_sess_created && g_sess_path && g_sess_start_json) {
        ensure_parent_0700(g_sess_path);
        Buf b; buf_init(&b, strlen(g_sess_start_json) + 2);
        buf_apps(&b, g_sess_start_json); buf_push(&b, '\n');
        append_file_0600_c(g_sess_path, b.data, b.len);
        sess_push_entry(g_sess_start_json);
        buf_free(&b);
        g_sess_created = 1;
    }
    if (g_sess_path) {
        Buf b; buf_init(&b, strlen(json_obj) + 2);
        buf_apps(&b, json_obj); buf_push(&b, '\n');
        append_file_0600_c(g_sess_path, b.data, b.len);
        buf_free(&b);
    }
    sess_push_entry(json_obj);
}

void ta_sess_log_user(const char *id, int32_t idlen, const char *agent, int32_t aglen, const char *txt, int32_t tlen) {
    char ts[64]; int tsn = ta_now_rfc3339(ts, sizeof(ts));
    Buf b; buf_init(&b, (size_t)tlen + 128);
    buf_apps(&b, "{\"type\":\"message\",\"id\":"); buf_json_str(&b, id, (size_t)idlen);
    buf_apps(&b, ",\"ts\":"); buf_json_str(&b, ts, (size_t)tsn);
    buf_apps(&b, ",\"role\":\"user\",\"agent\":"); buf_json_str(&b, agent, (size_t)aglen);
    buf_apps(&b, ",\"content\":[{\"type\":\"text\",\"text\":"); buf_json_str(&b, txt, (size_t)tlen);
    buf_apps(&b, "}]}");
    sess_append_raw(b.data);
    buf_free(&b);
}

void ta_sess_log_delegate_start(const char *id, int32_t idlen, const char *agent, int32_t aglen,
                                const char *target, int32_t tglen, const char *pcid, int32_t pclen,
                                const char *brief, int32_t blen) {
    char ts[64]; int tsn = ta_now_rfc3339(ts, sizeof(ts));
    Buf b; buf_init(&b, (size_t)blen + 160);
    buf_apps(&b, "{\"type\":\"delegate_start\",\"id\":"); buf_json_str(&b, id, (size_t)idlen);
    buf_apps(&b, ",\"ts\":"); buf_json_str(&b, ts, (size_t)tsn);
    buf_apps(&b, ",\"agent\":"); buf_json_str(&b, agent, (size_t)aglen);
    buf_apps(&b, ",\"target\":"); buf_json_str(&b, target, (size_t)tglen);
    buf_apps(&b, ",\"parent_call_id\":"); buf_json_str(&b, pcid, (size_t)pclen);
    buf_apps(&b, ",\"brief\":"); buf_json_str(&b, brief, (size_t)blen);
    buf_push(&b, '}');
    sess_append_raw(b.data);
    buf_free(&b);
}

void ta_sess_log_delegate_end(const char *id, int32_t idlen, const char *agent, int32_t aglen,
                              const char *target, int32_t tglen, const char *pcid, int32_t pclen,
                              const char *status, int32_t stlen) {
    char ts[64]; int tsn = ta_now_rfc3339(ts, sizeof(ts));
    Buf b; buf_init(&b, 200);
    buf_apps(&b, "{\"type\":\"delegate_end\",\"id\":"); buf_json_str(&b, id, (size_t)idlen);
    buf_apps(&b, ",\"ts\":"); buf_json_str(&b, ts, (size_t)tsn);
    buf_apps(&b, ",\"agent\":"); buf_json_str(&b, agent, (size_t)aglen);
    buf_apps(&b, ",\"target\":"); buf_json_str(&b, target, (size_t)tglen);
    buf_apps(&b, ",\"parent_call_id\":"); buf_json_str(&b, pcid, (size_t)pclen);
    buf_apps(&b, ",\"status\":"); buf_json_str(&b, status, (size_t)stlen);
    buf_push(&b, '}');
    sess_append_raw(b.data);
    buf_free(&b);
}

void ta_sess_log_tool_use(const char *id, int32_t idlen, const char *agent, int32_t aglen,
                          const char *cid, int32_t clen, const char *name, int32_t nlen,
                          const char *inp_json, int32_t ilen) {
    char ts[64]; int tsn = ta_now_rfc3339(ts, sizeof(ts));
    Buf b; buf_init(&b, (size_t)ilen + 160);
    buf_apps(&b, "{\"type\":\"tool_use\",\"id\":"); buf_json_str(&b, id, (size_t)idlen);
    buf_apps(&b, ",\"ts\":"); buf_json_str(&b, ts, (size_t)tsn);
    buf_apps(&b, ",\"agent\":"); buf_json_str(&b, agent, (size_t)aglen);
    buf_apps(&b, ",\"call_id\":"); buf_json_str(&b, cid, (size_t)clen);
    buf_apps(&b, ",\"name\":"); buf_json_str(&b, name, (size_t)nlen);
    buf_apps(&b, ",\"input\":");
    if (ilen > 0) buf_app(&b, inp_json, (size_t)ilen); else buf_apps(&b, "{}");
    buf_push(&b, '}');
    sess_append_raw(b.data);
    buf_free(&b);
}

void ta_sess_log_tool_result(const char *id, int32_t idlen, const char *agent, int32_t aglen,
                             const char *cid, int32_t clen, const char *content, int32_t conlen,
                             int32_t is_err, int32_t trunc, int32_t orig_bytes) {
    char ts[64]; int tsn = ta_now_rfc3339(ts, sizeof(ts));
    Buf b; buf_init(&b, (size_t)conlen + 200);
    buf_apps(&b, "{\"type\":\"tool_result\",\"id\":"); buf_json_str(&b, id, (size_t)idlen);
    buf_apps(&b, ",\"ts\":"); buf_json_str(&b, ts, (size_t)tsn);
    buf_apps(&b, ",\"agent\":"); buf_json_str(&b, agent, (size_t)aglen);
    buf_apps(&b, ",\"call_id\":"); buf_json_str(&b, cid, (size_t)clen);
    buf_apps(&b, ",\"content\":"); buf_json_str(&b, content, (size_t)conlen);
    buf_apps(&b, ",\"is_error\":"); buf_apps(&b, is_err ? "true" : "false");
    buf_apps(&b, ",\"truncated\":"); buf_apps(&b, trunc ? "true" : "false");
    buf_apps(&b, ",\"original_bytes\":"); buf_app_int(&b, orig_bytes);
    buf_push(&b, '}');
    sess_append_raw(b.data);
    buf_free(&b);
}

typedef struct { char *name; time_t mtime; long nsec; } DirEnt;
static int cmp_de(const void *a, const void *b) {
    const DirEnt *x = (const DirEnt *)a, *y = (const DirEnt *)b;
    if (y->mtime != x->mtime) return (y->mtime > x->mtime) ? 1 : -1;
    if (y->nsec != x->nsec) return (y->nsec > x->nsec) ? 1 : -1;
    return strcmp(y->name, x->name);
}

int32_t ta_sess_load(const char *dir, int32_t dlen, const char *spec, int32_t slen,
                     char *out_path, int32_t *out_plen,
                     char *out_id, int32_t *out_idlen,
                     char *out_cwd, int32_t *out_cwdlen,
                     char *out_br, int32_t *out_brlen,
                     char *out_ag, int32_t *out_aglen,
                     char *out_mod, int32_t *out_modlen) {
    char *ds = dup_slice(dir, dlen);
    char *sp = dup_slice(spec, slen);
    DIR *dp = opendir(ds);
    if (!dp) { free(ds); free(sp); return 0; }
    DirEnt *arr = NULL; size_t cnt = 0, cap = 0;
    struct dirent *de;
    while ((de = readdir(dp)) != NULL) {
        size_t nl = strlen(de->d_name);
        if (nl < 7 || strcmp(de->d_name + nl - 6, ".jsonl") != 0) continue;
        char full[4096]; snprintf(full, sizeof(full), "%s/%s", ds, de->d_name);
        struct stat st; if (stat(full, &st) != 0) continue;
        if (cnt == cap) { cap = cap ? cap * 2 : 16; arr = realloc(arr, cap * sizeof(DirEnt)); }
        arr[cnt].name = strdup(de->d_name);
#ifdef __APPLE__
        arr[cnt].mtime = st.st_mtimespec.tv_sec; arr[cnt].nsec = st.st_mtimespec.tv_nsec;
#else
        arr[cnt].mtime = st.st_mtim.tv_sec; arr[cnt].nsec = st.st_mtim.tv_nsec;
#endif
        cnt++;
    }
    closedir(dp);
    if (cnt > 1) qsort(arr, cnt, sizeof(DirEnt), cmp_de);
    char *found_path = NULL;
    char *found_id = NULL;
    for (size_t i = 0; i < cnt; i++) {
        size_t sl = strlen(arr[i].name) - 6;
        if (strcmp(sp, "last") == 0 || (strlen(sp) == sl && memcmp(arr[i].name, sp, sl) == 0) ||
            (strlen(sp) <= sl && memcmp(arr[i].name, sp, strlen(sp)) == 0)) {
            char full[4096]; snprintf(full, sizeof(full), "%s/%s", ds, arr[i].name);
            found_path = strdup(full);
            found_id = dup_slice(arr[i].name, (int)sl);
            break;
        }
    }
    for (size_t i = 0; i < cnt; i++) free(arr[i].name);
    free(arr); free(ds); free(sp);
    if (!found_path) return 0;

    FILE *fp = fopen(found_path, "rb");
    if (!fp) { free(found_path); free(found_id); return 0; }
    fseek(fp, 0, SEEK_END); long fsz = ftell(fp); fseek(fp, 0, SEEK_SET);
    if (fsz < 0) { fclose(fp); free(found_path); free(found_id); return 0; }
    char *raw = (char *)malloc((size_t)fsz + 1);
    size_t nr = fread(raw, 1, (size_t)fsz, fp);
    raw[nr] = '\0'; fclose(fp);

    free(g_sess_path); g_sess_path = found_path;
    sess_clear_entries();
    g_sess_created = 1;

    *out_plen = copy_to_cobol(g_sess_path, strlen(g_sess_path), out_path, 1024);
    *out_idlen = copy_to_cobol(found_id, strlen(found_id), out_id, 64);
    free(found_id);
    *out_cwdlen = 0; *out_brlen = 0;
    *out_aglen = copy_to_cobol("coder", 5, out_ag, 32);
    *out_modlen = copy_to_cobol("gpt-6-luna", 10, out_mod, 128);

    char *p = raw;
    while (*p) {
        char *nl = strchr(p, '\n');
        size_t ll = nl ? (size_t)(nl - p) : strlen(p);
        while (ll > 0 && (p[ll-1] == '\r' || p[ll-1] == ' ')) ll--;
        if (ll > 0) {
            char *line = dup_slice(p, (int)ll);
            sess_push_entry(line);
            JVal *jv = j_parse_c(line, ll);
            if (jv && jv->type == J_OBJ && strcmp(j_str(jv, "type"), "session_start") == 0) {
                const char *cw = j_str(jv, "cwd");
                *out_cwdlen = copy_to_cobol(cw, strlen(cw), out_cwd, 1024);
                const char *br = j_str(jv, "git_branch");
                *out_brlen = copy_to_cobol(br, strlen(br), out_br, 128);
                const char *ag = j_str(jv, "agent");
                if (*ag) *out_aglen = copy_to_cobol(ag, strlen(ag), out_ag, 32);
                const char *md = j_str(jv, "model");
                if (*md) *out_modlen = copy_to_cobol(md, strlen(md), out_mod, 128);
            }
            j_free(jv);
            free(line);
        }
        if (!nl) break;
        p = nl + 1;
    }
    free(raw);
    return 1;
}

int32_t ta_sess_was_created(void) { return g_sess_created; }

int64_t ta_sess_last_used(const char *agent, int32_t aglen) {
    char *ag = dup_slice(agent, aglen);
    int64_t res = 0;
    for (size_t i = g_entries_cnt; i > 0; i--) {
        JVal *jv = j_parse_c(g_entries[i-1], strlen(g_entries[i-1]));
        if (jv && jv->type == J_OBJ && strcmp(j_str(jv, "type"), "message") == 0 &&
            strcmp(j_str(jv, "role"), "assistant") == 0 && strcmp(j_str(jv, "agent"), ag) == 0) {
            JVal *u = j_get(jv, "usage");
            if (u && u->type == J_OBJ) {
                res = (int64_t)(j_int(u, "in", 0) + j_int(u, "out", 0) + j_int(u, "cache_read", 0));
                j_free(jv);
                break;
            }
        }
        j_free(jv);
    }
    free(ag);
    return res;
}

/* ── Tool execution & read_history helpers ───────────────────────────────── */
static Buf g_tool_out;
static int g_tool_init = 0;
static int g_tool_is_err = 0;
static int g_tool_trunc = 0;
static int g_tool_orig = 0;
static int g_tool_cancelled = 0;
static char g_tool_hint[256];

static void tool_reset(void) {
    if (!g_tool_init) { buf_init(&g_tool_out, 4096); g_tool_init = 1; }
    buf_clear(&g_tool_out);
    g_tool_is_err = 0; g_tool_trunc = 0; g_tool_orig = 0; g_tool_cancelled = 0;
    g_tool_hint[0] = '\0';
}

static int count_lines_c(const char *s, size_t n) {
    if (n == 0) return 0;
    int c = 0;
    for (size_t i = 0; i < n; i++) if (s[i] == '\n') c++;
    if (s[n - 1] != '\n') c++;
    return c;
}

static void trunc_output_c(const char *s, size_t n, Buf *out, int *trunc, int *orig) {
    *orig = (int)n;
    *trunc = 0;
    size_t lim = n;
    if (lim > 102400) { lim = 102400; *trunc = 1; }
    int lines = 0;
    size_t cut = lim;
    for (size_t i = 0; i < lim; i++) {
        if (s[i] == '\n') {
            lines++;
            if (lines == 2000) { cut = i + 1; if (cut < lim) *trunc = 1; break; }
        }
    }
    buf_app(out, s, cut);
    if (*trunc) {
        buf_apps(out, "\n[output truncated: ");
        buf_app_int(out, (long long)n);
        buf_apps(out, " bytes total]");
    }
}

static int run_bash_c(const char *cmd, int timeout_s, Buf *out, int *timed_out, int *cancelled) {
    *timed_out = 0; *cancelled = 0;
    int pfd[2];
    if (pipe(pfd) != 0) return 127;
    pid_t pid = fork();
    if (pid < 0) { close(pfd[0]); close(pfd[1]); return 127; }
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
    g_active_child = (sig_atomic_t)pid;
    int64_t deadline = ta_now_ms() + (int64_t)timeout_s * 1000LL;
    char tmp[4096];
    for (;;) {
        if (g_sigint) { *cancelled = 1; kill_pgrp(pid, 500); break; }
        if (timeout_s > 0 && ta_now_ms() >= deadline) { *timed_out = 1; kill_pgrp(pid, 2000); break; }
        struct pollfd f = { .fd = pfd[0], .events = POLLIN, .revents = 0 };
        int pr = poll(&f, 1, 50);
        if (pr < 0) { if (errno == EINTR) continue; break; }
        if (pr == 0) continue;
        ssize_t n = read(pfd[0], tmp, sizeof(tmp));
        if (n < 0) { if (errno == EINTR) continue; break; }
        if (n == 0) break;
        buf_app(out, tmp, (size_t)n);
    }
    g_active_child = 0;
    close(pfd[0]);
    if (*timed_out || *cancelled) return 0;
    int st = 0;
    while (waitpid(pid, &st, 0) < 0) { if (errno != EINTR) return 1; }
    if (WIFEXITED(st)) return WEXITSTATUS(st);
    if (WIFSIGNALED(st)) return 128 + WTERMSIG(st);
    return 1;
}

int32_t ta_detect_git_branch(char *out, int32_t cap) {
    Buf b; buf_init(&b, 128);
    int to = 0, ca = 0;
    int ec = run_bash_c("git rev-parse --abbrev-ref HEAD 2>/dev/null", 5, &b, &to, &ca);
    int res = 0;
    if (!to && !ca && ec == 0) {
        while (b.len > 0 && isspace((unsigned char)b.data[b.len - 1])) b.len--;
        res = copy_to_cobol(b.data, b.len, out, cap);
    }
    buf_free(&b);
    return res;
}

static void sh_quote_buf(Buf *b, const char *s) {
    buf_push(b, '\'');
    for (const char *p = s; *p; p++) {
        if (*p == '\'') buf_apps(b, "'\\''");
        else buf_push(b, *p);
    }
    buf_push(b, '\'');
}

/* Execute bash/grep/read/write/read_history; results stored in g_tool_* */
void ta_exec_tool(const char *name, int32_t nlen, const char *inp, int32_t ilen) {
    tool_reset();
    char *nm = dup_slice(name, nlen);
    JVal *d = j_parse_c(inp, (size_t)ilen);
    if (!d || d->type != J_OBJ) {
        buf_apps(&g_tool_out, "invalid tool arguments");
        g_tool_is_err = 1;
        j_free(d); free(nm); return;
    }
    if (strcmp(nm, "bash") == 0) {
        const char *cmd = j_str(d, "command");
        if (!*cmd) { buf_apps(&g_tool_out, "missing required parameter: command"); g_tool_is_err = 1; }
        else {
            int tos = (int)j_int(d, "timeout_s", 120);
            if (tos <= 0) tos = 120;
            Buf raw; buf_init(&raw, 4096);
            int to = 0, ca = 0;
            int ec = run_bash_c(cmd, tos, &raw, &to, &ca);
            if (ca) {
                buf_apps(&g_tool_out, "[cancelled by user]");
                g_tool_is_err = 1; g_tool_orig = 19; g_tool_cancelled = 1;
                snprintf(g_tool_hint, sizeof(g_tool_hint), "cancelled");
            } else if (to) {
                snprintf(g_tool_hint, sizeof(g_tool_hint), "killed after %ds timeout", tos);
                buf_apps(&g_tool_out, g_tool_hint);
                g_tool_is_err = 1;
            } else {
                int lines = count_lines_c(raw.data, raw.len);
                trunc_output_c(raw.data, raw.len, &g_tool_out, &g_tool_trunc, &g_tool_orig);
                if (g_tool_out.len > 0 && g_tool_out.data[g_tool_out.len - 1] != '\n') buf_push(&g_tool_out, '\n');
                buf_apps(&g_tool_out, "exit="); buf_app_int(&g_tool_out, ec);
                snprintf(g_tool_hint, sizeof(g_tool_hint), "exit=%d \xC2\xB7 %d lines", ec, lines);
            }
            buf_free(&raw);
        }
    } else if (strcmp(nm, "grep") == 0) {
        const char *pat = j_str(d, "pattern");
        if (!*pat) { buf_apps(&g_tool_out, "missing required parameter: pattern"); g_tool_is_err = 1; }
        else {
            const char *path = j_str(d, "path");
            const char *glob = j_str(d, "glob");
            int ci = j_bool(d, "case_insensitive", 0);
            Buf cmd; buf_init(&cmd, 512);
            buf_apps(&cmd, "if command -v rg >/dev/null 2>&1; then rg --line-number --no-heading --color=never");
            if (ci) buf_apps(&cmd, " -i");
            if (*glob) { buf_apps(&cmd, " -g "); sh_quote_buf(&cmd, glob); }
            buf_apps(&cmd, " -- "); sh_quote_buf(&cmd, pat);
            if (*path) { buf_push(&cmd, ' '); sh_quote_buf(&cmd, path); }
            buf_apps(&cmd, "; else grep -Rn --color=never");
            if (ci) buf_apps(&cmd, " -i");
            if (*glob) { buf_apps(&cmd, " --include="); sh_quote_buf(&cmd, glob); }
            buf_apps(&cmd, " -e "); sh_quote_buf(&cmd, pat);
            buf_push(&cmd, ' '); if (*path) sh_quote_buf(&cmd, path); else buf_push(&cmd, '.');
            buf_apps(&cmd, "; fi");
            Buf raw; buf_init(&raw, 4096);
            int to = 0, ca = 0;
            int ec = run_bash_c(cmd.data, 60, &raw, &to, &ca);
            if (ca) {
                buf_apps(&g_tool_out, "[cancelled by user]");
                g_tool_is_err = 1; g_tool_orig = 19; g_tool_cancelled = 1;
                snprintf(g_tool_hint, sizeof(g_tool_hint), "cancelled");
            } else if (to) {
                buf_apps(&g_tool_out, "grep timed out"); g_tool_is_err = 1;
            } else if (ec >= 2) {
                while (raw.len > 0 && isspace((unsigned char)raw.data[raw.len - 1])) raw.len--;
                buf_apps(&g_tool_out, raw.len > 0 ? raw.data : "grep failed");
                g_tool_is_err = 1;
            } else {
                trunc_output_c(raw.data, raw.len, &g_tool_out, &g_tool_trunc, &g_tool_orig);
            }
            buf_free(&raw); buf_free(&cmd);
        }
    } else if (strcmp(nm, "read") == 0) {
        const char *path = j_str(d, "path");
        if (!*path) { buf_apps(&g_tool_out, "missing required parameter: path"); g_tool_is_err = 1; }
        else {
            int fd = open(path, O_RDONLY);
            struct stat st;
            if (fd < 0 || fstat(fd, &st) != 0 || !S_ISREG(st.st_mode)) {
                if (fd >= 0) close(fd);
                buf_apps(&g_tool_out, "cannot read file: "); buf_apps(&g_tool_out, path);
                g_tool_is_err = 1;
            } else {
                Buf raw; buf_init(&raw, 4096);
                char tmp[4096];
                for (;;) {
                    ssize_t n = read(fd, tmp, sizeof(tmp));
                    if (n < 0) { if (errno == EINTR) continue; break; }
                    if (n == 0) break;
                    buf_app(&raw, tmp, (size_t)n);
                }
                close(fd);
                int is_bin = 0;
                size_t chk = raw.len < 8192 ? raw.len : 8192;
                for (size_t i = 0; i < chk; i++) if (raw.data[i] == '\0') { is_bin = 1; break; }
                if (is_bin) {
                    buf_apps(&g_tool_out, "binary file"); g_tool_is_err = 1;
                } else {
                    int off1 = (int)j_int(d, "offset", 1); if (off1 < 1) off1 = 1;
                    int lim = (int)j_int(d, "limit", 0);
                    Buf sl; buf_init(&sl, 4096);
                    int cur = 1, em = 0;
                    size_t pos = 0;
                    while (pos < raw.len) {
                        char *nl = (char *)memchr(raw.data + pos, '\n', raw.len - pos);
                        size_t endp = nl ? (size_t)(nl - raw.data) + 1 : raw.len;
                        if (cur >= off1) {
                            if (lim > 0 && em >= lim) break;
                            buf_app(&sl, raw.data + pos, endp - pos);
                            em++;
                        }
                        pos = endp; cur++;
                    }
                    trunc_output_c(sl.data, sl.len, &g_tool_out, &g_tool_trunc, &g_tool_orig);
                    buf_free(&sl);
                }
                buf_free(&raw);
            }
        }
    } else if (strcmp(nm, "write") == 0) {
        const char *path = j_str(d, "path");
        JVal *cv = j_get(d, "content");
        if (!*path) { buf_apps(&g_tool_out, "missing required parameter: path"); g_tool_is_err = 1; }
        else if (!cv || cv->type != J_STR) { buf_apps(&g_tool_out, "missing required parameter: content"); g_tool_is_err = 1; }
        else {
            ensure_parent_0700(path);
            if (write_file_mode_c(path, cv->sval, cv->slen, 0644) != 0) {
                buf_apps(&g_tool_out, "failed to write file: "); buf_apps(&g_tool_out, path);
                g_tool_is_err = 1;
            } else {
                buf_apps(&g_tool_out, "{\"path\":"); buf_json_strs(&g_tool_out, path);
                buf_apps(&g_tool_out, ",\"bytes_written\":"); buf_app_int(&g_tool_out, (long long)cv->slen);
                buf_push(&g_tool_out, '}');
                g_tool_orig = (int)cv->slen;
            }
        }
    } else if (strcmp(nm, "read_history") == 0) {
        JVal *ev = j_get(d, "expand_index");
        if (ev && ev->type == J_INT) {
            long long ei = ev->ival;
            if (ei < 0 || (size_t)ei >= g_entries_cnt) {
                buf_apps(&g_tool_out, "index out of range"); g_tool_is_err = 1;
            } else {
                buf_apps(&g_tool_out, g_entries[ei]);
                g_tool_orig = (int)g_tool_out.len;
            }
        } else {
            int off = (int)j_int(d, "offset", 0); if (off < 0) off = 0;
            int lim = (int)j_int(d, "limit", 20); if (lim <= 0) lim = 20;
            const char *frole = j_str(d, "role");
            const char *ftool = j_str(d, "tool");
            int matched = 0, em = 0;
            for (size_t i = 0; i < g_entries_cnt; i++) {
                JVal *e = j_parse_c(g_entries[i], strlen(g_entries[i]));
                if (e && e->type == J_OBJ) {
                    if ((!*frole || strcmp(j_str(e, "role"), frole) == 0) &&
                        (!*ftool || strcmp(j_str(e, "name"), ftool) == 0)) {
                        if (matched >= off && em < lim) {
                            if (em > 0) buf_push(&g_tool_out, '\n');
                            buf_push(&g_tool_out, '['); buf_app_int(&g_tool_out, (long long)i); buf_apps(&g_tool_out, "] ");
                            buf_apps(&g_tool_out, j_str(e, "type"));
                            if (*j_str(e, "role")) { buf_push(&g_tool_out, '/'); buf_apps(&g_tool_out, j_str(e, "role")); }
                            if (*j_str(e, "name")) { buf_push(&g_tool_out, '('); buf_apps(&g_tool_out, j_str(e, "name")); buf_push(&g_tool_out, ')'); }
                            buf_apps(&g_tool_out, ": ");
                            size_t sl = strlen(g_entries[i]);
                            if (sl > 120) { buf_app(&g_tool_out, g_entries[i], 120); buf_apps(&g_tool_out, "\xE2\x80\xA6"); }
                            else buf_app(&g_tool_out, g_entries[i], sl);
                            em++;
                        }
                        matched++;
                    }
                }
                j_free(e);
            }
            g_tool_orig = (int)g_tool_out.len;
        }
    }
    j_free(d); free(nm);
}

void ta_tool_get_result(int32_t *is_err, int32_t *trunc, int32_t *orig, int32_t *cancelled,
                        char *hint_out, int32_t *hint_len, char *sum_out, int32_t *sum_len,
                        const char *name, int32_t nlen) {
    *is_err = g_tool_is_err;
    *trunc = g_tool_trunc;
    *orig = g_tool_orig;
    *cancelled = g_tool_cancelled;
    *hint_len = copy_to_cobol(g_tool_hint, strlen(g_tool_hint), hint_out, 256);
    char *nm = dup_slice(name, nlen);
    char sum[256];
    if (g_tool_cancelled) snprintf(sum, sizeof(sum), "cancelled");
    else if (g_tool_hint[0]) snprintf(sum, sizeof(sum), "%s", g_tool_hint);
    else if (g_tool_is_err) {
        const char *nl = strchr(g_tool_out.data, '\n');
        size_t fl = nl ? (size_t)(nl - g_tool_out.data) : g_tool_out.len;
        if (fl > 80) fl = 80;
        snprintf(sum, sizeof(sum), "error: %.*s", (int)fl, g_tool_out.data);
    } else if (strcmp(nm, "read") == 0) {
        snprintf(sum, sizeof(sum), "%d lines", count_lines_c(g_tool_out.data, g_tool_out.len));
    } else if (strcmp(nm, "write") == 0) {
        snprintf(sum, sizeof(sum), "%d bytes", g_tool_orig);
    } else if (strcmp(nm, "grep") == 0) {
        int lines = count_lines_c(g_tool_out.data, g_tool_out.len);
        if (lines == 0) snprintf(sum, sizeof(sum), "no matches");
        else snprintf(sum, sizeof(sum), "%d matches", lines);
    } else if (strcmp(nm, "read_history") == 0) {
        if (g_tool_out.len > 0 && g_tool_out.data[0] == '{') snprintf(sum, sizeof(sum), "1 entries");
        else snprintf(sum, sizeof(sum), "%d entries", count_lines_c(g_tool_out.data, g_tool_out.len));
    } else {
        snprintf(sum, sizeof(sum), "ok");
    }
    *sum_len = copy_to_cobol(sum, strlen(sum), sum_out, 256);
    free(nm);
}

void ta_sess_log_last_tool_result(const char *id, int32_t idlen, const char *agent, int32_t aglen,
                                  const char *cid, int32_t clen) {
    ta_sess_log_tool_result(id, idlen, agent, aglen, cid, clen,
                            g_tool_out.data ? g_tool_out.data : "", (int32_t)g_tool_out.len,
                            g_tool_is_err, g_tool_trunc, g_tool_orig);
}

/* JSON string field extractor for COBOL (for task_* and delegate args) */
int32_t ta_json_get_str(const char *json, int32_t jlen, const char *key, int32_t klen, char *out, int32_t cap) {
    JVal *d = j_parse_c(json, (size_t)jlen);
    char *k = dup_slice(key, klen);
    const char *v = (d && d->type == J_OBJ) ? j_str(d, k) : "";
    int n = copy_to_cobol(v, strlen(v), out, cap);
    free(k); j_free(d);
    return n;
}

int32_t ta_json_get_arr_len(const char *json, int32_t jlen, const char *key, int32_t klen) {
    JVal *d = j_parse_c(json, (size_t)jlen);
    char *k = dup_slice(key, klen);
    JVal *a = (d && d->type == J_OBJ) ? j_get(d, k) : NULL;
    int n = (a && a->type == J_ARR) ? (int)a->count : 0;
    free(k); j_free(d);
    return n;
}

int32_t ta_json_get_arr_str(const char *json, int32_t jlen, const char *key, int32_t klen, int32_t idx, char *out, int32_t cap) {
    JVal *d = j_parse_c(json, (size_t)jlen);
    char *k = dup_slice(key, klen);
    JVal *a = (d && d->type == J_OBJ) ? j_get(d, k) : NULL;
    int n = 0;
    if (a && a->type == J_ARR && idx >= 0 && (size_t)idx < a->count && a->items[idx]->type == J_STR) {
        n = copy_to_cobol(a->items[idx]->sval, a->items[idx]->slen, out, cap);
    }
    free(k); j_free(d);
    return n;
}

/* Format tool arg summary for transcript */
int32_t ta_format_arg_sum(const char *name, int32_t nlen, const char *inp, int32_t ilen, char *out, int32_t cap) {
    char *nm = dup_slice(name, nlen);
    JVal *d = j_parse_c(inp, (size_t)ilen);
    Buf raw; buf_init(&raw, 128);
    if (d && d->type == J_OBJ) {
        if (strcmp(nm, "bash") == 0) buf_apps(&raw, j_str(d, "command"));
        else if (strcmp(nm, "read") == 0 || strcmp(nm, "write") == 0) buf_apps(&raw, j_str(d, "path"));
        else if (strcmp(nm, "grep") == 0) {
            buf_apps(&raw, j_str(d, "pattern"));
            const char *p = j_str(d, "path");
            if (*p) { buf_apps(&raw, " in "); buf_apps(&raw, p); }
        } else if (strcmp(nm, "read_history") == 0) {
            JVal *ev = j_get(d, "expand_index");
            if (ev && ev->type == J_INT) { buf_apps(&raw, "expand "); buf_app_int(&raw, ev->ival); }
            else {
                buf_app_int(&raw, j_int(d, "offset", 0)); buf_push(&raw, '+');
                long long lim = j_int(d, "limit", 20); buf_app_int(&raw, lim > 0 ? lim : 20);
            }
        } else if (strcmp(nm, "task_create") == 0) buf_apps(&raw, j_str(d, "title"));
        else if (strcmp(nm, "task_update") == 0) {
            buf_apps(&raw, j_str(d, "id")); buf_push(&raw, ' ');
            const char *st = j_str(d, "status"); buf_apps(&raw, *st ? st : "text");
        } else if (strcmp(nm, "delegate") == 0) {
            buf_apps(&raw, j_str(d, "agent"));
            const char *br = j_str(d, "brief");
            if (*br) {
                buf_apps(&raw, ", \"");
                size_t bl = strlen(br);
                if (bl > 60) {
                    size_t cut = 60;
                    while (cut > 0 && ((unsigned char)br[cut] & 0xC0) == 0x80) cut--;
                    buf_app(&raw, br, cut);
                    buf_apps(&raw, "\xE2\x80\xA6");
                } else {
                    buf_apps(&raw, br);
                }
                buf_push(&raw, '"');
            }
        }
    }
    if (raw.len > 80) { raw.len = 80; raw.data[80] = '\0'; buf_apps(&raw, "\xE2\x80\xA6"); }
    int n = copy_to_cobol(raw.data, raw.len, out, cap);
    buf_free(&raw); j_free(d); free(nm);
    return n;
}

/* ── Provider Streaming SSE + Request Building ───────────────────────────── */
static const char *TOOL_NAMES[9] = {"bash","grep","read","write","read_history","task_create","task_list","task_update","delegate"};
static const char *TOOL_DESCS[9] = {
    "Run a bash command and return merged stdout/stderr and exit code.",
    "Search files for a regex pattern using ripgrep (or grep -R fallback).",
    "Read a UTF-8 text file, optionally slicing by 1-based offset and limit.",
    "Create or overwrite a file with UTF-8 content, creating parent directories.",
    "Inspect earlier session history entries omitted from the active context window.",
    "Create a new task list with a title and items.",
    "List tasks in the active task list.",
    "Update a task item's status or text.",
    "Delegate a focused subtask to another agent (explorer or planner)."
};
static const char *TOOL_PARAMS[9] = {
    "{\"type\":\"object\",\"properties\":{\"command\":{\"type\":\"string\"},\"timeout_s\":{\"type\":\"integer\"}},\"required\":[\"command\"]}",
    "{\"type\":\"object\",\"properties\":{\"pattern\":{\"type\":\"string\"},\"path\":{\"type\":\"string\"},\"glob\":{\"type\":\"string\"},\"case_insensitive\":{\"type\":\"boolean\"}},\"required\":[\"pattern\"]}",
    "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"},\"offset\":{\"type\":\"integer\"},\"limit\":{\"type\":\"integer\"}},\"required\":[\"path\"]}",
    "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"},\"content\":{\"type\":\"string\"}},\"required\":[\"path\",\"content\"]}",
    "{\"type\":\"object\",\"properties\":{\"offset\":{\"type\":\"integer\"},\"limit\":{\"type\":\"integer\"},\"role\":{\"type\":\"string\"},\"tool\":{\"type\":\"string\"},\"expand_index\":{\"type\":\"integer\"}}}",
    "{\"type\":\"object\",\"properties\":{\"title\":{\"type\":\"string\"},\"items\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}}},\"required\":[\"title\",\"items\"]}",
    "{\"type\":\"object\",\"properties\":{\"status\":{\"type\":\"string\",\"enum\":[\"pending\",\"in_progress\",\"done\"]}}}",
    "{\"type\":\"object\",\"properties\":{\"id\":{\"type\":\"string\"},\"status\":{\"type\":\"string\",\"enum\":[\"pending\",\"in_progress\",\"done\"]},\"text\":{\"type\":\"string\"}},\"required\":[\"id\"]}",
    "{\"type\":\"object\",\"properties\":{\"agent\":{\"type\":\"string\",\"enum\":[\"explorer\",\"planner\",\"coder\"]},\"brief\":{\"type\":\"string\"}},\"required\":[\"agent\",\"brief\"]}"
};

static int agent_mask(const char *ag) {
    if (strcmp(ag, "planner") == 0) return 0x1F6;
    if (strcmp(ag, "explorer") == 0) return 0x016;
    return 0x1FF;
}

typedef struct { int role; char *blocks_json; size_t eidx; int kept; } CMsg;

static void build_canon_msgs(const char *agent, int64_t ctx_win, CMsg **out_msgs, size_t *out_cnt, Buf *hist_out) {
    CMsg *arr = NULL; size_t cnt = 0, cap = 0;
    for (size_t i = 0; i < g_entries_cnt; i++) {
        JVal *e = j_parse_c(g_entries[i], strlen(g_entries[i]));
        if (!e || e->type != J_OBJ || strcmp(j_str(e, "agent"), agent) != 0) { j_free(e); continue; }
        const char *typ = j_str(e, "type");
        if (strcmp(typ, "message") == 0) {
            JVal *c = j_get(e, "content");
            if (c && c->type == J_ARR) {
                Buf tb; buf_init(&tb, 128); buf_push(&tb, '[');
                int k = 0;
                for (size_t j = 0; j < c->count; j++) {
                    JVal *b = c->items[j];
                    if (strcmp(j_str(b, "type"), "text") == 0 && strlen(j_str(b, "text")) == 0) continue;
                    if (k > 0) buf_push(&tb, ',');
                    j_encode_buf(b, &tb); k++;
                }
                buf_push(&tb, ']');
                if (k > 0) {
                    if (cnt == cap) { cap = cap ? cap * 2 : 32; arr = realloc(arr, cap * sizeof(CMsg)); }
                    arr[cnt].role = strcmp(j_str(e, "role"), "assistant") == 0 ? 1 : 0;
                    arr[cnt].blocks_json = tb.data; arr[cnt].eidx = i; arr[cnt].kept = 1; cnt++;
                } else buf_free(&tb);
            }
        } else if (strcmp(typ, "tool_result") == 0) {
            Buf tb; buf_init(&tb, 256);
            buf_apps(&tb, "[{\"type\":\"tool_result\",\"tool_use_id\":");
            buf_json_strs(&tb, j_str(e, "call_id"));
            buf_apps(&tb, ",\"content\":"); buf_json_strs(&tb, j_str(e, "content"));
            buf_apps(&tb, ",\"is_error\":"); buf_apps(&tb, j_bool(e, "is_error", 0) ? "true" : "false");
            buf_apps(&tb, "}]");
            if (cnt == cap) { cap = cap ? cap * 2 : 32; arr = realloc(arr, cap * sizeof(CMsg)); }
            arr[cnt].role = 0; arr[cnt].blocks_json = tb.data; arr[cnt].eidx = i; arr[cnt].kept = 1; cnt++;
        }
        j_free(e);
    }

    int64_t budget = (ctx_win * 30) / 100, used = 0;
    size_t keep_from = cnt;
    for (size_t i = cnt; i > 0; i--) {
        size_t idx = i - 1;
        int64_t est = (int64_t)(strlen(arr[idx].blocks_json) / 4 + 16);
        if (idx == cnt - 1 || used + est <= budget) { used += est; keep_from = idx; }
        else break;
    }
    while (keep_from < cnt && arr[keep_from].role != 0) keep_from++;
    if (keep_from > 0) {
        buf_apps(hist_out, "Earlier turns in this session were omitted from the active window. Use `read_history` to inspect them (indices 0..");
        buf_app_int(hist_out, (long long)arr[keep_from - 1].eidx);
        buf_apps(hist_out, ").");
    }
    for (size_t i = 0; i < keep_from; i++) arr[i].kept = 0;

    /* Merge consecutive user tool_result messages */
    ssize_t prev = -1;
    for (size_t i = keep_from; i < cnt; i++) {
        if (prev >= 0 && arr[i].role == 0 && arr[prev].role == 0 &&
            strstr(arr[i].blocks_json, "\"tool_result\"") && strstr(arr[prev].blocks_json, "\"tool_result\"")) {
            Buf m; buf_init(&m, strlen(arr[prev].blocks_json) + strlen(arr[i].blocks_json) + 4);
            buf_app(&m, arr[prev].blocks_json, strlen(arr[prev].blocks_json) - 1);
            buf_push(&m, ',');
            buf_apps(&m, arr[i].blocks_json + 1);
            free(arr[prev].blocks_json); arr[prev].blocks_json = m.data;
            arr[i].kept = 0;
        } else prev = (ssize_t)i;
    }

    /* Compact kept */
    size_t nc = 0;
    for (size_t i = 0; i < cnt; i++) {
        if (arr[i].kept) arr[nc++] = arr[i];
        else free(arr[i].blocks_json);
    }
    /* Rule 2 & 3 repair */
    for (size_t i = 0; i < nc; i++) {
        if (arr[i].role == 0 && strstr(arr[i].blocks_json, "\"tool_result\"")) {
            JVal *blks = j_parse_c(arr[i].blocks_json, strlen(arr[i].blocks_json));
            Buf nb; buf_init(&nb, 128); buf_push(&nb, '['); int k = 0;
            for (size_t b = 0; blks && b < blks->count; b++) {
                JVal *blk = blks->items[b];
                if (strcmp(j_str(blk, "type"), "tool_result") == 0) {
                    const char *tid = j_str(blk, "tool_use_id");
                    if (i == 0 || arr[i-1].role != 1 || !strstr(arr[i-1].blocks_json, tid)) continue;
                }
                if (k > 0) buf_push(&nb, ',');
                j_encode_buf(blk, &nb); k++;
            }
            buf_push(&nb, ']'); j_free(blks);
            free(arr[i].blocks_json); arr[i].blocks_json = nb.data;
            if (k == 0) arr[i].kept = 0;
        }
    }
    for (size_t i = 0; i < nc; i++) {
        if (arr[i].kept && arr[i].role == 1 && strstr(arr[i].blocks_json, "\"tool_use\"")) {
            JVal *blks = j_parse_c(arr[i].blocks_json, strlen(arr[i].blocks_json));
            Buf nb; buf_init(&nb, 128); buf_push(&nb, '['); int k = 0;
            for (size_t b = 0; blks && b < blks->count; b++) {
                JVal *blk = blks->items[b];
                if (strcmp(j_str(blk, "type"), "tool_use") == 0) {
                    const char *tid = j_str(blk, "id");
                    if (i + 1 >= nc || !arr[i+1].kept || arr[i+1].role != 0 || !strstr(arr[i+1].blocks_json, tid)) continue;
                }
                if (k > 0) buf_push(&nb, ',');
                j_encode_buf(blk, &nb); k++;
            }
            buf_push(&nb, ']'); j_free(blks);
            free(arr[i].blocks_json); arr[i].blocks_json = nb.data;
            if (k == 0) arr[i].kept = 0;
        }
    }
    size_t fc = 0;
    for (size_t i = 0; i < nc; i++) {
        if (arr[i].kept) {
            if (fc == 0 && arr[i].role == 1) { free(arr[i].blocks_json); continue; }
            arr[fc++] = arr[i];
        } else free(arr[i].blocks_json);
    }
    *out_msgs = arr;
    *out_cnt = fc;
}

static void build_provider_payload(int is_anth, const char *agent, const char *model, const char *sys_prompt,
                                   const char *reasoning, CMsg *msgs, size_t mcnt, int stream, int max_tok, Buf *out) {
    int mask = agent_mask(agent);
    buf_apps(out, "{\"model\":"); buf_json_strs(out, model);
    buf_apps(out, ",\"stream\":"); buf_apps(out, stream ? "true" : "false");
    if (is_anth) {
        buf_apps(out, ",\"max_tokens\":"); buf_app_int(out, max_tok);
        buf_apps(out, ",\"system\":"); buf_json_strs(out, sys_prompt);
        buf_apps(out, ",\"tools\":[");
        int tc = 0;
        for (int i = 0; i < 9; i++) if (mask & (1 << i)) {
            if (tc++ > 0) buf_push(out, ',');
            buf_apps(out, "{\"name\":"); buf_json_strs(out, TOOL_NAMES[i]);
            buf_apps(out, ",\"description\":"); buf_json_strs(out, TOOL_DESCS[i]);
            buf_apps(out, ",\"input_schema\":"); buf_apps(out, TOOL_PARAMS[i]);
            buf_push(out, '}');
        }
        buf_apps(out, "],\"messages\":[");
        int cur_r = -1, emitted = 0;
        for (size_t i = 0; i < mcnt; i++) {
            JVal *blks = j_parse_c(msgs[i].blocks_json, strlen(msgs[i].blocks_json));
            if (!blks || blks->count == 0) { j_free(blks); continue; }
            if (msgs[i].role == cur_r) {
                for (size_t b = 0; b < blks->count; b++) { buf_push(out, ','); j_encode_buf(blks->items[b], out); }
            } else {
                if (cur_r >= 0) buf_apps(out, "]}");
                if (emitted++ > 0) buf_push(out, ',');
                buf_apps(out, "{\"role\":"); buf_json_strs(out, msgs[i].role ? "assistant" : "user");
                buf_apps(out, ",\"content\":[");
                for (size_t b = 0; b < blks->count; b++) { if (b > 0) buf_push(out, ','); j_encode_buf(blks->items[b], out); }
                cur_r = msgs[i].role;
            }
            j_free(blks);
        }
        if (cur_r >= 0) buf_apps(out, "]}");
        buf_apps(out, "]}");
    } else {
        buf_apps(out, ",\"max_completion_tokens\":"); buf_app_int(out, max_tok);
        if (stream) buf_apps(out, ",\"stream_options\":{\"include_usage\":true}");
        if (reasoning && *reasoning) { buf_apps(out, ",\"reasoning_effort\":"); buf_json_strs(out, reasoning); }
        buf_apps(out, ",\"tools\":[");
        int tc = 0;
        for (int i = 0; i < 9; i++) if (mask & (1 << i)) {
            if (tc++ > 0) buf_push(out, ',');
            buf_apps(out, "{\"type\":\"function\",\"function\":{\"name\":"); buf_json_strs(out, TOOL_NAMES[i]);
            buf_apps(out, ",\"description\":"); buf_json_strs(out, TOOL_DESCS[i]);
            buf_apps(out, ",\"parameters\":"); buf_apps(out, TOOL_PARAMS[i]);
            buf_apps(out, "}}");
        }
        buf_apps(out, "],\"messages\":[{\"role\":\"system\",\"content\":");
        buf_json_strs(out, sys_prompt); buf_push(out, '}');
        for (size_t i = 0; i < mcnt; i++) {
            JVal *blks = j_parse_c(msgs[i].blocks_json, strlen(msgs[i].blocks_json));
            if (!blks) continue;
            if (msgs[i].role == 1) {
                Buf txt; buf_init(&txt, 128);
                Buf tcs; buf_init(&tcs, 128); int ntc = 0;
                for (size_t b = 0; b < blks->count; b++) {
                    JVal *blk = blks->items[b];
                    if (strcmp(j_str(blk, "type"), "text") == 0) buf_apps(&txt, j_str(blk, "text"));
                    else if (strcmp(j_str(blk, "type"), "tool_use") == 0) {
                        if (ntc++ > 0) buf_push(&tcs, ',');
                        buf_apps(&tcs, "{\"id\":"); buf_json_strs(&tcs, j_str(blk, "id"));
                        buf_apps(&tcs, ",\"type\":\"function\",\"function\":{\"name\":"); buf_json_strs(&tcs, j_str(blk, "name"));
                        buf_apps(&tcs, ",\"arguments\":");
                        Buf ab; buf_init(&ab, 64);
                        JVal *iv = j_get(blk, "input"); if (iv) j_encode_buf(iv, &ab); else buf_apps(&ab, "{}");
                        buf_json_str(&tcs, ab.data, ab.len); buf_free(&ab);
                        buf_apps(&tcs, "}}");
                    }
                }
                buf_apps(out, ",{\"role\":\"assistant\",\"content\":");
                if (txt.len > 0) buf_json_str(out, txt.data, txt.len); else buf_apps(out, "null");
                if (ntc > 0) { buf_apps(out, ",\"tool_calls\":["); buf_app(out, tcs.data, tcs.len); buf_push(out, ']'); }
                buf_push(out, '}');
                buf_free(&txt); buf_free(&tcs);
            } else {
                Buf ut; buf_init(&ut, 128);
                for (size_t b = 0; b < blks->count; b++) {
                    JVal *blk = blks->items[b];
                    if (strcmp(j_str(blk, "type"), "tool_result") == 0) {
                        buf_apps(out, ",{\"role\":\"tool\",\"tool_call_id\":"); buf_json_strs(out, j_str(blk, "tool_use_id"));
                        buf_apps(out, ",\"content\":"); buf_json_strs(out, j_str(blk, "content")); buf_push(out, '}');
                    } else if (strcmp(j_str(blk, "type"), "text") == 0) buf_apps(&ut, j_str(blk, "text"));
                }
                if (ut.len > 0) {
                    buf_apps(out, ",{\"role\":\"user\",\"content\":"); buf_json_str(out, ut.data, ut.len); buf_push(out, '}');
                }
                buf_free(&ut);
            }
            j_free(blks);
        }
        buf_apps(out, "]}");
    }
}

/* Stream result state exposed to COBOL */
typedef struct { char *id; char *name; Buf args; int idx; } SCall;
static int g_st_status = 0; /* 0=ok, 1=error, 2=cancelled */
static Buf g_st_text;
static Buf g_st_err;
static char g_st_stop[64];
static int g_st_has_usage = 0;
static int64_t g_st_in = 0, g_st_out = 0, g_st_cache = 0;
static SCall g_st_calls[64];
static int g_st_call_cnt = 0;
static int g_st_inited = 0;

static void st_reset_c(void) {
    if (!g_st_inited) { buf_init(&g_st_text, 512); buf_init(&g_st_err, 256); g_st_inited = 1; }
    buf_clear(&g_st_text); buf_clear(&g_st_err);
    snprintf(g_st_stop, sizeof(g_st_stop), "end_turn");
    for (int i = 0; i < g_st_call_cnt; i++) { free(g_st_calls[i].id); free(g_st_calls[i].name); buf_free(&g_st_calls[i].args); }
    g_st_call_cnt = 0;
    g_st_status = 0; g_st_has_usage = 0; g_st_in = g_st_out = g_st_cache = 0;
}

static int st_get_call(int idx) {
    for (int i = 0; i < g_st_call_cnt; i++) if (g_st_calls[i].idx == idx) return i;
    if (g_st_call_cnt >= 64) return 63;
    int s = g_st_call_cnt++;
    g_st_calls[s].id = strdup("");
    g_st_calls[s].name = strdup("");
    buf_init(&g_st_calls[s].args, 64);
    g_st_calls[s].idx = idx;
    return s;
}

static void print_prefix_c(const char *agent, int use_color) {
    char buf[64];
    if (use_color) {
        const char *col = strcmp(agent, "explorer") == 0 ? "\x1b[1;35m" :
                          (strcmp(agent, "planner") == 0 ? "\x1b[1;34m" : "\x1b[1;36m");
        int n = snprintf(buf, sizeof(buf), "%s[%s]\x1b[0m ", col, agent);
        ta_write_fd(1, buf, n);
    } else {
        int n = snprintf(buf, sizeof(buf), "[%s] ", agent);
        ta_write_fd(1, buf, n);
    }
}

static int find_hdr_end_c(const char *s, size_t n, size_t *hlen, size_t *boff) {
    for (size_t i = 0; i + 1 < n; i++) {
        if (i + 3 < n && s[i] == '\r' && s[i+1] == '\n' && s[i+2] == '\r' && s[i+3] == '\n') {
            *hlen = i; *boff = i + 4; return 1;
        }
        if (s[i] == '\n' && s[i+1] == '\n') { *hlen = i; *boff = i + 2; return 1; }
    }
    return 0;
}

static int parse_status_c(const char *hdr, size_t n) {
    const char *sp = (const char *)memchr(hdr, ' ', n);
    if (!sp) return 0;
    return atoi(sp + 1);
}

static void extract_err_c(int status, const char *body, size_t n, Buf *out) {
    while (n > 0 && isspace((unsigned char)body[n-1])) n--;
    while (n > 0 && isspace((unsigned char)*body)) { body++; n--; }
    if (n > 0) {
        JVal *d = j_parse_c(body, n);
        if (d && d->type == J_OBJ) {
            JVal *ed = j_get(d, "error");
            const char *m = (ed && ed->type == J_OBJ) ? j_str(ed, "message") : "";
            if (!*m) m = j_str(d, "message");
            if (*m) { buf_apps(out, m); j_free(d); return; }
        }
        j_free(d);
        const char *nl = (const char *)memchr(body, '\n', n);
        size_t fl = nl ? (size_t)(nl - body) : n;
        if (fl > 200) fl = 200;
        buf_apps(out, "HTTP "); buf_app_int(out, status); buf_apps(out, ": ");
        buf_app(out, body, fl);
        return;
    }
    buf_apps(out, "HTTP "); buf_app_int(out, status);
}

static void curl_quote_c(Buf *b, const char *s) {
    buf_push(b, '"');
    for (const char *p = s; *p; p++) {
        if (*p == '"' || *p == '\\') buf_push(b, '\\');
        buf_push(b, *p);
    }
    buf_push(b, '"');
}

static pid_t spawn_curl_c(int *infd, int *outfd, int *errfd) {
    int pin[2], pout[2], perr[2];
    if (pipe(pin) != 0) return -1;
    if (pipe(pout) != 0) { close(pin[0]); close(pin[1]); return -1; }
    if (pipe(perr) != 0) { close(pin[0]); close(pin[1]); close(pout[0]); close(pout[1]); return -1; }
    pid_t pid = fork();
    if (pid < 0) { close(pin[0]); close(pin[1]); close(pout[0]); close(pout[1]); close(perr[0]); close(perr[1]); return -1; }
    if (pid == 0) {
        setpgid(0, 0);
        dup2(pin[0], STDIN_FILENO); dup2(pout[1], STDOUT_FILENO); dup2(perr[1], STDERR_FILENO);
        close(pin[0]); close(pin[1]); close(pout[0]); close(pout[1]); close(perr[0]); close(perr[1]);
        char *argv[] = { "curl", "-sS", "-N", "-i", "--connect-timeout", "30", "-K", "-", NULL };
        execvp("curl", argv);
        _exit(127);
    }
    setpgid(pid, pid);
    close(pin[0]); close(pout[1]); close(perr[1]);
    *infd = pin[1]; *outfd = pout[0]; *errfd = perr[0];
    return pid;
}

static int g_use_color = 0;
void ta_set_use_color(int32_t v) { g_use_color = v ? 1 : 0; }

int32_t ta_provider_stream(int32_t is_anth, const char *agent, int32_t aglen,
                           const char *model, int32_t modlen,
                           const char *base_url, int32_t blen,
                           const char *api_key, int32_t klen,
                           const char *reasoning, int32_t rlen,
                           const char *sys_prompt, int32_t splen,
                           const int64_t *ctx_win_p, const int32_t *idle_s_p) {
    int64_t ctx_win = ctx_win_p ? *ctx_win_p : 1000000;
    int32_t idle_s = idle_s_p ? *idle_s_p : 120;
    int32_t use_color = g_use_color;
    st_reset_c();
    char *ag = dup_slice(agent, aglen);
    char *mod = dup_slice(model, modlen);
    char *base = dup_slice(base_url, blen);
    char *key = dup_slice(api_key, klen);
    char *reas = dup_slice(reasoning, rlen);
    char *sysp = dup_slice(sys_prompt, splen);

    CMsg *msgs = NULL; size_t mcnt = 0;
    Buf hist; buf_init(&hist, 64);
    build_canon_msgs(ag, ctx_win, &msgs, &mcnt, &hist);
    Buf full_sys; buf_init(&full_sys, (size_t)splen + hist.len + 64);
    buf_apps(&full_sys, sysp);
    if (hist.len > 0) { buf_apps(&full_sys, "\n\n# Session history\n\n"); buf_app(&full_sys, hist.data, hist.len); }
    buf_free(&hist);

    Buf pay; buf_init(&pay, 4096);
    build_provider_payload(is_anth, ag, mod, full_sys.data, reas, msgs, mcnt, 1, 32000, &pay);
    for (size_t i = 0; i < mcnt; i++) free(msgs[i].blocks_json);
    free(msgs); buf_free(&full_sys);

    const char *td = getenv("TMPDIR"); if (!td || !*td) td = "/tmp";
    char tpath[512]; snprintf(tpath, sizeof(tpath), "%s/tinyagent-cobol-XXXXXX", td);
    int tfd = mkstemp(tpath);
    if (tfd < 0) { buf_apps(&g_st_err, "failed to create temp file"); g_st_status = 1; goto cleanup; }
    fchmod(tfd, 0600); close(tfd);
    write_file_mode_c(tpath, pay.data, pay.len, 0600);

    Buf cfg; buf_init(&cfg, 512);
    Buf url; buf_init(&url, 256);
    buf_apps(&url, base); buf_apps(&url, is_anth ? "/v1/messages" : "/chat/completions");
    Buf auth; buf_init(&auth, 256);
    buf_apps(&auth, is_anth ? "x-api-key: " : "Authorization: Bearer "); buf_apps(&auth, key);
    Buf atb; buf_init(&atb, 512); buf_push(&atb, '@'); buf_apps(&atb, tpath);
    buf_apps(&cfg, "url = "); curl_quote_c(&cfg, url.data); buf_push(&cfg, '\n');
    buf_apps(&cfg, "header = \"Content-Type: application/json\"\nheader = \"Expect:\"\nheader = ");
    curl_quote_c(&cfg, auth.data); buf_push(&cfg, '\n');
    if (is_anth) buf_apps(&cfg, "header = \"anthropic-version: 2023-06-01\"\n");
    buf_apps(&cfg, "data-binary = "); curl_quote_c(&cfg, atb.data); buf_push(&cfg, '\n');
    buf_free(&url); buf_free(&auth); buf_free(&atb);

    int infd = -1, outfd = -1, errfd = -1;
    pid_t pid = spawn_curl_c(&infd, &outfd, &errfd);
    if (pid <= 0) { buf_free(&cfg); unlink(tpath); buf_apps(&g_st_err, "failed to spawn curl"); g_st_status = 1; goto cleanup; }
    ta_write_fd(infd, cfg.data, (int32_t)cfg.len);
    close(infd); buf_free(&cfg);

    g_active_child = (sig_atomic_t)pid;
    Buf raw; buf_init(&raw, 4096);
    Buf errb; buf_init(&errb, 512);
    Buf evb; buf_init(&evb, 64);
    Buf datab; buf_init(&datab, 1024);
    int in_hdr = 1, http_st = 0, prefix_printed = 0, ended_nl = 0, done_seen = 0;
    int timed_out = 0, cancelled = 0;
    int64_t last_data = ta_now_ms(), idle_ms = (int64_t)idle_s * 1000LL;
    char chunk[4096];

    while (g_st_status == 0 && !done_seen) {
        if (g_sigint) { cancelled = 1; kill_pgrp(pid, 500); break; }
        struct pollfd f = { .fd = outfd, .events = POLLIN, .revents = 0 };
        int pr = poll(&f, 1, 100);
        if (pr < 0) { if (errno == EINTR) continue; break; }
        if (pr == 0) {
            if (ta_now_ms() - last_data >= idle_ms) { timed_out = 1; kill_pgrp(pid, 500); break; }
            continue;
        }
        ssize_t n = read(outfd, chunk, sizeof(chunk));
        if (n < 0) { if (errno == EINTR) continue; break; }
        if (n == 0) break;
        last_data = ta_now_ms();
        buf_app(&raw, chunk, (size_t)n);

        while (in_hdr) {
            size_t hlen = 0, boff = 0;
            if (!find_hdr_end_c(raw.data, raw.len, &hlen, &boff)) break;
            http_st = parse_status_c(raw.data, hlen);
            size_t rem = raw.len - boff;
            if (rem > 0) memmove(raw.data, raw.data + boff, rem);
            raw.len = rem; raw.data[rem] = '\0';
            if (!(http_st >= 100 && http_st < 200)) in_hdr = 0;
        }
        if (!in_hdr) {
            if (http_st < 200 || http_st >= 300) {
                buf_app(&errb, raw.data, raw.len); buf_clear(&raw);
            } else {
                for (;;) {
                    char *nl = (char *)memchr(raw.data, '\n', raw.len);
                    if (!nl) break;
                    size_t ll = (size_t)(nl - raw.data);
                    size_t cl = (ll > 0 && raw.data[ll-1] == '\r') ? ll - 1 : ll;
                    if (cl == 0) {
                        if (datab.len > 0) {
                            char *ds = datab.data; size_t dl = datab.len;
                            while (dl > 0 && isspace((unsigned char)ds[dl-1])) dl--;
                            while (dl > 0 && isspace((unsigned char)*ds)) { ds++; dl--; }
                            if (dl > 0) {
                                if (is_anth) {
                                    JVal *jd = j_parse_c(ds, dl);
                                    if (jd && jd->type == J_OBJ) {
                                        const char *typ = j_str(jd, "type");
                                        if (!*typ) typ = evb.data;
                                        if (strcmp(typ, "error") == 0) {
                                            JVal *ed = j_get(jd, "error");
                                            const char *m = (ed && ed->type == J_OBJ) ? j_str(ed, "message") : "";
                                            buf_apps(&g_st_err, *m ? m : "provider error");
                                            g_st_status = 1;
                                        } else if (strcmp(typ, "message_stop") == 0) done_seen = 1;
                                        else if (strcmp(typ, "message_start") == 0) {
                                            JVal *mg = j_get(jd, "message"), *u = mg ? j_get(mg, "usage") : NULL;
                                            if (u && u->type == J_OBJ) {
                                                g_st_in = j_int(u, "input_tokens", 0);
                                                g_st_cache = j_int(u, "cache_read_input_tokens", 0);
                                                g_st_has_usage = 1;
                                            }
                                        } else if (strcmp(typ, "message_delta") == 0) {
                                            JVal *dlv = j_get(jd, "delta"), *u = j_get(jd, "usage");
                                            if (dlv && *j_str(dlv, "stop_reason")) snprintf(g_st_stop, sizeof(g_st_stop), "%s", j_str(dlv, "stop_reason"));
                                            if (u && u->type == J_OBJ) { g_st_out = j_int(u, "output_tokens", 0); g_st_has_usage = 1; }
                                        } else if (strcmp(typ, "content_block_start") == 0) {
                                            int idx = (int)j_int(jd, "index", 0);
                                            JVal *cb = j_get(jd, "content_block");
                                            if (cb && strcmp(j_str(cb, "type"), "tool_use") == 0) {
                                                int s = st_get_call(idx);
                                                free(g_st_calls[s].id); g_st_calls[s].id = strdup(j_str(cb, "id"));
                                                free(g_st_calls[s].name); g_st_calls[s].name = strdup(j_str(cb, "name"));
                                            }
                                        } else if (strcmp(typ, "content_block_delta") == 0) {
                                            int idx = (int)j_int(jd, "index", 0);
                                            JVal *dlv = j_get(jd, "delta");
                                            if (dlv) {
                                                if (strcmp(j_str(dlv, "type"), "text_delta") == 0) {
                                                    const char *t = j_str(dlv, "text");
                                                    if (*t) {
                                                        if (!prefix_printed) { print_prefix_c(ag, use_color); prefix_printed = 1; }
                                                        ta_write_fd(1, t, (int32_t)strlen(t));
                                                        buf_apps(&g_st_text, t);
                                                        ended_nl = (t[strlen(t) - 1] == '\n');
                                                    }
                                                } else if (strcmp(j_str(dlv, "type"), "input_json_delta") == 0) {
                                                    int s = st_get_call(idx);
                                                    buf_apps(&g_st_calls[s].args, j_str(dlv, "partial_json"));
                                                }
                                            }
                                        }
                                    }
                                    j_free(jd);
                                } else {
                                    if (dl == 6 && memcmp(ds, "[DONE]", 6) == 0) done_seen = 1;
                                    else {
                                        JVal *jd = j_parse_c(ds, dl);
                                        if (jd && jd->type == J_OBJ) {
                                            JVal *ed = j_get(jd, "error");
                                            if (ed && ed->type == J_OBJ) {
                                                const char *m = j_str(ed, "message");
                                                buf_apps(&g_st_err, *m ? m : "provider error");
                                                g_st_status = 1;
                                            }
                                            JVal *u = j_get(jd, "usage");
                                            if (u && u->type == J_OBJ) {
                                                g_st_in = j_int(u, "prompt_tokens", 0);
                                                g_st_out = j_int(u, "completion_tokens", 0);
                                                JVal *ptd = j_get(u, "prompt_tokens_details");
                                                g_st_cache = (ptd && ptd->type == J_OBJ) ? j_int(ptd, "cached_tokens", 0) : 0;
                                                g_st_has_usage = 1;
                                            }
                                            JVal *chs = j_get(jd, "choices");
                                            if (chs && chs->type == J_ARR && chs->count > 0) {
                                                JVal *ch = chs->items[0];
                                                const char *fr = j_str(ch, "finish_reason");
                                                if (*fr) {
                                                    if (strcmp(fr, "stop") == 0) snprintf(g_st_stop, sizeof(g_st_stop), "end_turn");
                                                    else if (strcmp(fr, "tool_calls") == 0) snprintf(g_st_stop, sizeof(g_st_stop), "tool_use");
                                                    else if (strcmp(fr, "length") == 0) snprintf(g_st_stop, sizeof(g_st_stop), "max_tokens");
                                                    else snprintf(g_st_stop, sizeof(g_st_stop), "%s", fr);
                                                }
                                                JVal *dlv = j_get(ch, "delta");
                                                if (dlv && dlv->type == J_OBJ) {
                                                    const char *t = j_str(dlv, "content");
                                                    if (*t) {
                                                        if (!prefix_printed) { print_prefix_c(ag, use_color); prefix_printed = 1; }
                                                        ta_write_fd(1, t, (int32_t)strlen(t));
                                                        buf_apps(&g_st_text, t);
                                                        ended_nl = (t[strlen(t) - 1] == '\n');
                                                    }
                                                    JVal *tcs = j_get(dlv, "tool_calls");
                                                    if (tcs && tcs->type == J_ARR) {
                                                        for (size_t k = 0; k < tcs->count; k++) {
                                                            JVal *tc = tcs->items[k];
                                                            int s = st_get_call((int)j_int(tc, "index", 0));
                                                            const char *cid = j_str(tc, "id");
                                                            if (*cid) { free(g_st_calls[s].id); g_st_calls[s].id = strdup(cid); }
                                                            JVal *fn = j_get(tc, "function");
                                                            if (fn && fn->type == J_OBJ) {
                                                                const char *fnm = j_str(fn, "name");
                                                                if (*fnm) { free(g_st_calls[s].name); g_st_calls[s].name = strdup(fnm); }
                                                                buf_apps(&g_st_calls[s].args, j_str(fn, "arguments"));
                                                            }
                                                        }
                                                    }
                                                }
                                            }
                                        }
                                        j_free(jd);
                                    }
                                }
                            }
                            buf_clear(&datab);
                        }
                        buf_clear(&evb);
                    } else if (raw.data[0] == ':') {
                    } else if (cl >= 6 && memcmp(raw.data, "event:", 6) == 0) {
                        buf_clear(&evb);
                        const char *v = raw.data + 6; size_t vl = cl - 6;
                        while (vl > 0 && *v == ' ') { v++; vl--; }
                        buf_app(&evb, v, vl);
                    } else if (cl >= 5 && memcmp(raw.data, "data:", 5) == 0) {
                        const char *v = raw.data + 5; size_t vl = cl - 5;
                        if (vl > 0 && *v == ' ') { v++; vl--; }
                        if (datab.len > 0) buf_push(&datab, '\n');
                        buf_app(&datab, v, vl);
                    }
                    size_t rem = raw.len - (ll + 1);
                    if (rem > 0) memmove(raw.data, raw.data + ll + 1, rem);
                    raw.len = rem; raw.data[rem] = '\0';
                    if (g_st_status != 0 || done_seen) break;
                }
            }
        }
    }

    g_active_child = 0;
    if (prefix_printed && !ended_nl) ta_write_fd(1, "\n", 1);
    Buf cerr; buf_init(&cerr, 256);
    for (;;) {
        struct pollfd f = { .fd = errfd, .events = POLLIN, .revents = 0 };
        if (poll(&f, 1, 50) <= 0) break;
        ssize_t n = read(errfd, chunk, sizeof(chunk));
        if (n <= 0) break;
        buf_app(&cerr, chunk, (size_t)n);
    }
    close(outfd); close(errfd); unlink(tpath);

    if (cancelled) {
        g_st_status = 2; snprintf(g_st_stop, sizeof(g_st_stop), "cancelled");
    } else if (timed_out) {
        g_st_status = 1;
        buf_apps(&g_st_err, "no data from "); buf_apps(&g_st_err, is_anth ? "anthropic" : "openai");
        buf_apps(&g_st_err, " for "); buf_app_int(&g_st_err, idle_s); buf_push(&g_st_err, 's');
    } else if (g_st_status == 1) {
        kill_pgrp(pid, 200);
    } else if (in_hdr) {
        int st = 0; waitpid(pid, &st, 0);
        int ec = WIFEXITED(st) ? WEXITSTATUS(st) : 1;
        while (cerr.len > 0 && isspace((unsigned char)cerr.data[cerr.len-1])) cerr.len--;
        g_st_status = 1;
        if (cerr.len > 0) buf_app(&g_st_err, cerr.data, cerr.len);
        else { buf_apps(&g_st_err, "transport error (curl exit "); buf_app_int(&g_st_err, ec); buf_push(&g_st_err, ')'); }
    } else if (http_st < 200 || http_st >= 300) {
        int st = 0; waitpid(pid, &st, 0);
        g_st_status = 1;
        extract_err_c(http_st, errb.data, errb.len, &g_st_err);
    } else {
        int st = 0; waitpid(pid, &st, 0);
        int ec = WIFEXITED(st) ? WEXITSTATUS(st) : 1;
        if (ec != 0 && !done_seen) {
            while (cerr.len > 0 && isspace((unsigned char)cerr.data[cerr.len-1])) cerr.len--;
            g_st_status = 1;
            if (cerr.len > 0) buf_app(&g_st_err, cerr.data, cerr.len);
            else { buf_apps(&g_st_err, "transport error (curl exit "); buf_app_int(&g_st_err, ec); buf_push(&g_st_err, ')'); }
        } else if (g_st_call_cnt > 0) {
            snprintf(g_st_stop, sizeof(g_st_stop), "tool_use");
        }
    }
    buf_free(&raw); buf_free(&errb); buf_free(&evb); buf_free(&datab); buf_free(&cerr);

cleanup:
    buf_free(&pay);
    free(ag); free(mod); free(base); free(key); free(reas); free(sysp);
    return g_st_status;
}

int32_t ta_stream_get_err(char *out, int32_t cap) { return copy_to_cobol(g_st_err.data, g_st_err.len, out, cap); }
int32_t ta_stream_get_text(char *out, int32_t cap) { return copy_to_cobol(g_st_text.data, g_st_text.len, out, cap); }
int32_t ta_stream_get_text_chars(void) {
    int c = 0;
    for (size_t i = 0; i < g_st_text.len; i++) if (((unsigned char)g_st_text.data[i] & 0xC0) != 0x80) c++;
    return c;
}
int32_t ta_stream_get_call_cnt(void) { return g_st_call_cnt; }

void ta_stream_get_call(int32_t idx, char *id_out, int32_t *id_len, char *nm_out, int32_t *nm_len,
                        char *args_out, int32_t *args_len) {
    if (idx < 0 || idx >= g_st_call_cnt) { *id_len = *nm_len = *args_len = 0; return; }
    *id_len = copy_to_cobol(g_st_calls[idx].id, strlen(g_st_calls[idx].id), id_out, 128);
    *nm_len = copy_to_cobol(g_st_calls[idx].name, strlen(g_st_calls[idx].name), nm_out, 64);
    const char *a = g_st_calls[idx].args.len > 0 ? g_st_calls[idx].args.data : "{}";
    *args_len = copy_to_cobol(a, strlen(a), args_out, 16384);
}

void ta_sess_log_stream_asst(const char *id, int32_t idlen, const char *agent, int32_t aglen, int32_t is_cancel) {
    if (is_cancel && g_st_text.len == 0) return;
    char ts[64]; int tsn = ta_now_rfc3339(ts, sizeof(ts));
    Buf b; buf_init(&b, g_st_text.len + 512);
    buf_apps(&b, "{\"type\":\"message\",\"id\":"); buf_json_str(&b, id, (size_t)idlen);
    buf_apps(&b, ",\"ts\":"); buf_json_str(&b, ts, (size_t)tsn);
    buf_apps(&b, ",\"role\":\"assistant\",\"agent\":"); buf_json_str(&b, agent, (size_t)aglen);
    buf_apps(&b, ",\"content\":[");
    int k = 0;
    if (g_st_text.len > 0) {
        buf_apps(&b, "{\"type\":\"text\",\"text\":"); buf_json_str(&b, g_st_text.data, g_st_text.len); buf_push(&b, '}');
        k++;
    }
    if (!is_cancel) {
        for (int i = 0; i < g_st_call_cnt; i++) {
            if (k++ > 0) buf_push(&b, ',');
            buf_apps(&b, "{\"type\":\"tool_use\",\"id\":"); buf_json_strs(&b, g_st_calls[i].id);
            buf_apps(&b, ",\"name\":"); buf_json_strs(&b, g_st_calls[i].name);
            buf_apps(&b, ",\"input\":");
            JVal *iv = j_parse_c(g_st_calls[i].args.data, g_st_calls[i].args.len);
            if (iv && iv->type == J_OBJ) j_encode_buf(iv, &b); else buf_apps(&b, "{}");
            j_free(iv);
            buf_push(&b, '}');
        }
    }
    buf_apps(&b, "],\"stop_reason\":"); buf_json_strs(&b, is_cancel ? "cancelled" : g_st_stop);
    if (!is_cancel && g_st_has_usage) {
        buf_apps(&b, ",\"usage\":{\"in\":"); buf_app_int(&b, g_st_in);
        buf_apps(&b, ",\"out\":"); buf_app_int(&b, g_st_out);
        buf_apps(&b, ",\"cache_read\":"); buf_app_int(&b, g_st_cache); buf_push(&b, '}');
    }
    buf_push(&b, '}');
    sess_append_raw(b.data);
    buf_free(&b);
}

int32_t ta_provider_debug(int32_t is_anth, const char *agent, int32_t aglen,
                          const char *model, int32_t modlen,
                          const char *base_url, int32_t blen,
                          const char *api_key, int32_t klen,
                          const char *reasoning, int32_t rlen,
                          const char *sys_prompt, int32_t splen,
                          const char *user_txt, int32_t ulen) {
    char *ag = dup_slice(agent, aglen);
    char *mod = dup_slice(model, modlen);
    char *base = dup_slice(base_url, blen);
    char *key = dup_slice(api_key, klen);
    char *reas = dup_slice(reasoning, rlen);
    char *sysp = dup_slice(sys_prompt, splen);
    Buf ub; buf_init(&ub, (size_t)ulen + 64);
    buf_apps(&ub, "[{\"type\":\"text\",\"text\":"); buf_json_str(&ub, user_txt, (size_t)ulen); buf_apps(&ub, "}]");
    CMsg m = { 0, ub.data, 0, 1 };
    Buf pay; buf_init(&pay, 4096);
    build_provider_payload(is_anth, *ag ? ag : "coder", mod, sysp, reas, &m, 1, 0, 1024, &pay);
    buf_free(&ub);
    free(ag);

    const char *td = getenv("TMPDIR"); if (!td || !*td) td = "/tmp";
    char tpath[512]; snprintf(tpath, sizeof(tpath), "%s/tinyagent-cobol-XXXXXX", td);
    int tfd = mkstemp(tpath);
    int ok = 0;
    if (tfd >= 0) {
        fchmod(tfd, 0600); close(tfd);
        write_file_mode_c(tpath, pay.data, pay.len, 0600);
        Buf cfg; buf_init(&cfg, 512);
        Buf url; buf_init(&url, 256); buf_apps(&url, base); buf_apps(&url, is_anth ? "/v1/messages" : "/chat/completions");
        Buf auth; buf_init(&auth, 256); buf_apps(&auth, is_anth ? "x-api-key: " : "Authorization: Bearer "); buf_apps(&auth, key);
        Buf atb; buf_init(&atb, 512); buf_push(&atb, '@'); buf_apps(&atb, tpath);
        buf_apps(&cfg, "url = "); curl_quote_c(&cfg, url.data); buf_push(&cfg, '\n');
        buf_apps(&cfg, "header = \"Content-Type: application/json\"\nheader = \"Expect:\"\nheader = ");
        curl_quote_c(&cfg, auth.data); buf_push(&cfg, '\n');
        if (is_anth) buf_apps(&cfg, "header = \"anthropic-version: 2023-06-01\"\n");
        buf_apps(&cfg, "data-binary = "); curl_quote_c(&cfg, atb.data); buf_push(&cfg, '\n');
        buf_free(&url); buf_free(&auth); buf_free(&atb);

        int infd = -1, outfd = -1, errfd = -1;
        pid_t pid = spawn_curl_c(&infd, &outfd, &errfd);
        if (pid > 0) {
            ta_write_fd(infd, cfg.data, (int32_t)cfg.len); close(infd);
            Buf raw; buf_init(&raw, 4096); Buf cerr; buf_init(&cerr, 256); char ch[4096];
            for (;;) { ssize_t n = read(outfd, ch, sizeof(ch)); if (n <= 0) break; buf_app(&raw, ch, (size_t)n); }
            for (;;) { ssize_t n = read(errfd, ch, sizeof(ch)); if (n <= 0) break; buf_app(&cerr, ch, (size_t)n); }
            close(outfd); close(errfd);
            int st = 0; waitpid(pid, &st, 0);
            int ec = WIFEXITED(st) ? WEXITSTATUS(st) : 1;
            if (ec == 0) {
                int hst = 0;
                for (;;) {
                    size_t hlen = 0, boff = 0;
                    if (!find_hdr_end_c(raw.data, raw.len, &hlen, &boff)) break;
                    hst = parse_status_c(raw.data, hlen);
                    size_t rem = raw.len - boff;
                    if (rem > 0) memmove(raw.data, raw.data + boff, rem);
                    raw.len = rem; raw.data[rem] = '\0';
                    if (!(hst >= 100 && hst < 200)) break;
                }
                if (hst >= 200 && hst < 300) {
                    ta_write_fd(2, raw.data, (int32_t)raw.len);
                    if (raw.len == 0 || raw.data[raw.len - 1] != '\n') ta_write_fd(2, "\n", 1);
                    ok = 1;
                } else {
                    Buf eb; buf_init(&eb, 256); extract_err_c(hst, raw.data, raw.len, &eb);
                    ta_write_fd(2, "error: ", 7); ta_write_fd(2, eb.data, (int32_t)eb.len); ta_write_fd(2, "\n", 1);
                    buf_free(&eb);
                }
            } else {
                ta_write_fd(2, "error: curl failed\n", 19);
            }
            buf_free(&raw); buf_free(&cerr);
        }
        buf_free(&cfg); unlink(tpath);
    }
    buf_free(&pay); free(mod); free(base); free(key); free(reas); free(sysp);
    return ok;
}

void ta_replay_transcript(const char *root_ag, int32_t rlen, int32_t use_color) {
    char *rag = dup_slice(root_ag, rlen);
    for (size_t i = 0; i < g_entries_cnt; i++) {
        JVal *e = j_parse_c(g_entries[i], strlen(g_entries[i]));
        if (!e || e->type != J_OBJ) { j_free(e); continue; }
        const char *typ = j_str(e, "type");
        if (strcmp(typ, "message") == 0) {
            const char *role = j_str(e, "role"), *ag = j_str(e, "agent");
            JVal *c = j_get(e, "content");
            if (c && c->type == J_ARR) {
                Buf tb; buf_init(&tb, 128);
                for (size_t b = 0; b < c->count; b++)
                    if (strcmp(j_str(c->items[b], "type"), "text") == 0) buf_apps(&tb, j_str(c->items[b], "text"));
                if (strcmp(role, "user") == 0 && strcmp(ag, rag) == 0) {
                    const char *p = use_color ? "\x1b[1m>\x1b[0m " : "> ";
                    ta_write_fd(1, p, (int32_t)strlen(p));
                    ta_write_fd(1, tb.data, (int32_t)tb.len); ta_write_fd(1, "\n", 1);
                } else if (strcmp(role, "assistant") == 0 && tb.len > 0) {
                    print_prefix_c(*ag ? ag : rag, use_color);
                    ta_write_fd(1, tb.data, (int32_t)tb.len); ta_write_fd(1, "\n", 1);
                }
                buf_free(&tb);
            }
        }
        j_free(e);
    }
    free(rag);
}
