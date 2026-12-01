/* Provider clients (openai Chat Completions + anthropic Messages, both SSE),
 * request rebuilding with the safe buffer, the agent loop, and delegation. */
#include "tinyagent.h"
#include "../gen/prompts.h"

#define MAX_ROUNDS 50
#define LOOP_CAP_MSG "stopped after 50 model round-trips"
#define INTERRUPTED_MSG "[tool call interrupted: no result recorded]"
#define CANCELLED_CONTENT "[cancelled by user]"

/* ============================ neutral messages =========================== */

typedef enum { B_TEXT, B_TOOL_USE, B_TOOL_RESULT } BKind;

typedef struct {
  BKind kind;
  char *text;
  char *call_id;
  char *name;
  jval *input;
  int is_error;
} Block;

typedef struct {
  int role; /* 0 user, 1 assistant */
  Block *blocks;
  size_t n, cap;
} Msg;

static void msg_add(Msg *m, Block b) {
  if (m->n == m->cap) {
    m->cap = m->cap ? m->cap * 2 : 4;
    m->blocks = ar_realloc(turn_arena, m->blocks, m->cap / 2 * sizeof(Block),
                           m->cap * sizeof(Block));
  }
  m->blocks[m->n++] = b;
}

static Block text_block(Arena *a, const char *s) {
  Block b = {0};
  b.kind = B_TEXT;
  b.text = ar_strdup(a, s);
  return b;
}

static Block tool_use_block(Arena *a, const char *id, const char *name,
                            jval *input) {
  Block b = {0};
  b.kind = B_TOOL_USE;
  b.call_id = ar_strdup(a, id);
  b.name = ar_strdup(a, name);
  b.input = input;
  return b;
}

static Block tool_result_block(Arena *a, const char *id, const char *content,
                               int is_error) {
  Block b = {0};
  b.kind = B_TOOL_RESULT;
  b.call_id = ar_strdup(a, id);
  b.text = ar_strdup(a, content);
  b.is_error = is_error;
  return b;
}

/* ============================ entries → messages ========================= */

typedef struct {
  size_t index;
  int tokens;
  jval *json;
} ReqEntry;

static int is_user_turn(const ReqEntry *e) {
  const char *type = jstr(e->json, "type");
  if (!strcmp(type, "delegate_start")) return 1;
  return !strcmp(type, "message") && !strcmp(jstr(e->json, "role"), "user");
}

static ReqEntry *request_entries(Session *s, AgentKind k, Arena *a,
                                 size_t *count, long *last_index) {
  RawLog raw;
  session_raw(s, a, &raw);
  *last_index = raw.n ? (long)raw.n - 1 : -1;
  ReqEntry *req = ar_alloc(a, (raw.n + 1) * sizeof(ReqEntry));
  size_t n = 0;
  int depth = 0;
  const char *me = agent_name(k);
  for (size_t i = 0; i < raw.n; i++) {
    jval *j = raw.json[i];
    const char *type = jstr(j, "type");
    int keep = 0;
    if (!strcmp(type, "delegate_start")) {
      depth++;
      int user_follows = 0;
      if (i + 1 < raw.n) {
        jval *nx = raw.json[i + 1];
        user_follows = !strcmp(jstr(nx, "type"), "message") &&
                       !strcmp(jstr(nx, "role"), "user") &&
                       !strcmp(jstr(nx, "agent"), me);
      }
      keep = !strcmp(jstr(j, "to"), me) && !user_follows;
    } else if (!strcmp(type, "delegate_end")) {
      if (depth > 0) depth--;
      keep = 0;
    } else if (!strcmp(type, "message") || !strcmp(type, "tool_result")) {
      const char *ag = jstr(j, "agent");
      keep = *ag ? !strcmp(ag, me) : depth == 0;
    }
    if (keep) {
      req[n].index = i;
      req[n].tokens = (int)((strlen(raw.lines[i]) + 3) / 4);
      req[n].json = j;
      n++;
    }
  }
  *count = n;
  return req;
}

static Msg *entries_to_messages(Arena *a, AgentKind k, const ReqEntry *req,
                                size_t n, size_t *nmsgs) {
  Msg *msgs = ar_alloc(a, (n + 2) * sizeof(Msg));
  size_t nm = 0;
  for (size_t i = 0; i < n; i++) {
    jval *j = req[i].json;
    const char *type = jstr(j, "type");
    if (!strcmp(type, "delegate_start")) {
      Msg *m = &msgs[nm++];
      memset(m, 0, sizeof *m);
      m->role = 0;
      msg_add(m, text_block(a, jstr(j, "brief")));
      continue;
    }
    if (!strcmp(type, "tool_result")) {
      Block b = tool_result_block(a, jstr(j, "call_id"), jstr(j, "content"),
                                  jboolv(j, "is_error", 0));
      if (nm > 0 && msgs[nm - 1].role == 0 && msgs[nm - 1].n > 0 &&
          msgs[nm - 1].blocks[0].kind == B_TOOL_RESULT) {
        msg_add(&msgs[nm - 1], b);
      } else {
        Msg *m = &msgs[nm++];
        memset(m, 0, sizeof *m);
        m->role = 0;
        msg_add(m, b);
      }
      continue;
    }
    /* message */
    Msg *m = &msgs[nm++];
    memset(m, 0, sizeof *m);
    m->role = !strcmp(jstr(j, "role"), "assistant") ? 1 : 0;
    jval *content = jget(j, "content");
    if (content && content->t == JARR) {
      for (size_t x = 0; x < content->u.arr.n; x++) {
        jval *blk = content->u.arr.v[x];
        const char *bt = jstr(blk, "type");
        if (!strcmp(bt, "text")) {
          msg_add(m, text_block(a, jstr(blk, "text")));
        } else if (!strcmp(bt, "tool_use")) {
          msg_add(m, tool_use_block(a, jstr(blk, "id"), jstr(blk, "name"),
                                    jget(blk, "input")));
        } else if (!strcmp(bt, "tool_result")) {
          msg_add(m, tool_result_block(a, jstr(blk, "tool_use_id"),
                                       jstr(blk, "content"),
                                       jboolv(blk, "is_error", 0)));
        }
      }
    }
  }
  (void)k;
  *nmsgs = nm;
  return msgs;
}

