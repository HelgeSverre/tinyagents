/* Small utilities: string builder, UTF-8, time/ids, filesystem, paths. */
#include "tinyagent.h"

/* ---------------------------------------------------------- string builder */

void sb_init(sb *b, Arena *a) {
  b->a = a;
  b->buf = NULL;
  b->len = 0;
  b->cap = 0;
}

void sb_reset(sb *b) { b->len = 0; if (b->buf) b->buf[0] = 0; }

static void sb_ensure(sb *b, size_t need) {
  if (b->cap >= need + 1) return;
  size_t cap = b->cap ? b->cap : 128;
  while (cap < need + 1) cap *= 2;
  b->buf = ar_realloc(b->a, b->buf, b->cap, cap);
  b->cap = cap;
}

void sb_addn(sb *b, const char *s, size_t n) {
  if (!n) {
    sb_ensure(b, b->len);
    b->buf[b->len] = 0;
    return;
  }
  sb_ensure(b, b->len + n);
  memcpy(b->buf + b->len, s, n);
  b->len += n;
  b->buf[b->len] = 0;
}

void sb_adds(sb *b, const char *s) { sb_addn(b, s, strlen(s)); }

void sb_addc(sb *b, char c) {
  sb_ensure(b, b->len + 1);
  b->buf[b->len++] = c;
  b->buf[b->len] = 0;
}

void sb_addf(sb *b, const char *fmt, ...) {
  va_list ap, ap2;
  va_start(ap, fmt);
  va_copy(ap2, ap);
  int n = vsnprintf(NULL, 0, fmt, ap);
  va_end(ap);
  if (n > 0) {
    sb_ensure(b, b->len + (size_t)n);
    vsnprintf(b->buf + b->len, (size_t)n + 1, fmt, ap2);
    b->len += (size_t)n;
  }
  va_end(ap2);
}

char *sb_cstr(sb *b) {
  sb_ensure(b, b->len);
  b->buf[b->len] = 0;
  return b->buf;
}

/* ------------------------------------------------------------------- util */

char *xfmt(Arena *a, const char *fmt, ...) {
  va_list ap, ap2;
  va_start(ap, fmt);
  va_copy(ap2, ap);
  int n = vsnprintf(NULL, 0, fmt, ap);
  va_end(ap);
  if (n < 0) n = 0;
  char *p = ar_alloc(a, (size_t)n + 1);
  vsnprintf(p, (size_t)n + 1, fmt, ap2);
  va_end(ap2);
  return p;
}

int str_starts(const char *s, const char *p) {
  size_t n = strlen(p);
  return strncmp(s, p, n) == 0;
}

int str_ends(const char *s, const char *p) {
  size_t n = strlen(s), m = strlen(p);
  return n >= m && memcmp(s + n - m, p, m) == 0;
}

char *str_dup_arena(Arena *a, const char *s) { return ar_strdup(a, s); }

char *str_trim_dup(Arena *a, const char *s, size_t n) {
  size_t i = 0, j = n;
  while (i < j && isspace((unsigned char)s[i])) i++;
  while (j > i && isspace((unsigned char)s[j - 1])) j--;
  return ar_strndup(a, s + i, j - i);
}

char *str_one_line(Arena *a, const char *s) {
  size_t n = strlen(s);
  char *p = ar_alloc(a, n + 1);
  for (size_t i = 0; i < n; i++)
    p[i] = (s[i] == '\n' || s[i] == '\r') ? ' ' : s[i];
  p[n] = 0;
  return p;
}

char *str_replace_all(Arena *a, const char *s, const char *sub, const char *by) {
  size_t n = strlen(s), m = strlen(sub), bl = strlen(by);
  sb b;
  sb_init(&b, a);
  size_t i = 0;
  while (i < n) {
    if (m && i + m <= n && memcmp(s + i, sub, m) == 0) {
      sb_addn(&b, by, bl);
      i += m;
    } else {
      sb_addc(&b, s[i++]);
    }
  }
  return sb_cstr(&b);
}

int str_contains_ci(const char *hay, const char *needle) {
  size_t hn = strlen(hay), nn = strlen(needle);
  if (nn == 0) return 1;
  for (size_t i = 0; i + nn <= hn; i++) {
    size_t j = 0;
    while (j < nn && tolower((unsigned char)hay[i + j]) ==
                       tolower((unsigned char)needle[j]))
      j++;
    if (j == nn) return 1;
  }
  return 0;
}

