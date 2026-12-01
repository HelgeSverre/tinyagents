/* JSONL session log (SPEC → Data model). One append-only file per session;
 * no sidecar metadata — static facts come from the session_start line and
 * mutable facts are derived by scanning. */
#include "tinyagent.h"

Usage zero_usage = {0, 0, 0};

static Arena *scratch; /* reused for each entry's JSON line */

static Arena *line_arena(void) {
  if (!scratch) scratch = arena_new(8192);
  arena_reset(scratch);
  return scratch;
}

static char *path_for(Arena *a, const char *id) {
  return xfmt(a, "%s/%s.jsonl", sessions_dir(g_arena), id);
}

void session_append(Session *s, const char *json_line) {
  append_line(s->path, json_line);
}

static void entry_head(sb *b, const char *type, const char *id) {
  char ts[32];
  iso_now(ts);
  sb_adds(b, "{\"type\":");
  json_quote(b, type, strlen(type));
  sb_adds(b, ",\"id\":");
  json_quote(b, id, strlen(id));
  sb_adds(b, ",\"ts\":");
  json_quote(b, ts, strlen(ts));
}

Session *session_create(const char *cwd, AgentKind k, const char *model) {
  ensure_sessions_dir();
  char id[27];
  ulid_new(id);
  Arena *a = line_arena();
  Session *s = ar_zalloc(g_arena, sizeof(Session));
  s->id = ar_strdup(g_arena, id);
  s->path = path_for(g_arena, id);
  s->cwd = ar_strdup(g_arena, cwd);
  s->agent = ar_strdup(g_arena, agent_name(k));
  char *branch = git_branch(a);
  sb b;
  sb_init(&b, a);
  entry_head(&b, "session_start", id);
  sb_adds(&b, ",\"cwd\":");
  json_quote(&b, cwd, strlen(cwd));
  sb_adds(&b, ",\"git_branch\":");
  if (branch)
    json_quote(&b, branch, strlen(branch));
  else
    sb_adds(&b, "null");
  sb_adds(&b, ",\"agent\":");
  json_quote(&b, s->agent, strlen(s->agent));
  sb_adds(&b, ",\"model\":");
  json_quote(&b, model, strlen(model));
  sb_addc(&b, '}');
  session_append(s, sb_cstr(&b));
  return s;
}

Session *session_load(const char *id) {
  Arena *a = line_arena();
  char *path = path_for(a, id);
  size_t len = 0;
  char *data = read_file(a, path, &len);
  if (!data) return NULL;
  /* First line only. */
  char *nl = strchr(data, '\n');
  if (nl) *nl = 0;
  jval *j = json_parse_cstr(a, data);
  if (!j || strcmp(jstr(j, "type"), "session_start") != 0) return NULL;
  Session *s = ar_zalloc(g_arena, sizeof(Session));
  s->id = ar_strdup(g_arena, id);
  s->path = path_for(g_arena, id);
  s->cwd = ar_strdup(g_arena, jstr(j, "cwd"));
  s->agent = ar_strdup(g_arena, jstr(j, "agent"));
  return s;
}

char *session_find_last(void) {
  char *dir = sessions_dir(g_arena);
  DIR *d = opendir(dir);
  if (!d) return NULL;
  char *best = NULL;
  time_t best_mtime = 0;
  struct dirent *e;
  while ((e = readdir(d)) != NULL) {
    size_t n = strlen(e->d_name);
    if (n < 7 || strcmp(e->d_name + n - 6, ".jsonl") != 0) continue;
    char *full = xfmt(g_arena, "%s/%s", dir, e->d_name);
    struct stat st;
    if (stat(full, &st) != 0) continue;
    if (!best || st.st_mtime > best_mtime) {
      best_mtime = st.st_mtime;
      best = ar_strndup(g_arena, e->d_name, n - 6);
    }
  }
  closedir(d);
  return best;
}

void session_raw(Session *s, Arena *a, RawLog *out) {
  memset(out, 0, sizeof(*out));
  size_t len = 0;
  char *data = read_file(a, s->path, &len);
  if (!data) return;
  size_t start = 0;
  for (size_t i = 0; i <= len; i++) {
    if (i == len || data[i] == '\n') {
      size_t end = i;
      if (end > start && data[end - 1] == '\r') end--;
      if (end > start) {
        char *line = ar_strndup(a, data + start, end - start);
        jval *j = json_parse_cstr(a, line);
        if (j) {
          if (out->n == out->cap) {
            size_t ncap = out->cap ? out->cap * 2 : 64;
            out->lines = ar_realloc(a, out->lines, out->cap * sizeof(char *),
                                    ncap * sizeof(char *));
            out->json = ar_realloc(a, out->json, out->cap * sizeof(jval *),
                                   ncap * sizeof(jval *));
            out->cap = ncap;
          }
          out->lines[out->n] = line;
          out->json[out->n] = j;
          out->n++;
        }
      }
      start = i + 1;
    }
  }
}

long session_last_index(Session *s) {
  Arena *a = line_arena();
  RawLog raw;
  session_raw(s, a, &raw);
  return raw.n ? (long)raw.n - 1 : -1;
}