static int id_in(const char **v, size_t n, const char *id) {
  for (size_t i = 0; i < n; i++)
    if (!strcmp(v[i], id)) return 1;
  return 0;
}

static Msg *merge_same_role(Arena *a, Msg *msgs, size_t *nmsgs) {
  Msg *out = ar_alloc(a, (*nmsgs + 1) * sizeof(Msg));
  size_t n = 0;
  for (size_t i = 0; i < *nmsgs; i++) {
    Msg *m = &msgs[i];
    if (m->n == 0) continue;
    if (n > 0 && out[n - 1].role == m->role) {
      for (size_t k = 0; k < m->n; k++) msg_add(&out[n - 1], m->blocks[k]);
    } else {
      out[n++] = *m;
    }
  }
  *nmsgs = n;
  return out;
}

/* SPEC → Rebuilding a request from the log, repairs 0 and 2–5. */
static Msg *sanitize(Arena *a, Msg *msgs, size_t nmsgs, size_t *out_n) {
  /* 1. drop empty text blocks; assistant messages keep only text/tool_use. */
  for (size_t i = 0; i < nmsgs; i++) {
    Msg *m = &msgs[i];
    size_t w = 0;
    for (size_t k = 0; k < m->n; k++) {
      Block b = m->blocks[k];
      if (b.kind == B_TEXT && (!b.text || !*b.text)) continue;
      if (m->role == 1 && b.kind == B_TOOL_RESULT) continue;
      m->blocks[w++] = b;
    }
    m->n = w;
  }
  /* 2. consecutive same-role messages merge. */
  msgs = merge_same_role(a, msgs, &nmsgs);
  /* 3. the conversation must open with a user turn. */
  size_t start = 0;
  while (start < nmsgs && msgs[start].role == 1) start++;
  if (start) {
    memmove(msgs, msgs + start, (nmsgs - start) * sizeof(Msg));
    nmsgs -= start;
  }

  const char **seen = ar_alloc(a, (nmsgs * 8 + 8) * sizeof(char *));
  size_t nseen = 0;
  const char **answered = ar_alloc(a, (nmsgs * 8 + 8) * sizeof(char *));
  size_t nanswered = 0;
  const char **pending = ar_alloc(a, (nmsgs * 8 + 8) * sizeof(char *));
  size_t npending = 0;

  for (size_t i = 0; i < nmsgs; i++) {
    Msg *m = &msgs[i];
    if (m->role == 1) {
      size_t w = 0;
      npending = 0;
      for (size_t k = 0; k < m->n; k++) {
        Block b = m->blocks[k];
        if (b.kind == B_TOOL_USE) {
          if (id_in(seen, nseen, b.call_id)) continue;
          seen[nseen++] = b.call_id;
          pending[npending++] = b.call_id;
        }
        m->blocks[w++] = b;
      }
      m->n = w;
    } else {
      Block *results = ar_alloc(a, (m->n + npending + 1) * sizeof(Block));
      Block *other = ar_alloc(a, (m->n + 1) * sizeof(Block));
      size_t nr = 0, no = 0;
      for (size_t k = 0; k < m->n; k++) {
        Block b = m->blocks[k];
        if (b.kind == B_TOOL_RESULT) {
          if (id_in(pending, npending, b.call_id) &&
              !id_in(answered, nanswered, b.call_id)) {
            answered[nanswered++] = b.call_id;
            results[nr++] = b;
          }
        } else {
          other[no++] = b;
        }
      }
      for (size_t p = 0; p < npending; p++) {
        if (id_in(answered, nanswered, pending[p])) continue;
        answered[nanswered++] = pending[p];
        results[nr++] = tool_result_block(a, pending[p], INTERRUPTED_MSG, 1);
      }
      size_t total = nr + no;
      for (size_t k = 0; k < nr; k++) m->blocks[k] = results[k];
      for (size_t k = 0; k < no; k++) m->blocks[nr + k] = other[k];
      m->n = total;
      npending = 0;
    }
  }
  if (npending > 0) {
    Msg *m = &msgs[nmsgs++];
    memset(m, 0, sizeof *m);
    m->role = 0;
    for (size_t p = 0; p < npending; p++)
      msg_add(m, tool_result_block(a, pending[p], INTERRUPTED_MSG, 1));
  }
  msgs = merge_same_role(a, msgs, &nmsgs);
  *out_n = nmsgs;
  return msgs;
}