size_t str_utf8_len(const char *s) {
  size_t n = strlen(s), i = 0, count = 0;
  while (i < n) {
    uint32_t cp;
    int k = utf8_decode(s, n, i, &cp);
    if (k <= 0) k = 1;
    i += (size_t)k;
    count++;
  }
  return count;
}

char *str_take_chars(Arena *a, const char *s, size_t max_chars) {
  size_t n = strlen(s), i = 0, count = 0;
  while (i < n && count < max_chars) {
    uint32_t cp;
    int k = utf8_decode(s, n, i, &cp);
    if (k <= 0) k = 1;
    i += (size_t)k;
    count++;
  }
  return ar_strndup(a, s, i);
}

char *str_clip_chars(Arena *a, const char *s, size_t max_chars) {
  size_t n = strlen(s), i = 0, count = 0;
  while (i < n && count < max_chars) {
    uint32_t cp;
    int k = utf8_decode(s, n, i, &cp);
    if (k <= 0) k = 1;
    i += (size_t)k;
    count++;
  }
  if (i >= n) return ar_strdup(a, s);
  char *p = ar_alloc(a, i + 4);
  memcpy(p, s, i);
  memcpy(p + i, "\xe2\x80\xa6", 3);
  p[i + 3] = 0;
  return p;
}

char *str_clip_total(Arena *a, const char *s, size_t max_chars) {
  if (str_utf8_len(s) <= max_chars) return ar_strdup(a, s);
  char *head = str_take_chars(a, s, max_chars - 1);
  return xfmt(a, "%s\xe2\x80\xa6", head);
}

int count_lines(const char *s) {
  int n = 0;
  size_t len = strlen(s);
  for (size_t i = 0; i < len; i++)
    if (s[i] == '\n') n++;
  if (len > 0 && s[len - 1] != '\n') n++;
  return n;
}

const char *first_line_ptr(const char *s) { return s; }

char *after_first_line(Arena *a, const char *s) {
  const char *p = strchr(s, '\n');
  return ar_strdup(a, p ? p + 1 : "");
}

char *before_last_line(Arena *a, const char *s) {
  size_t n = strlen(s);
  const char *p = NULL;
  for (size_t i = 0; i < n; i++)
    if (s[i] == '\n') p = s + i;
  return p ? ar_strndup(a, s, (size_t)(p - s) + 1) : ar_strdup(a, "");
}

char *shell_quote(Arena *a, const char *s) {
  sb b;
  sb_init(&b, a);
  sb_addc(&b, '\'');
  for (const char *p = s; *p; p++) {
    if (*p == '\'')
      sb_adds(&b, "'\\''");
    else
      sb_addc(&b, *p);
  }
  sb_addc(&b, '\'');
  return sb_cstr(&b);
}

char *base_name(Arena *a, const char *path) {
  const char *p = strrchr(path, '/');
  return ar_strdup(a, p ? p + 1 : path);
}

/* ------------------------------------------------------------------- UTF-8 */

int utf8_decode(const char *s, size_t len, size_t i, uint32_t *cp) {
  if (i >= len) return 0;
  unsigned char c = (unsigned char)s[i];
  if (c < 0x80) {
    *cp = c;
    return 1;
  }
  int need;
  uint32_t v;
  if ((c & 0xE0) == 0xC0) {
    need = 1;
    v = c & 0x1F;
  } else if ((c & 0xF0) == 0xE0) {
    need = 2;
    v = c & 0x0F;
  } else if ((c & 0xF8) == 0xF0) {
    need = 3;
    v = c & 0x07;
  } else {
    return -1;
  }
  if (i + (size_t)need >= len) return -2; /* incomplete sequence */
  for (int k = 1; k <= need; k++) {
    unsigned char cc = (unsigned char)s[i + (size_t)k];
    if ((cc & 0xC0) != 0x80) return -1;
    v = (v << 6) | (cc & 0x3F);
  }
  *cp = v;
  return need + 1;
}

