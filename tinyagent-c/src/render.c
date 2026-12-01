/* Transcript rendering and colors (SPEC → Terminal interaction / Colors /
 * Transcript format). The transcript is plain scrollback: no alternate
 * screen, no footer. Styled items are single SGR spans closed at line end. */
#include "tinyagent.h"

int g_color = 0;
static int at_bol = 1;

static int pending_prefix_set = 0;
static AgentKind pending_agent = AGENT_CODER;

/* One flag per open delegate call: did its sub-agent actually start? */
static int *delegates;
static size_t ndelegates, cap_delegates;

void render_init(void) {
  const char *nc = getenv("NO_COLOR");
  g_color = isatty(STDOUT_FILENO) && (!nc || !*nc);
}

char *render_human(Arena *a, long long n) {
  if (n < 1000) return xfmt(a, "%lld", n);
  long long unit = n < 1000000 ? 1000 : 1000000;
  const char *suffix = n < 1000000 ? "k" : "M";
  long long tenths = (n * 10 + unit / 2) / unit;
  if (tenths % 10 == 0)
    return xfmt(a, "%lld%s", tenths / 10, suffix);
  return xfmt(a, "%lld.%lld%s", tenths / 10, tenths % 10, suffix);
}

static char *sgr(Arena *a, const char *code, const char *text) {
  if (!g_color) return ar_strdup(a, text);
  return xfmt(a, "\x1b[%sm%s\x1b[0m", code, text);
}

void render_out(const char *s) {
  if (!s || !*s) return;
  fputs(s, stdout);
  fflush(stdout);
  at_bol = s[strlen(s) - 1] == '\n';
}

void render_fresh_line(void) {
  if (!at_bol) render_out("\n");
}

void render_line(const char *s) {
  render_fresh_line();
  render_out(s);
  render_out("\n");
}

char *render_prompt_styled(Arena *a) { return sgr(a, "1", "> "); }

char *render_status_str(Arena *a, AgentKind k, const char *model, Usage u,
                        const char *cwd) {
  char *home = home_shorten(a, cwd);
  char *used = render_human(a, u.in + u.out);
  char *budget = render_human(a, context_window());
  char *line = xfmt(a, "%s · %s · %s · %s/%s", home, agent_name(k), model,
                    used, budget);
  return sgr(a, "90", line);
}

void render_print_status(AgentKind k, const char *model, Usage u,
                         const char *cwd) {
  Arena *a = arena_new(4096);
  char *line = render_status_str(a, k, model, u, cwd);
  render_line(line);
  arena_destroy(a);
}

/* --------------------------------------------------------------- transcript */

void render_round_start(AgentKind k) {
  pending_prefix_set = 1;
  pending_agent = k;
}

void render_text(const char *text) {
  if (!text || !*text) return;
  if (!pending_prefix_set) {
    render_out(text);
    return;
  }
  size_t i = 0, n = strlen(text);
  while (i < n && (text[i] == ' ' || text[i] == '\n' || text[i] == '\r' ||
                   text[i] == '\t'))
    i++;
  if (i >= n) return; /* a whitespace-only chunk prints nothing */
  pending_prefix_set = 0;
  render_fresh_line();
  Arena *a = arena_new(2048);
  char *label = sgr(a, pending_agent == AGENT_PLANNER
                            ? "1;33"
                            : pending_agent == AGENT_EXPLORER ? "1;35"
                                                              : "1;36",
                    xfmt(a, "[%s]", agent_name(pending_agent)));
  render_out(label);
  render_out(" ");
  render_out(text + i);
  arena_destroy(a);
}

static void push_delegate(void) {
  if (ndelegates == cap_delegates) {
    cap_delegates = cap_delegates ? cap_delegates * 2 : 8;
    delegates = realloc(delegates, cap_delegates * sizeof(int));
  }
  delegates[ndelegates++] = 0;
}

void render_delegate_started(void) {
  if (ndelegates) delegates[ndelegates - 1] = 1;
}

void render_tool_start(const char *name, const jval *input) {
  Arena *a = arena_new(4096);
  if (!strcmp(name, "delegate")) {
    push_delegate();
    char *brief = str_take_chars(a, str_one_line(a, jstr(input, "brief")), 60);
    char *body = xfmt(a, "delegate(%s, \"%s\")", jstr(input, "agent"), brief);
    char *line = xfmt(a, "  %s", sgr(a, "35", xfmt(a, "∘ %s", body)));
    render_line(line);
  } else {
    char *args = tool_arg_summary(a, name, input);
    char *body = xfmt(a, "%s(%s)", name, args);
    char *line = xfmt(a, "  %s", sgr(a, "33", xfmt(a, "⊙ %s", body)));
    render_line(line);
  }
  arena_destroy(a);
}