/* ============================== request body ============================ */

static void openai_messages(sb *b, const char *system, Msg *msgs, size_t n) {
  sb_addc(b, '[');
  sb_adds(b, "{\"role\":\"system\",\"content\":");
  json_quote(b, system, strlen(system));
  sb_addc(b, '}');
  for (size_t i = 0; i < n; i++) {
    Msg *m = &msgs[i];
    if (m->role == 0) {
      /* tool results become their own role:"tool" messages, before any text */
      for (size_t k = 0; k < m->n; k++) {
        Block *blk = &m->blocks[k];
        if (blk->kind != B_TOOL_RESULT) continue;
        sb_addc(b, ',');
        sb_adds(b, "{\"role\":\"tool\",\"tool_call_id\":");
        json_quote(b, blk->call_id, strlen(blk->call_id));
        sb_adds(b, ",\"content\":");
        char *content = blk->is_error ? xfmt(turn_arena, "Error: %s", blk->text)
                                      : blk->text;
        json_quote(b, content, strlen(content));
        sb_addc(b, '}');
      }
      sb text;
      sb_init(&text, turn_arena);
      for (size_t k = 0; k < m->n; k++)
        if (m->blocks[k].kind == B_TEXT)
          sb_addn(&text, m->blocks[k].text, strlen(m->blocks[k].text));
      if (text.len) {
        sb_addc(b, ',');
        sb_adds(b, "{\"role\":\"user\",\"content\":");
        json_quote(b, sb_cstr(&text), text.len);
        sb_addc(b, '}');
      }
    } else {
      sb text;
      sb_init(&text, turn_arena);
      int ncalls = 0;
      for (size_t k = 0; k < m->n; k++) {
        if (m->blocks[k].kind == B_TEXT)
          sb_addn(&text, m->blocks[k].text, strlen(m->blocks[k].text));
        if (m->blocks[k].kind == B_TOOL_USE) ncalls++;
      }
      if (!text.len && !ncalls) continue;
      sb_addc(b, ',');
      sb_adds(b, "{\"role\":\"assistant\",\"content\":");
      if (text.len) {
        json_quote(b, sb_cstr(&text), text.len);
      } else {
        sb_adds(b, "null");
      }
      if (ncalls) {
        sb_adds(b, ",\"tool_calls\":[");
        int f2 = 1;
        for (size_t k = 0; k < m->n; k++) {
          Block *blk = &m->blocks[k];
          if (blk->kind != B_TOOL_USE) continue;
          if (!f2) sb_addc(b, ',');
          f2 = 0;
          sb_adds(b, "{\"id\":");
          json_quote(b, blk->call_id, strlen(blk->call_id));
          sb_adds(b, ",\"type\":\"function\",\"function\":{\"name\":");
          json_quote(b, blk->name, strlen(blk->name));
          sb_adds(b, ",\"arguments\":");
          sb args;
          sb_init(&args, turn_arena);
          json_write(&args, blk->input);
          json_quote(b, sb_cstr(&args), args.len);
          sb_adds(b, "}}");
        }
        sb_addc(b, ']');
      }
      sb_addc(b, '}');
    }
  }
  sb_addc(b, ']');
}

static void anthropic_messages(sb *b, Msg *msgs, size_t n) {
  sb_addc(b, '[');
  int first = 1;
  for (size_t i = 0; i < n; i++) {
    Msg *m = &msgs[i];
    if (m->n == 0) continue;
    if (!first) sb_addc(b, ',');
    first = 0;
    sb_adds(b, "{\"role\":\"");
    sb_adds(b, m->role ? "assistant" : "user");
    sb_adds(b, "\",\"content\":[");
    int f2 = 1;
    for (size_t k = 0; k < m->n; k++) {
      Block *blk = &m->blocks[k];
      if (!f2) sb_addc(b, ',');
      f2 = 0;
      if (blk->kind == B_TEXT) {
        sb_adds(b, "{\"type\":\"text\",\"text\":");
        json_quote(b, blk->text, strlen(blk->text));
        sb_addc(b, '}');
      } else if (blk->kind == B_TOOL_USE) {
        sb_adds(b, "{\"type\":\"tool_use\",\"id\":");
        json_quote(b, blk->call_id, strlen(blk->call_id));
        sb_adds(b, ",\"name\":");
        json_quote(b, blk->name, strlen(blk->name));
        sb_adds(b, ",\"input\":");
        json_write(b, blk->input);
        sb_addc(b, '}');
      } else {
        sb_adds(b, "{\"type\":\"tool_result\",\"tool_use_id\":");
        json_quote(b, blk->call_id, strlen(blk->call_id));
        sb_adds(b, ",\"content\":");
        json_quote(b, blk->text, strlen(blk->text));
        sb_addf(b, ",\"is_error\":%s}", blk->is_error ? "true" : "false");
      }
    }
    sb_adds(b, "]}");
  }
  sb_addc(b, ']');
}