Usage session_last_usage(Session *s, AgentKind k) {
  Arena *a = line_arena();
  RawLog raw;
  session_raw(s, a, &raw);
  Usage u = zero_usage;
  const char *me = agent_name(k);
  for (size_t i = 0; i < raw.n; i++) {
    jval *j = raw.json[i];
    if (strcmp(jstr(j, "type"), "message") != 0) continue;
    if (strcmp(jstr(j, "agent"), me) != 0) continue;
    if (strcmp(jstr(j, "role"), "assistant") != 0) continue;
    jval *usage = jget(j, "usage");
    if (!usage || usage->t != JOBJ) continue;
    u.in = jint(usage, "in", 0);
    u.out = jint(usage, "out", 0);
    u.cache_read = jint(usage, "cache_read", 0);
  }
  return u;
}

void append_message(Session *s, AgentKind k, const char *role,
                    const char *content_json, const Usage *usage,
                    const char *stop_reason) {
  Arena *a = line_arena();
  char id[27];
  ulid_new(id);
  sb b;
  sb_init(&b, a);
  entry_head(&b, "message", id);
  sb_adds(&b, ",\"role\":");
  json_quote(&b, role, strlen(role));
  sb_adds(&b, ",\"agent\":");
  json_quote(&b, agent_name(k), strlen(agent_name(k)));
  sb_adds(&b, ",\"content\":");
  sb_adds(&b, content_json);
  if (usage) sb_addf(&b, ",\"usage\":{\"in\":%lld,\"out\":%lld,\"cache_read\":%lld}",
                     usage->in, usage->out, usage->cache_read);
  if (stop_reason) {
    sb_adds(&b, ",\"stop_reason\":");
    json_quote(&b, stop_reason, strlen(stop_reason));
  }
  sb_addc(&b, '}');
  session_append(s, sb_cstr(&b));
}

void append_tool_use(Session *s, AgentKind k, const char *call_id,
                     const char *name, const jval *input) {
  Arena *a = line_arena();
  char id[27];
  ulid_new(id);
  sb b;
  sb_init(&b, a);
  entry_head(&b, "tool_use", id);
  sb_adds(&b, ",\"agent\":");
  json_quote(&b, agent_name(k), strlen(agent_name(k)));
  sb_adds(&b, ",\"call_id\":");
  json_quote(&b, call_id, strlen(call_id));
  sb_adds(&b, ",\"name\":");
  json_quote(&b, name, strlen(name));
  sb_adds(&b, ",\"input\":");
  json_write(&b, input);
  sb_addc(&b, '}');
  session_append(s, sb_cstr(&b));
}

void append_tool_result(Session *s, AgentKind k, const char *call_id,
                        int is_error, const char *content, int truncated,
                        int original_bytes) {
  Arena *a = line_arena();
  char id[27];
  ulid_new(id);
  sb b;
  sb_init(&b, a);
  entry_head(&b, "tool_result", id);
  sb_adds(&b, ",\"agent\":");
  json_quote(&b, agent_name(k), strlen(agent_name(k)));
  sb_adds(&b, ",\"call_id\":");
  json_quote(&b, call_id, strlen(call_id));
  sb_addf(&b, ",\"is_error\":%s", is_error ? "true" : "false");
  sb_adds(&b, ",\"content\":");
  json_quote(&b, content, strlen(content));
  sb_addf(&b, ",\"truncated\":%s,\"original_bytes\":%d",
          truncated ? "true" : "false", original_bytes);
  sb_addc(&b, '}');
  session_append(s, sb_cstr(&b));
}

void append_delegate_start(Session *s, AgentKind from, AgentKind to,
                           const char *parent_call_id, const char *brief) {
  Arena *a = line_arena();
  char id[27];
  ulid_new(id);
  sb b;
  sb_init(&b, a);
  entry_head(&b, "delegate_start", id);
  sb_adds(&b, ",\"from\":");
  json_quote(&b, agent_name(from), strlen(agent_name(from)));
  sb_adds(&b, ",\"to\":");
  json_quote(&b, agent_name(to), strlen(agent_name(to)));
  sb_adds(&b, ",\"parent_call_id\":");
  json_quote(&b, parent_call_id, strlen(parent_call_id));
  sb_adds(&b, ",\"brief\":");
  json_quote(&b, brief, strlen(brief));
  sb_addc(&b, '}');
  session_append(s, sb_cstr(&b));
}

void append_delegate_end(Session *s, AgentKind from, AgentKind to,
                         const char *parent_call_id, const char *summary) {
  Arena *a = line_arena();
  char id[27];
  ulid_new(id);
  sb b;
  sb_init(&b, a);
  entry_head(&b, "delegate_end", id);
  sb_adds(&b, ",\"from\":");
  json_quote(&b, agent_name(from), strlen(agent_name(from)));
  sb_adds(&b, ",\"to\":");
  json_quote(&b, agent_name(to), strlen(agent_name(to)));
  sb_adds(&b, ",\"parent_call_id\":");
  json_quote(&b, parent_call_id, strlen(parent_call_id));
  sb_adds(&b, ",\"summary\":");
  json_quote(&b, summary, strlen(summary));
  sb_addc(&b, '}');
  session_append(s, sb_cstr(&b));
}
