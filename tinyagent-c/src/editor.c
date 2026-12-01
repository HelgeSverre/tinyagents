/* The prompt line editor (SPEC → Prompt line editor). Used only when stdin
 * and stdout are both TTYs. It owns exactly one row: raw mode is entered for
 * the duration of read(), left for every turn, and restored exactly on exit. */
#include "tinyagent.h"

typedef enum {
  K_INSERT,
  K_BACKSPACE,
  K_DELETE,
  K_CTRL_D,
  K_LEFT,
  K_RIGHT,
  K_WORD_LEFT,
  K_WORD_RIGHT,
  K_HOME,
  K_END,
  K_KILL_START,
  K_KILL_END,
  K_KILL_WORD,
  K_UP,
  K_DOWN,
  K_CLEAR,
  K_INTERRUPT,
  K_ENTER,
  K_IGNORED,
  K_EOF
} Key;

typedef struct {
  uint32_t *v;
  size_t n, cap, pos;
  int recalled; /* index into history, -1 = live buffer */
  uint32_t *draft;
  size_t draft_n;
  uint32_t *ins;
  size_t ins_n;
} Line;

static Arena *ed_arena;
static Arena *ui_arena;
static Arena *key_arena;
static StatusFn status_fn;

static char **history;
static size_t hist_n, hist_cap;

void editor_reset(void) {
  hist_n = 0;
}

void editor_set_status_fn(StatusFn fn) { status_fn = fn; }

/* ------------------------------------------------------------ terminal I/O */

static int read_byte(int timeout_ms, unsigned char *out) {
  for (;;) {
    if (timeout_ms >= 0) {
      fd_set rf;
      FD_ZERO(&rf);
      FD_SET(STDIN_FILENO, &rf);
      struct timeval tv;
      tv.tv_sec = timeout_ms / 1000;
      tv.tv_usec = (timeout_ms % 1000) * 1000;
      int r = select(STDIN_FILENO + 1, &rf, NULL, NULL, &tv);
      if (r == 0) return 0;
      if (r < 0) {
        if (errno == EINTR) continue;
        return -1;
      }
    }
    ssize_t n = read(STDIN_FILENO, out, 1);
    if (n == 1) return 1;
    if (n == 0) return -1;
    if (errno == EINTR) continue;
    return -1;
  }
}

static int read_byte_blocking(unsigned char *out) {
  for (;;) {
    int r = read_byte(-1, out);
    if (r != 0) return r;
  }
}

/* --------------------------------------------------------------- key input */

static uint32_t pending_cp;
static uint32_t *pending_paste;
static size_t pending_paste_n;

/* Decode one UTF-8 character whose lead byte has been read. Continuation
 * bytes wait for as long as they take. Invalid sequences are swallowed. */
static Key read_utf8(unsigned char lead) {
  int need;
  if ((lead & 0xE0) == 0xC0)
    need = 1;
  else if ((lead & 0xF0) == 0xE0)
    need = 2;
  else if ((lead & 0xF8) == 0xF0)
    need = 3;
  else
    return K_IGNORED;
  char buf[4];
  buf[0] = (char)lead;
  for (int i = 1; i <= need; i++) {
    unsigned char c;
    if (read_byte_blocking(&c) != 1) return K_EOF;
    if ((c & 0xC0) != 0x80) return K_IGNORED;
    buf[i] = (char)c;
  }
  uint32_t cp;
  if (utf8_decode(buf, (size_t)need + 1, 0, &cp) != need + 1) return K_IGNORED;
  pending_cp = cp;
  return K_INSERT;
}