static void tools_json(sb *b, const ToolDef **tools, size_t n, int anthropic) {
  sb_addc(b, '[');
  for (size_t i = 0; i < n; i++) {
    if (i) sb_addc(b, ',');
    if (anthropic) {
      sb_adds(b, "{\"name\":");
      json_quote(b, tools[i]->name, strlen(tools[i]->name));
      sb_adds(b, ",\"description\":");
      json_quote(b, tools[i]->desc, strlen(tools[i]->desc));
      sb_adds(b, ",\"input_schema\":");
    } else {
      sb_adds(b, "{\"type\":\"function\",\"function\":{\"name\":");
      json_quote(b, tools[i]->name, strlen(tools[i]->name));
      sb_adds(b, ",\"description\":");
      json_quote(b, tools[i]->desc, strlen(tools[i]->desc));
      sb_adds(b, ",\"parameters\":");
    }
    sb_adds(b, tools[i]->schema);
    sb_adds(b, anthropic ? "}" : "}}");
  }
  sb_addc(b, ']');
}

static char *build_body(Arena *a, Provider p, const char *system, Msg *msgs,
                        size_t nmsgs, const char *model, const ToolDef **tools,
                        size_t ntools, int stream, int max_tokens) {
  sb b;
  sb_init(&b, a);
  if (p == PROVIDER_OPENAI) {
    sb_adds(&b, "{\"model\":");
    json_quote(&b, model, strlen(model));
    if (stream) {
      sb_adds(&b, ",\"stream\":true,\"stream_options\":"
                  "{\"include_usage\":true}");
    }
    sb_addf(&b, ",\"max_completion_tokens\":%d", max_tokens);
    const char *effort = reasoning_effort();
    if (effort) {
      sb_adds(&b, ",\"reasoning_effort\":");
      json_quote(&b, effort, strlen(effort));
    }
    sb_adds(&b, ",\"messages\":");
    openai_messages(&b, system, msgs, nmsgs);
    sb_adds(&b, ",\"tools\":");
    tools_json(&b, tools, ntools, 0);
    sb_addc(&b, '}');
  } else {
    sb_adds(&b, "{\"model\":");
    json_quote(&b, model, strlen(model));
    sb_addf(&b, ",\"max_tokens\":%d", max_tokens);
    sb_adds(&b, ",\"system\":");
    json_quote(&b, system, strlen(system));
    sb_adds(&b, ",\"messages\":");
    anthropic_messages(&b, msgs, nmsgs);
    sb_adds(&b, ",\"tools\":");
    tools_json(&b, tools, ntools, 1);
    if (stream) sb_adds(&b, ",\"stream\":true");
    sb_addc(&b, '}');
  }
  return sb_cstr(&b);
}

/* ============================== system prompt =========================== */

static char *render_tools(Arena *a, const ToolDef **tools, size_t n) {
  sb b;
  sb_init(&b, a);
  for (size_t i = 0; i < n; i++) {
    if (i) sb_addc(&b, '\n');
    sb_addf(&b, "- `%s` — %s", tools[i]->name, tools[i]->desc);
  }
  return sb_cstr(&b);
}

static char *render_system(Arena *a, AgentKind k, const char *model,
                           const char *cwd, const char *manifest,
                           const char *task_md) {
  const char *tpl = k == AGENT_EXPLORER ? PROMPT_EXPLORER
                    : k == AGENT_PLANNER ? PROMPT_PLANNER
                                         : PROMPT_CODER;
  size_t ntools = 0;
  const ToolDef **tools = tools_for_agent(k, &ntools);
  char *tools_md = render_tools(a, tools, ntools);
  char *branch = git_branch(a);
  char date[32];
  iso_now(date);
  const char *s = tpl;
  s = str_replace_all(a, s, "{{pwd}}", cwd);
  s = str_replace_all(a, s, "{{git_branch}}", branch ? branch : "no git branch");
  s = str_replace_all(a, s, "{{date}}", date);
  s = str_replace_all(a, s, "{{model}}", model);
  s = str_replace_all(a, s, "{{tools}}", tools_md);
  s = str_replace_all(a, s, "{{task}}", task_md);
  s = str_replace_all(a, s, "{{observations}}", "");
  if (manifest && *manifest) s = xfmt(a, "%s\n\n%s", s, manifest);
  return (char *)s;
}

/* ============================== safe buffer ============================= */

static void safe_buffer(ReqEntry *req, size_t n, long last_index,
                        size_t *first, size_t *nevicted) {
  long long budget = safe_buffer_budget();
  long long used = 0;
  size_t k = n;
  while (k > 0) {
    if (used + req[k - 1].tokens > budget) break;
    used += req[k - 1].tokens;
    k--;
  }
  /* The newest user turn is always kept, even if it alone exceeds the
   * budget: an empty request is a 400. */
  size_t last_user = n;
  for (size_t i = n; i > 0; i--) {
    if (is_user_turn(&req[i - 1])) {
      last_user = i - 1;
      break;
    }
  }
  if (k > last_user) k = last_user;
  while (k < n && !is_user_turn(&req[k])) k++;
  *first = k;
  *nevicted = k;
  (void)last_index;
}

