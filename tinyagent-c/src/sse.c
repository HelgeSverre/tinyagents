/* Line-framed SSE parser. Feed raw bytes; dispatch one event per blank line.
 * `event:` sets the name, `data:` lines are joined with '\n'; comments and
 * other fields are ignored (SPEC → Providers → SSE). */
#include "tinyagent.h"

void sse_init(Sse *s, Arena *a,
              void (*on_event)(const char *, const char *, void *), void *ud) {
  memset(s, 0, sizeof *s);
  sb_init(&s->buf, a);
  sb_init(&s->data, a);
  s->event[0] = 0;
  s->on_event = on_event;
  s->ud = ud;
}

static void dispatch(Sse *s) {
  if (s->has_data || s->has_event) {
    if (s->on_event)
      s->on_event(s->has_event ? s->event : NULL, sb_cstr(&s->data), s->ud);
  }
  s->has_data = 0;
  s->has_event = 0;
  sb_reset(&s->data);
  s->event[0] = 0;
}

static void process_line(Sse *s, const char *line, size_t n) {
  if (n == 0) {
    dispatch(s);
    return;
  }
  if (line[0] == ':') return;
  const char *colon = memchr(line, ':', n);
  if (!colon) return;
  size_t flen = (size_t)(colon - line);
  const char *val = colon + 1;
  size_t vlen = n - flen - 1;
  if (vlen > 0 && *val == ' ') {
    val++;
    vlen--;
  }
  if (flen == 5 && memcmp(line, "event", 5) == 0) {
    size_t k = vlen < sizeof s->event - 1 ? vlen : sizeof s->event - 1;
    memcpy(s->event, val, k);
    s->event[k] = 0;
    s->has_event = 1;
  } else if (flen == 4 && memcmp(line, "data", 4) == 0) {
    if (s->has_data) sb_addc(&s->data, '\n');
    sb_addn(&s->data, val, vlen);
    s->has_data = 1;
  }
}

void sse_feed(Sse *s, const char *chunk, size_t n) {
  sb_addn(&s->buf, chunk, n);
  size_t start = 0;
  for (size_t i = 0; i < s->buf.len; i++) {
    if (s->buf.buf[i] != '\n') continue;
    size_t end = i;
    if (end > start && s->buf.buf[end - 1] == '\r') end--;
    process_line(s, s->buf.buf + start, end - start);
    start = i + 1;
  }
  if (start > 0) {
    memmove(s->buf.buf, s->buf.buf + start, s->buf.len - start);
    s->buf.len -= start;
    s->buf.buf[s->buf.len] = 0;
  }
}