static Key read_csi(void) {
  char buf[32];
  size_t n = 0;
  for (;;) {
    unsigned char c;
    if (read_byte(100, &c) != 1) return K_IGNORED;
    if (c >= 0x20 && c <= 0x3F) {
      if (n + 1 < sizeof buf) buf[n++] = (char)c;
      continue;
    }
    if (c >= 0x40 && c <= 0x7E) {
      if (n + 1 < sizeof buf) buf[n++] = (char)c;
      buf[n] = 0;
      break;
    }
    return K_IGNORED;
  }
  if (!strcmp(buf, "D")) return K_LEFT;
  if (!strcmp(buf, "C")) return K_RIGHT;
  if (!strcmp(buf, "1;5D")) return K_WORD_LEFT;
  if (!strcmp(buf, "1;5C")) return K_WORD_RIGHT;
  if (!strcmp(buf, "H") || !strcmp(buf, "1~") || !strcmp(buf, "7~"))
    return K_HOME;
  if (!strcmp(buf, "F") || !strcmp(buf, "4~") || !strcmp(buf, "8~"))
    return K_END;
  if (!strcmp(buf, "3~")) return K_DELETE;
  if (!strcmp(buf, "A")) return K_UP;
  if (!strcmp(buf, "B")) return K_DOWN;
  if (!strcmp(buf, "200~")) {
    /* Bracketed paste: capture until ESC[201~. CR/LF/Tab become spaces,
     * other control characters are dropped. */
    arena_reset(key_arena);
    sb p;
    sb_init(&p, key_arena);
    size_t matched = 0;
    static const char stop[] = "\x1b[201~";
    for (;;) {
      unsigned char c;
      if (read_byte_blocking(&c) != 1) break;
      sb_addc(&p, (char)c);
      if ((char)c == stop[matched]) {
        matched++;
        if (matched == sizeof stop - 1) {
          p.len -= matched;
          p.buf[p.len] = 0;
          break;
        }
      } else {
        matched = ((char)c == stop[0]) ? 1 : 0;
      }
    }
    /* Convert to codepoints and keep them for insertion. */
    size_t cp_n = 0;
    uint32_t *cps = ar_alloc(key_arena, (p.len + 1) * sizeof(uint32_t));
    size_t i = 0;
    while (i < p.len) {
      uint32_t cp;
      int k = utf8_decode(p.buf, p.len, i, &cp);
      if (k <= 0) {
        i++;
        continue;
      }
      i += (size_t)k;
      if (cp == 0x0D || cp == 0x0A || cp == 0x09)
        cp = 0x20;
      else if (cp < 0x20 || cp == 0x7F)
        continue;
      cps[cp_n++] = cp;
    }
    pending_paste = cps;
    pending_paste_n = cp_n;
    return K_INSERT;
  }
  return K_IGNORED;
}

static Key read_escape(void) {
  unsigned char c;
  if (read_byte(50, &c) != 1) return K_IGNORED; /* lone ESC */
  if (c == '[') return read_csi();
  if (c == 'O') {
    if (read_byte(100, &c) != 1) return K_IGNORED;
    switch (c) {
      case 'D': return K_LEFT;
      case 'C': return K_RIGHT;
      case 'H': return K_HOME;
      case 'F': return K_END;
      case 'A': return K_UP;
      case 'B': return K_DOWN;
      default: return K_IGNORED;
    }
  }
  if (c == 'b') return K_WORD_LEFT;
  if (c == 'f') return K_WORD_RIGHT;
  return K_IGNORED;
}

static Key read_key(void) {
  unsigned char c;
  int r = read_byte_blocking(&c);
  if (r != 1) return K_EOF;
  switch (c) {
    case 0x1B: return read_escape();
    case 0x7F:
    case 0x08: return K_BACKSPACE;
    case 0x04: return K_CTRL_D;
    case 0x02: return K_LEFT;
    case 0x06: return K_RIGHT;
    case 0x01: return K_HOME;
    case 0x05: return K_END;
    case 0x15: return K_KILL_START;
    case 0x0B: return K_KILL_END;
    case 0x17: return K_KILL_WORD;
    case 0x10: return K_UP;
    case 0x0E: return K_DOWN;
    case 0x0C: return K_CLEAR;
    case 0x03: return K_INTERRUPT;
    case 0x0D:
    case 0x0A: return K_ENTER;
    default:
      if (c < 0x20) return K_IGNORED;
      if (c < 0x80) {
        pending_cp = c;
        return K_INSERT;
      }
      return read_utf8(c);
  }
}

/* -------------------------------------------------------------- line state */

static void line_reserve(Line *l, size_t need) {
  if (l->cap >= need) return;
  size_t cap = l->cap ? l->cap : 32;
  while (cap < need) cap *= 2;
  l->v = ar_realloc(ed_arena, l->v, l->cap * sizeof(uint32_t),
                    cap * sizeof(uint32_t));
  l->cap = cap;
}