static char *build_manifest(Arena *a, ReqEntry *req, size_t first,
                            long last_index) {
  if (first == 0)
    return xfmt(a, "History: entries 0..%ld are all in context.", last_index);
  size_t newest = req[first - 1].index;
  return xfmt(a,
              "History: entries 0..%zu are not in context; call read_history "
              "to fetch them. Entries %zu..%ld follow.",
              newest, newest + 1, last_index);
}

/* =============================== stream acc ============================= */

typedef struct {
  char *id;
  char *name;
  int index;
  sb args;
  jval *input;
} Call;

typedef struct {
  sb text;
  Call *calls;
  size_t ncalls, cap;
  int stop;
  Usage usage;
  char *error;
} Acc;

static Call *acc_call(Acc *acc, int index) {
  for (size_t i = 0; i < acc->ncalls; i++)
    if (acc->calls[i].index == index) return &acc->calls[i];
  return NULL;
}

static Call *acc_new_call(Acc *acc, Arena *a, int index, const char *id,
                          const char *name) {
  if (acc->ncalls == acc->cap) {
    size_t ncap = acc->cap ? acc->cap * 2 : 4;
    Call *nc = ar_alloc(a, ncap * sizeof(Call));
    memcpy(nc, acc->calls, acc->ncalls * sizeof(Call));
    acc->calls = nc;
    acc->cap = ncap;
  }
  Call *c = &acc->calls[acc->ncalls++];
  memset(c, 0, sizeof *c);
  c->index = index;
  c->id = ar_strdup(a, id);
  c->name = ar_strdup(a, name);
  sb_init(&c->args, a);
  return c;
}

static int stop_from_openai(const char *r) {
  if (!strcmp(r, "tool_calls")) return STOP_TOOL_USE;
  if (!strcmp(r, "length")) return STOP_MAX_TOKENS;
  return STOP_END_TURN;
}

static int stop_from_anthropic(const char *r) {
  if (!strcmp(r, "tool_use")) return STOP_TOOL_USE;
  if (!strcmp(r, "max_tokens")) return STOP_MAX_TOKENS;
  if (!strcmp(r, "end_turn")) return STOP_END_TURN;
  if (!*r) return STOP_END_TURN;
  return STOP_OTHER;
}

static void usage_merge_openai(Acc *acc, const jval *u) {
  acc->usage.in = jint(u, "prompt_tokens", 0);
  acc->usage.out = jint(u, "completion_tokens", 0);
  jval *d = jget(u, "prompt_tokens_details");
  if (d) acc->usage.cache_read = jint(d, "cached_tokens", 0);
}

static void usage_merge_anthropic(Acc *acc, const jval *u, int from_delta) {
  if (!u) return;
  if (jhas(u, "input_tokens")) {
    long long v = jint(u, "input_tokens", 0);
    if (v > acc->usage.in) acc->usage.in = v;
  }
  if (jhas(u, "output_tokens")) {
    long long v = jint(u, "output_tokens", 0);
    if (!from_delta || v > 0) acc->usage.out = v;
  }
  if (jhas(u, "cache_read_input_tokens")) {
    long long v = jint(u, "cache_read_input_tokens", 0);
    if (v > acc->usage.cache_read) acc->usage.cache_read = v;
  }
}

static void openai_event(const char *event, const char *data, void *ud) {
  (void)event;
  Acc *acc = ud;
  if (!data) return;
  if (!strcmp(data, "[DONE]")) return;
  Arena *a = turn_arena;
  jval *j = json_parse_cstr(a, data);
  if (!j) return;
  jval *err = jget(j, "error");
  if (err && err->t == JOBJ) {
    const char *m = jstr(err, "message");
    acc->error = ar_strdup(a, *m ? m : data);
    return;
  }
  jval *u = jget(j, "usage");
  if (u && u->t == JOBJ) usage_merge_openai(acc, u);
  jval *choices = jget(j, "choices");
  if (!choices || choices->t != JARR) return;
  for (size_t i = 0; i < choices->u.arr.n; i++) {
    jval *ch = choices->u.arr.v[i];
    jval *delta = jget(ch, "delta");
    if (delta) {
      jval *c = jget(delta, "content");
      if (c && c->t == JSTR && c->u.str.n > 0) {
        sb_addn(&acc->text, c->u.str.s, c->u.str.n);
        render_text(c->u.str.s);
      }
      jval *tcs = jget(delta, "tool_calls");
      if (tcs && tcs->t == JARR) {
        for (size_t k = 0; k < tcs->u.arr.n; k++) {
          jval *tc = tcs->u.arr.v[k];
          int idx = (int)jint(tc, "index", 0);
          jval *fn = jget(tc, "function");
          const char *name = fn ? jstr(fn, "name") : "";
          const char *args = fn ? jstr(fn, "arguments") : "";
          Call *call = acc_call(acc, idx);
          if (!call) {
            const char *id = jstr(tc, "id");
            char idbuf[32];
            if (!*id) {
              snprintf(idbuf, sizeof idbuf, "call_%d", idx);
              id = idbuf;
            }
            call = acc_new_call(acc, a, idx, id, name);
          } else if (!*call->name && *name) {
            call->name = ar_strdup(a, name);
          }
          if (*args) sb_adds(&call->args, args);
        }
      }
    }
    const char *fr = jstr(ch, "finish_reason");
    if (*fr) acc->stop = stop_from_openai(fr);
  }
}