int utf8_encode(uint32_t cp, char out[4]) {
  if (cp < 0x80) {
    out[0] = (char)cp;
    return 1;
  } else if (cp < 0x800) {
    out[0] = (char)(0xC0 | (cp >> 6));
    out[1] = (char)(0x80 | (cp & 0x3F));
    return 2;
  } else if (cp < 0x10000) {
    out[0] = (char)(0xE0 | (cp >> 12));
    out[1] = (char)(0x80 | ((cp >> 6) & 0x3F));
    out[2] = (char)(0x80 | (cp & 0x3F));
    return 3;
  } else {
    out[0] = (char)(0xF0 | (cp >> 18));
    out[1] = (char)(0x80 | ((cp >> 12) & 0x3F));
    out[2] = (char)(0x80 | ((cp >> 6) & 0x3F));
    out[3] = (char)(0x80 | (cp & 0x3F));
    return 4;
  }
}

int utf8_width(uint32_t cp) {
  static const uint32_t wide[][2] = {
      {0x1100, 0x115F},   {0x2E80, 0x303E},   {0x3041, 0x33FF},
      {0x3400, 0x4DBF},   {0x4E00, 0x9FFF},   {0xA000, 0xA4CF},
      {0xAC00, 0xD7A3},   {0xF900, 0xFAFF},   {0xFE30, 0xFE4F},
      {0xFF00, 0xFF60},   {0xFFE0, 0xFFE6},   {0x1F300, 0x1F64F},
      {0x1F900, 0x1F9FF}, {0x20000, 0x3FFFD},
  };
  static const uint32_t zero[][2] = {
      {0x0300, 0x036F}, {0x200B, 0x200F}, {0xFE00, 0xFE0F}};
  for (size_t i = 0; i < sizeof(wide) / sizeof(wide[0]); i++)
    if (cp >= wide[i][0] && cp <= wide[i][1]) return 2;
  for (size_t i = 0; i < sizeof(zero) / sizeof(zero[0]); i++)
    if (cp >= zero[i][0] && cp <= zero[i][1]) return 0;
  return 1;
}

/* --------------------------------------------------------------- time/ids */

void iso_now(char out[32]) {
  struct timespec ts;
  clock_gettime(CLOCK_REALTIME, &ts);
  struct tm tm;
  gmtime_r(&ts.tv_sec, &tm);
  long ms = ts.tv_nsec / 1000000;
  snprintf(out, 32, "%04d-%02d-%02dT%02d:%02d:%02d.%03ldZ",
           tm.tm_year + 1900, tm.tm_mon + 1, tm.tm_mday, tm.tm_hour, tm.tm_min,
           tm.tm_sec, ms);
}

static void random_bytes(void *buf, size_t n) {
  int fd = open("/dev/urandom", O_RDONLY);
  size_t got = 0;
  if (fd >= 0) {
    while (got < n) {
      ssize_t r = read(fd, (char *)buf + got, n - got);
      if (r <= 0) break;
      got += (size_t)r;
    }
    close(fd);
  }
  if (got < n) {
    static int seeded;
    if (!seeded) {
      seeded = 1;
      srand((unsigned)(time(NULL) ^ getpid()));
    }
    for (size_t i = got; i < n; i++) ((unsigned char *)buf)[i] = (unsigned char)rand();
  }
}

void ulid_new(char out[27]) {
  static const char *crock = "0123456789ABCDEFGHJKMNPQRSTVWXYZ";
  struct timespec ts;
  clock_gettime(CLOCK_REALTIME, &ts);
  uint64_t ms = (uint64_t)ts.tv_sec * 1000u + (uint64_t)(ts.tv_nsec / 1000000);
  for (int i = 0; i < 10; i++)
    out[i] = crock[(ms >> (5 * (9 - i))) & 31];
  unsigned char rnd[10];
  random_bytes(rnd, sizeof rnd);
  unsigned bitpos = 0;
  for (int c = 0; c < 16; c++) {
    unsigned v = 0;
    for (int b = 0; b < 5; b++) {
      unsigned bit = (rnd[bitpos / 8] >> (7 - (bitpos % 8))) & 1;
      bitpos++;
      v = (v << 1) | bit;
    }
    out[10 + c] = crock[v];
  }
  out[26] = 0;
}

void uuid_v4(char out[37]) {
  unsigned char b[16];
  random_bytes(b, sizeof b);
  b[6] = (unsigned char)((b[6] & 0x0F) | 0x40);
  b[8] = (unsigned char)((b[8] & 0x3F) | 0x80);
  snprintf(out, 37,
           "%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-%02x%02x%02x%02x%02x%02x",
           b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10],
           b[11], b[12], b[13], b[14], b[15]);
}

/* ------------------------------------------------------------- filesystem */

const char *home_dir(void) {
  const char *h = getenv("HOME");
  if (h && *h) return h;
  return "/tmp";
}