static void line_insert(Line *l, size_t at, const uint32_t *cps, size_t n) {
  if (n == 0) return;
  line_reserve(l, l->n + n);
  memmove(l->v + at + n, l->v + at, (l->n - at) * sizeof(uint32_t));
  memcpy(l->v + at, cps, n * sizeof(uint32_t));
  l->n += n;
  l->pos = at + n;
}

static void line_delete(Line *l, size_t from, size_t to) {
  if (to > l->n) to = l->n;
  if (from >= to) return;
  memmove(l->v + from, l->v + to, (l->n - to) * sizeof(uint32_t));
  l->n -= to - from;
  if (l->pos > l->n) l->pos = l->n;
  if (l->pos > from) l->pos = from;
}

static int is_space(uint32_t cp) { return cp == 0x20; }

/* Skip spaces, then non-spaces, in direction d (-1 or +1). */
static size_t word_edge(Line *l, size_t i, int d) {
  size_t j = i;
  if (d < 0) {
    while (j > 0 && is_space(l->v[j - 1])) j--;
    while (j > 0 && !is_space(l->v[j - 1])) j--;
  } else {
    while (j < l->n && is_space(l->v[j])) j++;
    while (j < l->n && !is_space(l->v[j])) j++;
  }
  return j;
}

static void line_set(Line *l, const uint32_t *cps, size_t n) {
  line_reserve(l, n);
  if (n) memcpy(l->v, cps, n * sizeof(uint32_t));
  l->n = n;
  l->pos = n;
}

static size_t utf8_to_cps(Arena *a, const char *s, uint32_t **out) {
  size_t n = strlen(s);
  uint32_t *cps = ar_alloc(a, (n + 1) * sizeof(uint32_t));
  size_t count = 0, i = 0;
  while (i < n) {
    uint32_t cp;
    int k = utf8_decode(s, n, i, &cp);
    if (k <= 0) {
      i++;
      continue;
    }
    cps[count++] = cp;
    i += (size_t)k;
  }
  *out = cps;
  return count;
}

static void recall(Line *l, int idx) {
  if (l->recalled < 0 && idx >= 0) {
    l->draft_n = l->n;
    l->draft = ar_alloc(ed_arena, (l->n + 1) * sizeof(uint32_t));
    if (l->n) memcpy(l->draft, l->v, l->n * sizeof(uint32_t));
  }
  l->recalled = idx;
  if (idx >= 0 && (size_t)idx < hist_n) {
    uint32_t *cps;
    size_t n = utf8_to_cps(ed_arena, history[idx], &cps);
    line_set(l, cps, n);
  } else {
    line_set(l, l->draft, l->draft_n);
  }
}

/* ------------------------------------------------------------------ redraw */

static size_t span_width(const uint32_t *v, size_t a, size_t b) {
  size_t w = 0;
  for (size_t i = a; i < b; i++) w += (size_t)utf8_width(v[i]);
  return w;
}

static void out_str(const char *s) {
  fputs(s, stdout);
  fflush(stdout);
}

static void encode_slice(sb *out, const uint32_t *v, size_t a, size_t end) {
  for (size_t i = a; i < end; i++) {
    char enc[4];
    int k = utf8_encode(v[i], enc);
    sb_addn(out, enc, (size_t)k);
  }
}

static void redraw(Line *l) {
  arena_reset(ui_arena);
  int cols = term_cols();
  if (cols <= 0) cols = 80;
  const int p = 2;
  size_t start = 0;
  while (start < l->pos &&
         p + (int)span_width(l->v, start, l->pos) >= cols)
    start++;
  size_t end = l->n;
  while (end > start && p + (int)span_width(l->v, start, end) > cols) end--;
  int col = p + (int)span_width(l->v, start, l->pos);
  sb b;
  sb_init(&b, ui_arena);
  sb_adds(&b, "\r");
  sb_adds(&b, render_prompt_styled(ui_arena));
  encode_slice(&b, l->v, start, end);
  sb_adds(&b, "\x1b[0K");
  sb_adds(&b, "\r");
  if (col > 0) sb_addf(&b, "\x1b[%dC", col);
  out_str(sb_cstr(&b));
}