static void anthropic_event(const char *event, const char *data, void *ud) {
  (void)event;
  Acc *acc = ud;
  if (!data) return;
  Arena *a = turn_arena;
  jval *j = json_parse_cstr(a, data);
  if (!j) return;
  const char *type = jstr(j, "type");
  if (!strcmp(type, "message_start")) {
    jval *msg = jget(j, "message");
    if (msg) usage_merge_anthropic(acc, jget(msg, "usage"), 0);
  } else if (!strcmp(type, "content_block_start")) {
    jval *cb = jget(j, "content_block");
    if (cb && !strcmp(jstr(cb, "type"), "tool_use")) {
      int idx = (int)jint(j, "index", 0);
      acc_new_call(acc, a, idx, jstr(cb, "id"), jstr(cb, "name"));
    }
  } else if (!strcmp(type, "content_block_delta")) {
    jval *d = jget(j, "delta");
    if (!d) return;
    const char *dt = jstr(d, "type");
    if (!strcmp(dt, "text_delta")) {
      const char *t = jstr(d, "text");
      sb_adds(&acc->text, t);
      render_text(t);
    } else if (!strcmp(dt, "input_json_delta")) {
      int idx = (int)jint(j, "index", 0);
      Call *call = acc_call(acc, idx);
      if (call) sb_adds(&call->args, jstr(d, "partial_json"));
    }
  } else if (!strcmp(type, "message_delta")) {
    jval *u = jget(j, "usage");
    if (u) usage_merge_anthropic(acc, u, 1);
    jval *d = jget(j, "delta");
    if (d) {
      const char *r = jstr(d, "stop_reason");
      if (*r) acc->stop = stop_from_anthropic(r);
    }
  } else if (!strcmp(type, "error")) {
    jval *e = jget(j, "error");
    const char *m = e ? jstr(e, "message") : "";
    acc->error = ar_strdup(a, *m ? m : data);
  }
}

/* ================================ one round ============================= */

static const char *stop_name(int s) {
  switch (s) {
    case STOP_END_TURN: return "end_turn";
    case STOP_TOOL_USE: return "tool_use";
    case STOP_MAX_TOKENS: return "max_tokens";
    case STOP_LOOP_CAP: return "loop_cap";
    case STOP_CANCELLED: return "cancelled";
    default: return "other";
  }
}

static char *response_error(Arena *a, const HttpResponse *r, Provider p) {
  if (r->cancelled) return NULL;
  if (r->idle_timed_out)
    return xfmt(a, "no data from %s for %ds", provider_name(p),
                idle_timeout_s());
  if (r->status >= 400) {
    jval *j = r->body ? json_parse_cstr(a, r->body) : NULL;
    jval *e = j ? jget(j, "error") : NULL;
    const char *m = e ? jstr(e, "message") : "";
    if (*m) return ar_strdup(a, m);
    return xfmt(a, "HTTP %d: %.500s", r->status, r->body ? r->body : "");
  }
  if (r->status == 0 && r->curl_exit != 0)
    return xfmt(a, "transport error (curl exit %d): %s", r->curl_exit,
                r->curl_error ? r->curl_error : "");
  return NULL;
}

typedef struct {
  char *content_json;
  Call *calls;
  size_t ncalls;
  char *text;
  int stop;
  int cancelled;
  char *error;
  Usage usage;
} Round;

static void finalize_calls(Arena *a, Acc *acc) {
  for (size_t i = 0; i < acc->ncalls; i++) {
    Call *c = &acc->calls[i];
    char *raw = c->args.len ? sb_cstr(&c->args) : NULL;
    jval *in = raw && *raw ? json_parse_cstr(a, raw) : NULL;
    if (!in || in->t != JOBJ) in = jnew_obj(a);
    c->input = in;
  }
}

static void feed_chunk(const char *data, size_t n, void *ud) {
  sse_feed((Sse *)ud, data, n);
}