char *tinyagent_dir(Arena *a) { return xfmt(a, "%s/.tinyagent", home_dir()); }

char *sessions_dir(Arena *a) {
  return xfmt(a, "%s/.tinyagent/sessions", home_dir());
}

void mkdir_p(const char *path, mode_t perm) {
  if (!path || !*path) return;
  struct stat st;
  if (stat(path, &st) == 0) {
    if (S_ISDIR(st.st_mode)) return;
    return;
  }
  char *copy = strdup(path);
  if (!copy) return;
  size_t n = strlen(copy);
  while (n > 1 && copy[n - 1] == '/') copy[--n] = 0;
  for (char *p = copy + 1; *p; p++) {
    if (*p == '/') {
      *p = 0;
      mkdir(copy, perm);
      *p = '/';
    }
  }
  mkdir(copy, perm);
  free(copy);
}

void ensure_sessions_dir(void) {
  char *base = tinyagent_dir(g_arena);
  char *sess = sessions_dir(g_arena);
  mkdir_p(base, 0700);
  mkdir_p(sess, 0700);
  chmod(base, 0700);
  chmod(sess, 0700);
}

char *read_file(Arena *a, const char *path, size_t *len) {
  int fd = open(path, O_RDONLY);
  if (fd < 0) return NULL;
  sb b;
  sb_init(&b, a);
  char chunk[8192];
  for (;;) {
    ssize_t n = read(fd, chunk, sizeof chunk);
    if (n < 0) {
      if (errno == EINTR) continue;
      close(fd);
      return NULL;
    }
    if (n == 0) break;
    sb_addn(&b, chunk, (size_t)n);
  }
  close(fd);
  if (len) *len = b.len;
  return sb_cstr(&b);
}

int write_file(const char *path, const char *data, size_t len, mode_t perm) {
  char *copy = strdup(path);
  if (!copy) return -1;
  char *slash = strrchr(copy, '/');
  if (slash && slash != copy) {
    *slash = 0;
    mkdir_p(copy, 0700);
  }
  free(copy);
  int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, perm);
  if (fd < 0) return -1;
  size_t off = 0;
  while (off < len) {
    ssize_t n = write(fd, data + off, len - off);
    if (n < 0) {
      if (errno == EINTR) continue;
      close(fd);
      return -1;
    }
    off += (size_t)n;
  }
  if (close(fd) != 0) return -1;
  return 0;
}

int append_line(const char *path, const char *line) {
  int fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0600);
  if (fd < 0) return -1;
  size_t n = strlen(line);
  size_t off = 0;
  while (off < n) {
    ssize_t w = write(fd, line + off, n - off);
    if (w < 0) {
      if (errno == EINTR) continue;
      close(fd);
      return -1;
    }
    off += (size_t)w;
  }
  if (write(fd, "\n", 1) != 1) {
    close(fd);
    return -1;
  }
  close(fd);
  return 0;
}

int path_exists(const char *path) {
  struct stat st;
  return stat(path, &st) == 0;
}

int path_is_dir(const char *path) {
  struct stat st;
  return stat(path, &st) == 0 && S_ISDIR(st.st_mode);
}

char *git_branch(Arena *a) {
  FILE *f = popen(
      "git symbolic-ref --short -q HEAD 2>/dev/null || "
      "git rev-parse --short HEAD 2>/dev/null",
      "r");
  if (!f) return NULL;
  char buf[512];
  char *line = fgets(buf, sizeof buf, f);
  int status = pclose(f);
  if (!line || status != 0) return NULL;
  size_t n = strlen(line);
  while (n > 0 && (line[n - 1] == '\n' || line[n - 1] == '\r')) line[--n] = 0;
  if (!n) return NULL;
  return ar_strdup(a, line);
}

char *home_shorten(Arena *a, const char *path) {
  const char *h = home_dir();
  size_t hl = strlen(h);
  if (strcmp(path, h) == 0) return ar_strdup(a, "~");
  if (str_starts(path, h) && path[hl] == '/')
    return xfmt(a, "~%s", path + hl);
  return ar_strdup(a, path);
}

void die_usage(const char *fmt, ...) {
  va_list ap;
  va_start(ap, fmt);
  fputs("tinyagent: ", stderr);
  vfprintf(stderr, fmt, ap);
  fputc('\n', stderr);
  va_end(ap);
  exit(2);
}