/* The whole buffer, unscrolled (submit and Ctrl-C). */
static void draw_full(Line *l) {
  arena_reset(ui_arena);
  sb b;
  sb_init(&b, ui_arena);
  sb_adds(&b, "\r");
  sb_adds(&b, render_prompt_styled(ui_arena));
  encode_slice(&b, l->v, 0, l->n);
  sb_adds(&b, "\x1b[0K");
  out_str(sb_cstr(&b));
}

/* ------------------------------------------------------------------- input */

static char *line_to_trimmed(Line *l) {
  sb b;
  sb_init(&b, ed_arena);
  encode_slice(&b, l->v, 0, l->n);
  return str_trim_dup(g_arena, sb_cstr(&b), b.len);
}

char *editor_read_line(void) {
  if (!ed_arena) {
    ed_arena = arena_new(8192);
    ui_arena = arena_new(8192);
    key_arena = arena_new(8192);
  }
  arena_reset(ed_arena);
  Line l;
  memset(&l, 0, sizeof l);
  l.recalled = -1;

  term_enter_raw();
  redraw(&l);

  for (;;) {
    Key k = read_key();
    if (k == K_EOF) {
      term_restore();
      return NULL;
    }
    if (k == K_CTRL_D && l.n == 0) {
      term_restore();
      return NULL;
    }
    if (k == K_ENTER) {
      draw_full(&l);
      out_str("\r\n");
      term_leave_for_turn();
      char *text = line_to_trimmed(&l);
      if (*text &&
          (hist_n == 0 || strcmp(history[0], text) != 0)) {
        if (hist_n == hist_cap) {
          hist_cap = hist_cap ? hist_cap * 2 : 16;
          history = realloc(history, hist_cap * sizeof(char *));
        }
        memmove(history + 1, history, hist_n * sizeof(char *));
        history[0] = text;
        hist_n++;
      }
      return text;
    }
    if (k == K_INTERRUPT) {
      draw_full(&l);
      out_str("^C\r\n");
      l.n = l.pos = 0;
      l.recalled = -1;
      l.draft_n = 0;
      redraw(&l);
      continue;
    }
    if (k == K_CLEAR) {
      out_str("\x1b[H\x1b[2J");
      if (status_fn) {
        arena_reset(ui_arena);
        out_str(status_fn(ui_arena));
      }
      out_str("\r\n");
      redraw(&l);
      continue;
    }

    switch (k) {
      case K_INSERT: {
        if (pending_paste) {
          line_insert(&l, l.pos, pending_paste, pending_paste_n);
          pending_paste = NULL;
          pending_paste_n = 0;
        } else {
          line_insert(&l, l.pos, &pending_cp, 1);
        }
        break;
      }
      case K_BACKSPACE:
        if (l.pos > 0) line_delete(&l, l.pos - 1, l.pos);
        break;
      case K_DELETE:
      case K_CTRL_D:
        if (l.pos < l.n) line_delete(&l, l.pos, l.pos + 1);
        break;
      case K_LEFT:
        if (l.pos > 0) l.pos--;
        break;
      case K_RIGHT:
        if (l.pos < l.n) l.pos++;
        break;
      case K_WORD_LEFT: l.pos = word_edge(&l, l.pos, -1); break;
      case K_WORD_RIGHT: l.pos = word_edge(&l, l.pos, 1); break;
      case K_HOME: l.pos = 0; break;
      case K_END: l.pos = l.n; break;
      case K_KILL_START:
        line_delete(&l, 0, l.pos);
        l.pos = 0;
        break;
      case K_KILL_END: line_delete(&l, l.pos, l.n); break;
      case K_KILL_WORD:
        line_delete(&l, word_edge(&l, l.pos, -1), l.pos);
        break;
      case K_UP: {
        int next = l.recalled < 0 ? 0 : l.recalled + 1;
        if ((size_t)next < hist_n) recall(&l, next);
        break;
      }
      case K_DOWN:
        if (l.recalled == 0)
          recall(&l, -1);
        else if (l.recalled > 0)
          recall(&l, l.recalled - 1);
        break;
      case K_IGNORED:
      default:
        break;
    }
    redraw(&l);
  }
}