static Round do_round(Session *s, AgentKind k) {
  Arena *a = turn_arena;
  Round r;
  memset(&r, 0, sizeof r);
  Provider p = agent_provider(k);
  const char *model = agent_model(k);

  size_t nreq = 0;
  long last_index = -1;
  ReqEntry *req = request_entries(s, k, a, &nreq, &last_index);
  size_t first = 0, nevicted = 0;
  safe_buffer(req, nreq, last_index, &first, &nevicted);
  char *manifest = build_manifest(a, req, first, last_index);

  TaskList *tl = task_find_active(a, s->id);
  char *task_md = task_markdown(a, tl);
  char *system = render_system(a, k, model, s->cwd, manifest, task_md);

  size_t nmsgs = 0;
  Msg *msgs = entries_to_messages(a, k, req + first, nreq - first, &nmsgs);
  msgs = sanitize(a, msgs, nmsgs, &nmsgs);

  size_t ntools = 0;
  const ToolDef **tools = tools_for_agent(k, &ntools);
  char *body = build_body(a, p, system, msgs, nmsgs, model, tools, ntools, 1,
                          32000);

  char *key = getenv(provider_key_var(p));
  if (!key) key = "";
  char *url;
  const char *headers[5];
  size_t nh = 0;
  headers[nh++] = "Content-Type: application/json";
  if (p == PROVIDER_OPENAI) {
    url = xfmt(a, "%s/chat/completions", provider_base_url(a, p));
    headers[nh++] = xfmt(a, "Authorization: Bearer %s", key);
  } else {
    url = xfmt(a, "%s/v1/messages", provider_base_url(a, p));
    headers[nh++] = xfmt(a, "x-api-key: %s", key);
    headers[nh++] = "anthropic-version: 2023-06-01";
  }
  headers[nh++] = "Accept: text/event-stream";

  Acc acc;
  memset(&acc, 0, sizeof acc);
  sb_init(&acc.text, a);
  acc.stop = STOP_END_TURN;

  render_round_start(k);
  Sse sse;
  sse_init(&sse, a,
           p == PROVIDER_OPENAI ? openai_event : anthropic_event, &acc);
  HttpResponse resp = http_post(url, headers, nh, body, strlen(body),
                                feed_chunk, &sse);

  r.stop = acc.stop;
  r.usage = acc.usage;

  if (resp.cancelled) {
    r.cancelled = 1;
    r.stop = STOP_CANCELLED;
  } else {
    char *err = response_error(a, &resp, p);
    if (!err && acc.error) err = acc.error;
    if (!err && resp.body && resp.body[0] == '{') {
      /* Some servers return `{"error":…}` with a 2xx status. */
      jval *bj = json_parse_cstr(a, resp.body);
      jval *be = bj ? jget(bj, "error") : NULL;
      if (be && be->t == JOBJ) {
        const char *m = jstr(be, "message");
        if (*m) err = ar_strdup(a, m);
      }
    }
    if (err) {
      r.error = err;
      return r;
    }
  }

  finalize_calls(a, &acc);
  r.calls = acc.calls;
  r.ncalls = acc.ncalls;
  r.text = acc.text.len ? sb_cstr(&acc.text) : ar_strdup(a, "");

  /* Assistant content blocks: text + tool_use. A cancelled turn keeps the
   * streamed text and drops half-received tool calls. */
  sb cj;
  sb_init(&cj, a);
  sb_addc(&cj, '[');
  int firstblk = 1;
  if (r.cancelled) {
    if (acc.text.len) {
      sb_adds(&cj, "{\"type\":\"text\",\"text\":");
      json_quote(&cj, sb_cstr(&acc.text), acc.text.len);
      sb_addc(&cj, '}');
      firstblk = 0;
    }
  } else {
    if (acc.text.len) {
      sb_adds(&cj, "{\"type\":\"text\",\"text\":");
      json_quote(&cj, sb_cstr(&acc.text), acc.text.len);
      sb_addc(&cj, '}');
      firstblk = 0;
    }
    for (size_t i = 0; i < acc.ncalls; i++) {
      if (!firstblk) sb_addc(&cj, ',');
      firstblk = 0;
      sb_adds(&cj, "{\"type\":\"tool_use\",\"id\":");
      json_quote(&cj, acc.calls[i].id, strlen(acc.calls[i].id));
      sb_adds(&cj, ",\"name\":");
      json_quote(&cj, acc.calls[i].name, strlen(acc.calls[i].name));
      sb_adds(&cj, ",\"input\":");
      json_write(&cj, acc.calls[i].input);
      sb_addc(&cj, '}');
    }
  }
  sb_addc(&cj, ']');
  r.content_json = sb_cstr(&cj);

  if (firstblk == 0) {
    if (r.cancelled)
      append_message(s, k, "assistant", r.content_json, NULL, "cancelled");
    else
      append_message(s, k, "assistant", r.content_json, &r.usage,
                     stop_name(r.stop));
  }
  return r;
}

/* ================================= the loop ============================= */

static void cancelled_result(Arena *a, ToolResult *r) {
  memset(r, 0, sizeof *r);
  r->content = CANCELLED_CONTENT;
  r->is_error = 1;
  r->original_bytes = (int)strlen(CANCELLED_CONTENT);
  (void)a;
}

