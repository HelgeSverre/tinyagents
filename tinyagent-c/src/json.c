/* Hand-rolled JSON codec. Objects keep insertion order. The parser is a
 * straightforward recursive descent over a NUL-terminated buffer; it never
 * copies input except into arena-owned decoded strings. This is the only
 * JSON implementation in the process — no cJSON, no jansson. */
#include "tinyagent.h"

typedef struct {
  Arena *a;
  const char *s;
  size_t n, i;
  int err;
} P;

static jval *parse_value(P *p);

static jval *jalloc(P *p, jtype t) {
  jval *v = ar_zalloc(p->a, sizeof(jval));
  v->t = t;
  return v;
}

static void skip_ws(P *p) {
  while (p->i < p->n) {
    char c = p->s[p->i];
    if (c == ' ' || c == '\t' || c == '\n' || c == '\r')
      p->i++;
    else
      break;
  }
}

static int hexval(char c) {
  if (c >= '0' && c <= '9') return c - '0';
  if (c >= 'a' && c <= 'f') return c - 'a' + 10;
  if (c >= 'A' && c <= 'F') return c - 'A' + 10;
  return -1;
}

/* Decode a JSON string body starting at p->i (just past the opening quote). */
static char *parse_string_raw(P *p, size_t *outlen) {
  sb b;
  sb_init(&b, p->a);
  while (p->i < p->n) {
    unsigned char c = (unsigned char)p->s[p->i++];
    if (c == '"') {
      if (outlen) *outlen = b.len;
      return sb_cstr(&b);
    }
    if (c == '\\') {
      if (p->i >= p->n) {
        p->err = 1;
        return NULL;
      }
      char e = p->s[p->i++];
      switch (e) {
        case '"': sb_addc(&b, '"'); break;
        case '\\': sb_addc(&b, '\\'); break;
        case '/': sb_addc(&b, '/'); break;
        case 'b': sb_addc(&b, '\b'); break;
        case 'f': sb_addc(&b, '\f'); break;
        case 'n': sb_addc(&b, '\n'); break;
        case 'r': sb_addc(&b, '\r'); break;
        case 't': sb_addc(&b, '\t'); break;
        case 'u': {
          if (p->i + 4 > p->n) {
            p->err = 1;
            return NULL;
          }
          int v = 0;
          for (int k = 0; k < 4; k++) {
            int h = hexval(p->s[p->i + (size_t)k]);
            if (h < 0) {
              p->err = 1;
              return NULL;
            }
            v = v * 16 + h;
          }
          p->i += 4;
          uint32_t cp = (uint32_t)v;
          if (cp >= 0xD800 && cp <= 0xDBFF && p->i + 6 <= p->n &&
              p->s[p->i] == '\\' && p->s[p->i + 1] == 'u') {
            int lo = 0;
            for (int k = 0; k < 4; k++) {
              int h = hexval(p->s[p->i + 2 + (size_t)k]);
              if (h < 0) {
                lo = -1;
                break;
              }
              lo = lo * 16 + h;
            }
            if (lo >= 0xDC00 && lo <= 0xDFFF) {
              p->i += 6;
              cp = 0x10000 + (((cp - 0xD800) << 10) | ((uint32_t)lo - 0xDC00));
            }
          }
          char enc[4];
          int k = utf8_encode(cp, enc);
          sb_addn(&b, enc, (size_t)k);
          break;
        }
        default:
          p->err = 1;
          return NULL;
      }
    } else if (c < 0x20) {
      p->err = 1;
      return NULL;
    } else {
      sb_addc(&b, (char)c);
    }
  }
  p->err = 1;
  return NULL;
}

static jval *parse_string(P *p) {
  size_t len = 0;
  char *s = parse_string_raw(p, &len);
  if (!s) return NULL;
  jval *v = jalloc(p, JSTR);
  v->u.str.s = s;
  v->u.str.n = len;
  return v;
}

static jval *parse_number(P *p) {
  size_t start = p->i;
  while (p->i < p->n) {
    char c = p->s[p->i];
    if ((c >= '0' && c <= '9') || c == '-' || c == '+' || c == '.' || c == 'e' ||
        c == 'E')
      p->i++;
    else
      break;
  }
  if (p->i == start) {
    p->err = 1;
    return NULL;
  }
  char tmp[64];
  size_t len = p->i - start;
  if (len >= sizeof tmp) len = sizeof tmp - 1;
  memcpy(tmp, p->s + start, len);
  tmp[len] = 0;
  char *end = NULL;
  double d = strtod(tmp, &end);
  if (!end || *end) {
    p->err = 1;
    return NULL;
  }
  jval *v = jalloc(p, JNUM);
  v->u.n = d;
  return v;
}