void render_tool_end(const char *name, const jval *input, const ToolResult *r) {
  Arena *a = arena_new(4096);
  if (!strcmp(name, "delegate")) {
    int started = 0;
    if (ndelegates) {
      started = delegates[--ndelegates];
    }
    if (!started) {
      char *sum = tool_result_summary(a, name, input, r);
      char *line = xfmt(a, "    %s", sgr(a, "90", xfmt(a, "→ %s", sum)));
      render_line(line);
    } else if (!strcmp(r->content, "[cancelled by user]")) {
      char *line = xfmt(a, "  %s", sgr(a, "35", "∘ delegate → cancelled"));
      render_line(line);
    } else if (r->is_error) {
      char *msg = str_clip_total(a, first_line_ptr(r->content), 80);
      char *line =
          xfmt(a, "  %s", sgr(a, "35", xfmt(a, "∘ delegate → error: %s", msg)));
      render_line(line);
    } else {
      char *line = xfmt(a, "  %s",
                        sgr(a, "35",
                            xfmt(a, "∘ delegate → %zu chars",
                                 str_utf8_len(r->content))));
      render_line(line);
    }
  } else {
    char *sum = tool_result_summary(a, name, input, r);
    int is_err = str_starts(sum, "error: ");
    char *line = xfmt(a, "    %s", sgr(a, is_err ? "31" : "90",
                                       xfmt(a, "→ %s", sum)));
    render_line(line);
  }
  arena_destroy(a);
}

void render_error(const char *msg) {
  Arena *a = arena_new(4096);
  render_line(sgr(a, "31", xfmt(a, "error: %s", msg)));
  arena_destroy(a);
}

void render_cancelled(void) {
  Arena *a = arena_new(512);
  render_line(sgr(a, "33", "[cancelled]"));
  arena_destroy(a);
}

/* ---------------------------------------------------------------- replay */

typedef struct {
  char *call_id;
  char *name;
  jval *input;
} ReplayCall;

void render_replay(Session *s) {
  Arena *a = turn_arena;
  RawLog raw;
  session_raw(s, a, &raw);
  ReplayCall *calls = ar_zalloc(a, (raw.n + 1) * sizeof(ReplayCall));
  size_t ncalls = 0;
  for (size_t i = 0; i < raw.n; i++) {
    jval *j = raw.json[i];
    const char *type = jstr(j, "type");
    if (!strcmp(type, "message")) {
      const char *role = jstr(j, "role");
      const char *agent = jstr(j, "agent");
      char *text = ar_zalloc(a, 1);
      size_t tl = 0;
      jval *content = jget(j, "content");
      if (content && content->t == JARR) {
        sb b;
        sb_init(&b, a);
        for (size_t k = 0; k < content->u.arr.n; k++) {
          jval *blk = content->u.arr.v[k];
          if (strcmp(jstr(blk, "type"), "text") == 0)
            sb_adds(&b, jstr(blk, "text"));
        }
        text = sb_cstr(&b);
        tl = b.len;
      }
      (void)tl;
      if (!strcmp(role, "user")) {
        if (!strcmp(agent, s->agent)) {
          render_fresh_line();
          Arena *ra = arena_new(4096);
          char *line =
              xfmt(ra, "%s%s", render_prompt_styled(ra),
                   str_one_line(ra, text));
          render_out(line);
          render_out("\n");
          arena_destroy(ra);
        }
      } else {
        AgentKind k;
        if (agent_parse(agent, &k)) {
          render_round_start(k);
          render_text(text);
          if (!strcmp(jstr(j, "stop_reason"), "cancelled")) render_cancelled();
        }
      }
    } else if (!strcmp(type, "tool_use")) {
      calls[ncalls].call_id = ar_strdup(a, jstr(j, "call_id"));
      calls[ncalls].name = ar_strdup(a, jstr(j, "name"));
      calls[ncalls].input = jget(j, "input");
      ncalls++;
      render_tool_start(calls[ncalls - 1].name, calls[ncalls - 1].input);
    } else if (!strcmp(type, "delegate_start")) {
      render_delegate_started();
    } else if (!strcmp(type, "tool_result")) {
      const char *cid = jstr(j, "call_id");
      for (size_t k = 0; k < ncalls; k++) {
        if (strcmp(calls[k].call_id, cid) != 0) continue;
        ToolResult r;
        memset(&r, 0, sizeof r);
        r.content = jstr(j, "content");
        r.is_error = jboolv(j, "is_error", 0);
        render_tool_end(calls[k].name, calls[k].input, &r);
        break;
      }
    }
  }
  render_fresh_line();
}
