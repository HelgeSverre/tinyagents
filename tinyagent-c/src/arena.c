/* Bump allocator. Two arenas exist: g_arena lives for the process, turn_arena
 * is reset at the start of every top-level user turn. Chunks are malloc'd and
 * never freed individually; ar_realloc can extend the most recent allocation
 * in place, which keeps string-builder growth linear rather than quadratic. */
#include "tinyagent.h"

struct AChunk {
  AChunk *next;
  size_t cap, used;
  char mem[];
};

struct Arena {
  AChunk *head;
  size_t chunk_size;
  void *last;
  size_t last_off, last_size;
};

Arena *g_arena;
Arena *turn_arena;

static AChunk *chunk_new(size_t cap) {
  AChunk *c = malloc(sizeof(AChunk) + cap);
  if (!c) {
    fputs("tinyagent: out of memory\n", stderr);
    exit(1);
  }
  c->next = NULL;
  c->cap = cap;
  c->used = 0;
  return c;
}

Arena *arena_new(size_t chunk_size) {
  Arena *a = calloc(1, sizeof(Arena));
  if (!a) {
    fputs("tinyagent: out of memory\n", stderr);
    exit(1);
  }
  a->chunk_size = chunk_size < 4096 ? 4096 : chunk_size;
  return a;
}

void *ar_alloc(Arena *a, size_t n) {
  if (n == 0) n = 1;
  if (!a->head) a->head = chunk_new(a->chunk_size);
  AChunk *c = a->head;
  size_t used = (c->used + 15) & ~(size_t)15;
  if (used + n > c->cap) {
    size_t cap = a->chunk_size;
    if (cap < n + 16) cap = n + 16;
    AChunk *nc = chunk_new(cap);
    nc->next = c;
    a->head = nc;
    c = nc;
    used = 0;
  }
  void *p = c->mem + used;
  c->used = used + n;
  a->last = p;
  a->last_off = used;
  a->last_size = n;
  return p;
}

void *ar_zalloc(Arena *a, size_t n) {
  void *p = ar_alloc(a, n);
  memset(p, 0, n);
  return p;
}

char *ar_strndup(Arena *a, const char *s, size_t n) {
  char *p = ar_alloc(a, n + 1);
  if (n) memcpy(p, s, n);
  p[n] = 0;
  return p;
}

char *ar_strdup(Arena *a, const char *s) {
  return ar_strndup(a, s, strlen(s));
}

void *ar_realloc(Arena *a, void *p, size_t old, size_t nw) {
  if (!p) return ar_alloc(a, nw);
  if (nw == 0) nw = 1;
  AChunk *c = a->head;
  if (c && p == a->last &&
      c->mem + a->last_off + old == c->mem + c->used &&
      a->last_off + nw <= c->cap) {
    c->used = a->last_off + nw;
    a->last_size = nw;
    return p;
  }
  void *q = ar_alloc(a, nw);
  memcpy(q, p, old < nw ? old : nw);
  return q;
}

void arena_reset(Arena *a) {
  AChunk *c = a->head;
  while (c) {
    AChunk *n = c->next;
    free(c);
    c = n;
  }
  a->head = NULL;
  a->last = NULL;
  a->last_off = a->last_size = 0;
}

void arena_destroy(Arena *a) {
  if (!a) return;
  arena_reset(a);
  free(a);
}