static jval *parse_array(P *p) {
  jval *v = jalloc(p, JARR);
  size_t cap = 0;
  skip_ws(p);
  if (p->i < p->n && p->s[p->i] == ']') {
    p->i++;
    return v;
  }
  for (;;) {
    jval *item = parse_value(p);
    if (!item) return NULL;
    if (v->u.arr.n == cap) {
      size_t ncap = cap ? cap * 2 : 4;
      v->u.arr.v = ar_realloc(p->a, v->u.arr.v, cap * sizeof(jval *),
                              ncap * sizeof(jval *));
      cap = ncap;
    }
    v->u.arr.v[v->u.arr.n++] = item;
    skip_ws(p);
    if (p->i >= p->n) {
      p->err = 1;
      return NULL;
    }
    if (p->s[p->i] == ',') {
      p->i++;
      continue;
    }
    if (p->s[p->i] == ']') {
      p->i++;
      return v;
    }
    p->err = 1;
    return NULL;
  }
}

static jval *parse_object(P *p) {
  jval *v = jalloc(p, JOBJ);
  size_t cap = 0;
  skip_ws(p);
  if (p->i < p->n && p->s[p->i] == '}') {
    p->i++;
    return v;
  }
  for (;;) {
    skip_ws(p);
    if (p->i >= p->n || p->s[p->i] != '"') {
      p->err = 1;
      return NULL;
    }
    p->i++;
    size_t klen = 0;
    char *k = parse_string_raw(p, &klen);
    if (!k) return NULL;
    skip_ws(p);
    if (p->i >= p->n || p->s[p->i] != ':') {
      p->err = 1;
      return NULL;
    }
    p->i++;
    jval *item = parse_value(p);
    if (!item) return NULL;
    if (v->u.obj.n == cap) {
      size_t ncap = cap ? cap * 2 : 4;
      v->u.obj.k = ar_realloc(p->a, v->u.obj.k, cap * sizeof(char *),
                              ncap * sizeof(char *));
      v->u.obj.v = ar_realloc(p->a, v->u.obj.v, cap * sizeof(jval *),
                              ncap * sizeof(jval *));
      cap = ncap;
    }
    v->u.obj.k[v->u.obj.n] = k;
    v->u.obj.v[v->u.obj.n] = item;
    v->u.obj.n++;
    skip_ws(p);
    if (p->i >= p->n) {
      p->err = 1;
      return NULL;
    }
    if (p->s[p->i] == ',') {
      p->i++;
      continue;
    }
    if (p->s[p->i] == '}') {
      p->i++;
      return v;
    }
    p->err = 1;
    return NULL;
  }
}

static jval *parse_value(P *p) {
  skip_ws(p);
  if (p->i >= p->n) {
    p->err = 1;
    return NULL;
  }
  char c = p->s[p->i];
  switch (c) {
    case '"':
      p->i++;
      return parse_string(p);
    case '{':
      p->i++;
      return parse_object(p);
    case '[':
      p->i++;
      return parse_array(p);
    case 't':
      if (p->i + 4 <= p->n && memcmp(p->s + p->i, "true", 4) == 0) {
        p->i += 4;
        jval *v = jalloc(p, JBOOL);
        v->u.b = 1;
        return v;
      }
      break;
    case 'f':
      if (p->i + 5 <= p->n && memcmp(p->s + p->i, "false", 5) == 0) {
        p->i += 5;
        jval *v = jalloc(p, JBOOL);
        v->u.b = 0;
        return v;
      }
      break;
    case 'n':
      if (p->i + 4 <= p->n && memcmp(p->s + p->i, "null", 4) == 0) {
        p->i += 4;
        return jalloc(p, JNULL);
      }
      break;
    default:
      if (c == '-' || (c >= '0' && c <= '9')) return parse_number(p);
      break;
  }
  p->err = 1;
  return NULL;
}

jval *json_parse(Arena *a, const char *s, size_t n) {
  P p = {a, s, n, 0, 0};
  jval *v = parse_value(&p);
  if (p.err) return NULL;
  skip_ws(&p);
  if (p.i != p.n) return NULL;
  return v;
}

jval *json_parse_cstr(Arena *a, const char *s) {
  return json_parse(a, s, strlen(s));
}

jval *jget(const jval *j, const char *key) {
  if (!j || j->t != JOBJ) return NULL;
  for (size_t i = 0; i < j->u.obj.n; i++)
    if (strcmp(j->u.obj.k[i], key) == 0) return j->u.obj.v[i];
  return NULL;
}