TurnResult agent_run(Session *s, AgentKind k) {
  TurnResult tr;
  memset(&tr, 0, sizeof tr);
  tr.text = ar_strdup(turn_arena, "");
  for (int round = 0; round < MAX_ROUNDS; round++) {
    if (g_cancel) {
      tr.cancelled = 1;
      tr.stop = STOP_CANCELLED;
      return tr;
    }
    Round r = do_round(s, k);
    if (r.error) {
      tr.error = r.error;
      tr.stop = STOP_OTHER;
      return tr;
    }
    if (r.cancelled) {
      tr.cancelled = 1;
      tr.stop = STOP_CANCELLED;
      return tr;
    }
    if (r.text && *r.text) tr.text = r.text;
    if (r.ncalls == 0) {
      tr.stop = r.stop;
      return tr;
    }
    for (size_t i = 0; i < r.ncalls; i++) {
      Call *c = &r.calls[i];
      append_tool_use(s, k, c->id, c->name, c->input);
      ToolResult result;
      memset(&result, 0, sizeof result);
      if (g_cancel) {
        cancelled_result(turn_arena, &result);
      } else {
        render_tool_start(c->name, c->input);
        const ToolDef *td = tool_find(c->name);
        if (!td) {
          result.content = xfmt(turn_arena, "unknown tool: %s", c->name);
          result.is_error = 1;
        } else {
          ToolCtx ctx = {s, k, turn_arena, c->id};
          td->run(c->input, &ctx, &result);
        }
        render_tool_end(c->name, c->input, &result);
      }
      append_tool_result(s, k, c->id, result.is_error, result.content,
                         result.truncated, result.original_bytes);
      if (result.fatal) {
        if (result.fatal_cancel) {
          tr.cancelled = 1;
          tr.error_reported = 1;
          tr.stop = STOP_CANCELLED;
        } else {
          tr.error = (char *)result.content;
          tr.error_reported = 1;
          tr.stop = STOP_OTHER;
        }
        return tr;
      }
      if (g_cancel) {
        /* The remaining calls of this assistant message still need results. */
        for (size_t k2 = i + 1; k2 < r.ncalls; k2++) {
          Call *c2 = &r.calls[k2];
          append_tool_use(s, k, c2->id, c2->name, c2->input);
          ToolResult cr;
          cancelled_result(turn_arena, &cr);
          append_tool_result(s, k, c2->id, 1, cr.content, 0, cr.original_bytes);
        }
        tr.cancelled = 1;
        tr.stop = STOP_CANCELLED;
        return tr;
      }
    }
  }
  tr.stop = STOP_LOOP_CAP;
  return tr;
}

TurnResult agent_user_turn(Session *s, AgentKind k, const char *text) {
  Arena *a = turn_arena;
  sb cj;
  sb_init(&cj, a);
  sb_adds(&cj, "[{\"type\":\"text\",\"text\":");
  json_quote(&cj, text, strlen(text));
  sb_adds(&cj, "}]");
  append_message(s, k, "user", sb_cstr(&cj), NULL, NULL);
  return agent_run(s, k);
}

ToolResult agent_delegate(Session *s, AgentKind from, AgentKind to,
                          const char *brief, const char *parent_call_id) {
  Arena *a = turn_arena;
  ToolResult out;
  memset(&out, 0, sizeof out);
  const char *pcid = parent_call_id ? parent_call_id : "";
  append_delegate_start(s, from, to, pcid, brief);
  sb cj;
  sb_init(&cj, a);
  sb_adds(&cj, "[{\"type\":\"text\",\"text\":");
  json_quote(&cj, brief, strlen(brief));
  sb_adds(&cj, "}]");
  append_message(s, to, "user", sb_cstr(&cj), NULL, NULL);
  render_delegate_started();
  TurnResult r = agent_run(s, to);
  const char *summary = r.text ? r.text : "";
  append_delegate_end(s, from, to, pcid, summary);
  if (r.cancelled) {
    out.content = CANCELLED_CONTENT;
    out.is_error = 1;
    out.fatal = 1;
    out.fatal_cancel = 1;
  } else if (r.error) {
    out.content = r.error;
    out.is_error = 1;
    out.fatal = 1;
  } else if (r.stop == STOP_LOOP_CAP) {
    out.content = LOOP_CAP_MSG;
    out.is_error = 1;
  } else {
    out.content = summary;
  }
  out.original_bytes = (int)strlen(out.content);
  return out;
}

/* --------------------------------- debug --------------------------------- */

int run_debug_prompt(const char *text) {
  Arena *a = turn_arena;
  AgentKind k = AGENT_CODER;
  Provider p = agent_provider(k);
  const char *model = agent_model(k);
  char cwd[PATH_MAX];
  if (!getcwd(cwd, sizeof cwd)) cwd[0] = 0;
  char *system = render_system(a, k, model, cwd, "", "none");
  Msg *msgs = ar_alloc(a, sizeof(Msg));
  memset(msgs, 0, sizeof *msgs);
  msgs[0].role = 0;
  msg_add(&msgs[0], text_block(a, text));
  size_t ntools = 0;
  const ToolDef **tools = tools_for_agent(k, &ntools);
  char *body = build_body(a, p, system, msgs, 1, model, tools, ntools, 0, 1024);

  char *key = getenv(provider_key_var(p));
  if (!key) {
    fprintf(stderr, "tinyagent: %s is not set\n", provider_key_var(p));
    return 2;
  }
  char *url;
  const char *headers[4];
  size_t nh = 0;
  headers[nh++] = "Content-Type: application/json";
  if (p == PROVIDER_OPENAI) {
    url = xfmt(a, "%s/chat/completions", provider_base_url(a, p));
    headers[nh++] = xfmt(a, "Authorization: Bearer %s", key);
  } else {
    url = xfmt(a, "%s/v1/messages", provider_base_url(a, p));
    headers[nh++] = xfmt(a, "x-api-key: %s", key);
    headers[nh++] = "anthropic-version: 2023-06-01";
  }
  HttpResponse r = http_post(url, headers, nh, body, strlen(body), NULL, NULL);
  if (r.body) fprintf(stderr, "%s\n", r.body);
  char *err = response_error(a, &r, p);
  if (err) {
    fprintf(stderr, "tinyagent: %s\n", err);
    return 1;
  }
  return 0;
}