const char *jstr(const jval *j, const char *key) {
  jval *v = jget(j, key);
  return (v && v->t == JSTR) ? v->u.str.s : "";
}

long long jint(const jval *j, const char *key, long long def) {
  jval *v = jget(j, key);
  if (!v) return def;
  if (v->t == JNUM) return (long long)v->u.n;
  if (v->t == JSTR) {
    char *end = NULL;
    long long n = strtoll(v->u.str.s, &end, 10);
    if (end && *end == 0 && end != v->u.str.s) return n;
  }
  return def;
}

int jboolv(const jval *j, const char *key, int def) {
  jval *v = jget(j, key);
  return (v && v->t == JBOOL) ? v->u.b : def;
}

int jhas(const jval *j, const char *key) { return jget(j, key) != NULL; }

size_t jlen(const jval *j) { return (j && j->t == JARR) ? j->u.arr.n : 0; }

jval *jat(const jval *j, size_t i) {
  return (j && j->t == JARR && i < j->u.arr.n) ? j->u.arr.v[i] : NULL;
}

jval *jnew_obj(Arena *a) {
  jval *v = ar_zalloc(a, sizeof(jval));
  v->t = JOBJ;
  return v;
}

void jset(Arena *a, jval *obj, const char *key, jval *val) {
  (void)a;
  size_t n = obj->u.obj.n;
  obj->u.obj.k = ar_realloc(a, obj->u.obj.k, n * sizeof(char *),
                            (n + 1) * sizeof(char *));
  obj->u.obj.v = ar_realloc(a, obj->u.obj.v, n * sizeof(jval *),
                            (n + 1) * sizeof(jval *));
  obj->u.obj.k[n] = ar_strdup(a, key);
  obj->u.obj.v[n] = val;
  obj->u.obj.n = n + 1;
}

jval *jnew_str(Arena *a, const char *s) {
  jval *v = ar_zalloc(a, sizeof(jval));
  v->t = JSTR;
  v->u.str.s = ar_strdup(a, s);
  v->u.str.n = strlen(s);
  return v;
}

jval *jnew_num(Arena *a, double n) {
  jval *v = ar_zalloc(a, sizeof(jval));
  v->t = JNUM;
  v->u.n = n;
  return v;
}

void json_quote(sb *b, const char *s, size_t n) {
  static const char *hex = "0123456789abcdef";
  sb_addc(b, '"');
  for (size_t i = 0; i < n; i++) {
    unsigned char c = (unsigned char)s[i];
    switch (c) {
      case '"': sb_adds(b, "\\\""); break;
      case '\\': sb_adds(b, "\\\\"); break;
      case '\n': sb_adds(b, "\\n"); break;
      case '\r': sb_adds(b, "\\r"); break;
      case '\t': sb_adds(b, "\\t"); break;
      case '\b': sb_adds(b, "\\b"); break;
      case '\f': sb_adds(b, "\\f"); break;
      default:
        if (c < 0x20) {
          char esc[7] = {'\\', 'u', '0', '0', hex[c >> 4], hex[c & 15], 0};
          sb_adds(b, esc);
        } else {
          sb_addc(b, (char)c);
        }
    }
  }
  sb_addc(b, '"');
}

void json_write(sb *b, const jval *j) {
  if (!j) {
    sb_adds(b, "null");
    return;
  }
  switch (j->t) {
    case JNULL: sb_adds(b, "null"); break;
    case JBOOL: sb_adds(b, j->u.b ? "true" : "false"); break;
    case JNUM: {
      double d = j->u.n;
      if (d == (double)(long long)d && d < 1e15 && d > -1e15)
        sb_addf(b, "%lld", (long long)d);
      else if (isnan(d) || isinf(d))
        sb_adds(b, "0");
      else
        sb_addf(b, "%.17g", d);
      break;
    }
    case JSTR: json_quote(b, j->u.str.s, j->u.str.n); break;
    case JARR:
      sb_addc(b, '[');
      for (size_t i = 0; i < j->u.arr.n; i++) {
        if (i) sb_addc(b, ',');
        json_write(b, j->u.arr.v[i]);
      }
      sb_addc(b, ']');
      break;
    case JOBJ:
      sb_addc(b, '{');
      for (size_t i = 0; i < j->u.obj.n; i++) {
        if (i) sb_addc(b, ',');
        json_quote(b, j->u.obj.k[i], strlen(j->u.obj.k[i]));
        sb_addc(b, ':');
        json_write(b, j->u.obj.v[i]);
      }
      sb_addc(b, '}');
      break;
  }
}
