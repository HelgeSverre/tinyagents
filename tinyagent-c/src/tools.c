/* The tool catalog: bash, grep, read, write, read_history, task_*, delegate.
 * A plain table of {name, description, JSON Schema, run} — the per-agent
 * subsets are picked by name. Tool outputs are captured, not echoed: the
 * transcript shows the call line and result line only. */
#include "tinyagent.h"

/* --------------------------------------------------------------- helpers */

static double now_s(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

static void set_ok(ToolResult *r, const char *s) {
  r->content = s;
  r->is_error = 0;
  r->truncated = 0;
  r->original_bytes = (int)strlen(s);
}

static void set_err(ToolResult *r, const char *s) {
  r->content = s;
  r->is_error = 1;
  r->truncated = 0;
  r->original_bytes = (int)strlen(s);
}

static int is_probably_binary(const char *s, size_t n) {
  size_t lim = n < 8192 ? n : 8192;
  for (size_t i = 0; i < lim; i++) {
    unsigned char c = (unsigned char)s[i];
    if (c == 0) return 1;
    if (c < 9 || (c > 13 && c < 32)) return 1;
  }
  return 0;
}

/* --------------------------------------------------------------- bash tool */

static void kill_group(pid_t pgid) {
  kill(-pgid, SIGTERM);
  double end = now_s() + 2.0;
  for (;;) {
    int wst;
    pid_t w = waitpid(pgid, &wst, WNOHANG);
    if (w == pgid) break;
    if (kill(-pgid, 0) != 0) break;
    if (now_s() > end) {
      kill(-pgid, SIGKILL);
      break;
    }
    struct timeval tv = {0, 50000};
    select(0, NULL, NULL, NULL, &tv);
  }
  for (;;) {
    if (waitpid(pgid, NULL, 0) >= 0) break;
    if (errno != EINTR) break;
  }
}

static int tool_bash(const jval *input, ToolCtx *ctx, ToolResult *out) {
  const char *cmd = jstr(input, "command");
  if (!*cmd) {
    set_err(out, ar_strdup(ctx->a, "bad input: `command` must be a string"));
    return 0;
  }
  long long timeout = jint(input, "timeout_s", 120);
  if (timeout <= 0) timeout = 120;

  int pfd[2];
  if (pipe(pfd) != 0) {
    set_err(out, ar_strdup(ctx->a, "cannot create pipe"));
    return 0;
  }
  pid_t pid = fork();
  if (pid == 0) {
    setsid();
    int null = open("/dev/null", O_RDONLY);
    if (null >= 0) dup2(null, STDIN_FILENO);
    dup2(pfd[1], STDOUT_FILENO);
    dup2(pfd[1], STDERR_FILENO);
    close(pfd[0]);
    close(pfd[1]);
    if (null >= 0) close(null);
    signal(SIGPIPE, SIG_DFL);
    execlp("bash", "bash", "-c", cmd, (char *)NULL);
    _exit(127);
  }
  if (pid < 0) {
    close(pfd[0]);
    close(pfd[1]);
    set_err(out, ar_strdup(ctx->a, "cannot spawn bash"));
    return 0;
  }
  close(pfd[1]);
  fcntl(pfd[0], F_SETFL, O_NONBLOCK);

  const size_t max_bytes = 100 * 1024;
  const size_t max_lines = 2000;
  sb captured;
  sb_init(&captured, ctx->a);
  size_t seen = 0, lines = 0;
  int truncated = 0;
  int eof = 0;

  enum { END_EXIT, END_TIMEOUT, END_CANCEL } ending = END_EXIT;
  int code = 0;
  double deadline = now_s() + (double)timeout;

  for (;;) {
    if (g_cancel) {
      kill_group(pid);
      ending = END_CANCEL;
      break;
    }
    if (now_s() > deadline) {
      kill_group(pid);
      ending = END_TIMEOUT;
      break;
    }
    fd_set rf;
    FD_ZERO(&rf);
    FD_SET(pfd[0], &rf);
    struct timeval tv = {0, 100000};
    int sel = select(pfd[0] + 1, &rf, NULL, NULL, &tv);
    if (sel > 0) {
      for (;;) {
        char buf[8192];
        ssize_t n = read(pfd[0], buf, sizeof buf);
        if (n == 0) {
          eof = 1;
          break;
        }
        if (n < 0) {
          if (errno == EINTR) continue;
          break;
        }
        seen += (size_t)n;
        for (ssize_t k = 0; k < n; k++) {
          if (truncated) break;
          if (captured.len >= max_bytes || lines >= max_lines) {
            truncated = 1;
            break;
          }
          sb_addc(&captured, buf[k]);
          if (buf[k] == '\n') lines++;
        }
      }
    }
    int wst;
    pid_t w = waitpid(pid, &wst, WNOHANG);
    if (w == pid) {
      /* Drain whatever is still buffered before reporting the exit. */
      for (;;) {
        char buf[8192];
        ssize_t n = read(pfd[0], buf, sizeof buf);
        if (n <= 0) break;
        seen += (size_t)n;
        for (ssize_t k = 0; k < n && !truncated; k++) {
          if (captured.len >= max_bytes || lines >= max_lines) {
            truncated = 1;
            break;
          }
          sb_addc(&captured, buf[k]);
          if (buf[k] == '\n') lines++;
        }
      }
      code = WIFEXITED(wst) ? WEXITSTATUS(wst)
                            : 128 + (WIFSIGNALED(wst) ? WTERMSIG(wst) : 0);
      ending = END_EXIT;
      break;
    }
    if (eof) {
      struct timeval tiny = {0, 50000};
      select(0, NULL, NULL, NULL, &tiny);
    }
  }
  close(pfd[0]);

  char *content = NULL;
  if (ending == END_CANCEL) {
    content = ar_strdup(ctx->a, "[cancelled by user]");
    set_err(out, content);
    out->truncated = truncated;
    out->original_bytes = (int)seen;
    return 0;
  }
  sb body;
  sb_init(&body, ctx->a);
  sb_adds(&body, captured.len ? sb_cstr(&captured) : "");
  if (ending == END_TIMEOUT) {
    if (body.len && body.buf[body.len - 1] != '\n') sb_addc(&body, '\n');
    sb_addf(&body, "killed after %llds timeout", timeout);
    content = sb_cstr(&body);
    set_err(out, content);
  } else {
    if (body.len && body.buf[body.len - 1] != '\n') sb_addc(&body, '\n');
    sb_addf(&body, "exit=%d", code);
    content = sb_cstr(&body);
    set_ok(out, content);
  }
  out->truncated = truncated;
  out->original_bytes = (int)seen;
  return 0;
}

/* --------------------------------------------------------------- read tool */

static int tool_read(const jval *input, ToolCtx *ctx, ToolResult *out) {
  const char *path = jstr(input, "path");
  if (!*path) {
    set_err(out, ar_strdup(ctx->a, "bad input: `path` must be a string"));
    return 0;
  }
  if (!path_exists(path)) {
    set_err(out, xfmt(ctx->a, "file not found: %s", path));
    return 0;
  }
  if (path_is_dir(path)) {
    set_err(out, xfmt(ctx->a, "is a directory: %s", path));
    return 0;
  }
  size_t len = 0;
  char *data = read_file(ctx->a, path, &len);
  if (!data) {
    set_err(out, xfmt(ctx->a, "cannot read: %s", path));
    return 0;
  }
  if (is_probably_binary(data, len)) {
    set_err(out, xfmt(ctx->a, "binary file rejected: %s", path));
    return 0;
  }
  long long offset = jint(input, "offset", 1);
  long long limit = jint(input, "limit", 2000);
  if (offset < 1) offset = 1;
  if (limit < 0) limit = 0;

  size_t total = 1;
  for (size_t i = 0; i < len; i++)
    if (data[i] == '\n') total++;
  size_t skip = (size_t)(offset - 1);
  if (skip > total) skip = total;
  size_t count = (size_t)limit;
  if (count > total - skip) count = total - skip;

  sb body;
  sb_init(&body, ctx->a);
  size_t pos = 0, line = 0, taken = 0;
  while (pos <= len && line < total) {
    size_t start = pos;
    while (pos < len && data[pos] != '\n') pos++;
    size_t end = pos;
    if (line >= skip && taken < count) {
      if (taken) sb_addc(&body, '\n');
      sb_addn(&body, data + start, end - start);
      taken++;
    }
    if (pos < len) pos++;
    line++;
    if (line >= skip + count) break;
  }
  char *text = sb_cstr(&body);
  char *content =
      xfmt(ctx->a, "%s:%zu-%zu (of %zu)\n%s", path, skip + 1, skip + taken,
           total, text);
  set_ok(out, content);
  out->truncated = (skip + taken) < total;
  out->original_bytes = (int)strlen(text);
  return 0;
}

/* -------------------------------------------------------------- write tool */

static int tool_write(const jval *input, ToolCtx *ctx, ToolResult *out) {
  const char *path = jstr(input, "path");
  const char *content = jstr(input, "content");
  if (!*path) {
    set_err(out, ar_strdup(ctx->a, "bad input: `path` must be a string"));
    return 0;
  }
  if (write_file(path, content, strlen(content), 0644) != 0) {
    set_err(out, xfmt(ctx->a, "cannot write %s: %s", path, strerror(errno)));
    return 0;
  }
  set_ok(out, xfmt(ctx->a, "wrote %zu bytes to %s", strlen(content), path));
  return 0;
}

/* --------------------------------------------------------------- grep tool */

static int have_rg(void) {
  int rc = system("command -v rg >/dev/null 2>&1");
  return rc == 0;
}

static int tool_grep(const jval *input, ToolCtx *ctx, ToolResult *out) {
  const char *pattern = jstr(input, "pattern");
  if (!*pattern) {
    set_err(out, ar_strdup(ctx->a, "bad input: `pattern` must be a string"));
    return 0;
  }
  const char *path = jstr(input, "path");
  if (!*path) path = ".";
  const char *glob = jstr(input, "glob");
  int ci = jboolv(input, "case_insensitive", 0);

  sb cmd;
  sb_init(&cmd, ctx->a);
  if (have_rg()) {
    sb_adds(&cmd, "rg --no-heading --line-number --color=never");
    if (ci) sb_adds(&cmd, " -i");
    if (*glob) {
      sb_adds(&cmd, " --glob ");
      sb_adds(&cmd, shell_quote(ctx->a, glob));
    }
    sb_adds(&cmd, " -- ");
    sb_adds(&cmd, shell_quote(ctx->a, pattern));
    sb_addc(&cmd, ' ');
    sb_adds(&cmd, shell_quote(ctx->a, path));
  } else {
    sb_adds(&cmd, ci ? "grep -Rni " : "grep -Rn ");
    sb_adds(&cmd, shell_quote(ctx->a, pattern));
    sb_addc(&cmd, ' ');
    sb_adds(&cmd, shell_quote(ctx->a, path));
  }
  sb_adds(&cmd, " 2>&1");

  FILE *f = popen(sb_cstr(&cmd), "r");
  if (!f) {
    set_err(out, ar_strdup(ctx->a, "cannot run grep"));
    return 0;
  }
  sb b;
  sb_init(&b, ctx->a);
  size_t total = 0;
  char buf[4096];
  size_t n;
  while ((n = fread(buf, 1, sizeof buf, f)) > 0) {
    total += n;
    if (b.len < 100 * 1024) {
      size_t room = 100 * 1024 - b.len;
      sb_addn(&b, buf, n < room ? n : room);
    }
  }
  pclose(f);
  set_ok(out, sb_cstr(&b));
  out->truncated = total > 100 * 1024;
  out->original_bytes = (int)total;
  return 0;
}

/* -------------------------------------------------------- read_history tool */

typedef struct {
  char *call_id;
  char *name;
} CallName;

static char *entry_preview(Arena *a, const char *s) {
  char *one = str_one_line(a, s);
  size_t i = 0, j = strlen(one);
  while (i < j && isspace((unsigned char)one[i])) i++;
  while (j > i && isspace((unsigned char)one[j - 1])) j--;
  char *trim = ar_strndup(a, one + i, j - i);
  return str_clip_chars(a, trim, 200);
}

static char *message_body(Arena *a, const jval *j) {
  sb b;
  sb_init(&b, a);
  jval *content = jget(j, "content");
  if (content && content->t == JARR) {
    for (size_t i = 0; i < content->u.arr.n; i++) {
      jval *blk = content->u.arr.v[i];
      const char *t = jstr(blk, "type");
      if (!strcmp(t, "text")) {
        if (b.len) sb_addc(&b, ' ');
        sb_adds(&b, jstr(blk, "text"));
      } else if (!strcmp(t, "tool_use")) {
        if (b.len) sb_addc(&b, ' ');
        sb_addf(&b, "[%s call]", jstr(blk, "name"));
      }
    }
  }
  return sb_cstr(&b);
}

static char *render_history_entry(Arena *a, size_t ix, const jval *j,
                                  const CallName *names, size_t nnames) {
  const char *type = jstr(j, "type");
  sb who, body;
  sb_init(&who, a);
  sb_init(&body, a);
  if (!strcmp(type, "message")) {
    sb_addf(&who, "%s/%s", jstr(j, "agent"), jstr(j, "role"));
    sb_adds(&body, message_body(a, j));
  } else if (!strcmp(type, "tool_use")) {
    sb_addf(&who, "%s/%s", jstr(j, "agent"), jstr(j, "name"));
    jval *in = jget(j, "input");
    if (in) json_write(&body, in);
  } else if (!strcmp(type, "tool_result")) {
    const char *name = "?";
    for (size_t i = 0; i < nnames; i++)
      if (!strcmp(names[i].call_id, jstr(j, "call_id"))) name = names[i].name;
    sb_addf(&who, "%s/%s", jstr(j, "agent"), name);
    if (jboolv(j, "is_error", 0)) sb_adds(&body, "[error] ");
    sb_adds(&body, jstr(j, "content"));
  } else if (!strcmp(type, "delegate_start")) {
    sb_addf(&who, "%s→%s", jstr(j, "from"), jstr(j, "to"));
    sb_adds(&body, jstr(j, "brief"));
  } else if (!strcmp(type, "delegate_end")) {
    sb_addf(&who, "%s→%s", jstr(j, "from"), jstr(j, "to"));
    sb_adds(&body, jstr(j, "summary"));
  } else if (!strcmp(type, "session_start")) {
    sb_addf(&who, "-");
    sb_addf(&body, "model=%s cwd=%s", jstr(j, "model"), jstr(j, "cwd"));
  }
  char *prev = entry_preview(a, sb_cstr(&body));
  return xfmt(a, "[%zu] %s %s %s: %s", ix, jstr(j, "ts"), type,
              sb_cstr(&who), prev);
}

static int tool_read_history(const jval *input, ToolCtx *ctx, ToolResult *out) {
  Arena *a = ctx->a;
  RawLog raw;
  session_raw(ctx->session, a, &raw);
  long long n = (long long)raw.n;

  if (jhas(input, "expand_index")) {
    long long idx = jint(input, "expand_index", -1);
    if (idx >= 0 && idx < n) {
      set_ok(out, ar_strdup(a, raw.lines[idx]));
    } else {
      set_err(out, xfmt(a, "no entry at index %lld (entries 0..%lld)", idx,
                        n - 1));
    }
    return 0;
  }

  long long offset = jint(input, "offset", 0);
  long long limit = jint(input, "limit", 20);
  if (offset < 0) offset = 0;
  if (limit < 0) limit = 0;
  const char *role = jstr(input, "role");
  const char *query = jstr(input, "query");
  jval *types = jget(input, "types");

  CallName *names = ar_zalloc(a, (raw.n + 1) * sizeof(CallName));
  size_t nnames = 0;
  sb res;
  sb_init(&res, a);
  long long taken = 0;
  for (size_t i = 0; i < raw.n; i++) {
    jval *j = raw.json[i];
    const char *type = jstr(j, "type");
    if (!strcmp(type, "tool_use") && nnames <= raw.n) {
      names[nnames].call_id = ar_strdup(a, jstr(j, "call_id"));
      names[nnames].name = ar_strdup(a, jstr(j, "name"));
      nnames++;
    }
    if ((long long)i < offset) continue;
    if (taken >= limit) break;
    int keep = 1;
    if (types && types->t == JARR) {
      keep = 0;
      for (size_t k = 0; k < types->u.arr.n; k++) {
        jval *tv = types->u.arr.v[k];
        if (tv->t == JSTR && !strcmp(tv->u.str.s, type)) keep = 1;
      }
    }
    if (keep && *role && strcmp(jstr(j, "role"), role) != 0) keep = 0;
    char *line = render_history_entry(a, i, j, names, nnames);
    if (keep && *query && !str_contains_ci(line, query)) keep = 0;
    if (keep) {
      if (res.len) sb_addc(&res, '\n');
      sb_adds(&res, line);
      taken++;
    }
  }
  if (res.len == 0)
    set_ok(out, xfmt(a, "no matching entries (entries 0..%lld)", n - 1));
  else
    set_ok(out, sb_cstr(&res));
  return 0;
}

/* --------------------------------------------------------------- task tools */

static int tool_task_create(const jval *input, ToolCtx *ctx, ToolResult *out) {
  const char *title = jstr(input, "title");
  jval *items = jget(input, "items");
  size_t n = (items && items->t == JARR) ? items->u.arr.n : 0;
  const char **v = ar_zalloc(ctx->a, (n + 1) * sizeof(char *));
  for (size_t i = 0; i < n; i++) {
    jval *it = items->u.arr.v[i];
    v[i] = (it && it->t == JSTR) ? it->u.str.s : "";
  }
  TaskList *t = task_create(ctx->a, ctx->session->id, title, v, n);
  set_ok(out, xfmt(ctx->a, "task list created (%s, %zu items)", t->id, n));
  return 0;
}

static int tool_task_update(const jval *input, ToolCtx *ctx, ToolResult *out) {
  const char *id = jstr(input, "id");
  jval *st = jget(input, "status");
  jval *tx = jget(input, "text");
  const char *status = (st && st->t == JSTR) ? st->u.str.s : NULL;
  const char *text = (tx && tx->t == JSTR) ? tx->u.str.s : NULL;
  int rc = task_update(ctx->a, ctx->session->id, id, status, text);
  if (rc == -1) {
    set_err(out, ar_strdup(ctx->a, "no active task list"));
  } else if (rc == -2) {
    set_err(out, xfmt(ctx->a, "no such item: %s", id));
  } else {
    set_ok(out, xfmt(ctx->a, "updated %s", id));
  }
  return 0;
}

static int tool_task_list(const jval *input, ToolCtx *ctx, ToolResult *out) {
  (void)input;
  TaskList *t = task_find_active(ctx->a, ctx->session->id);
  set_ok(out, t ? task_markdown(ctx->a, t)
                : ar_strdup(ctx->a, "no active task list"));
  return 0;
}

static int tool_task_get_active(const jval *input, ToolCtx *ctx,
                                ToolResult *out) {
  (void)input;
  TaskList *t = task_find_active(ctx->a, ctx->session->id);
  set_ok(out, task_file_json(ctx->a, t));
  return 0;
}

/* ----------------------------------------------------------- delegate tool */

static int tool_delegate(const jval *input, ToolCtx *ctx, ToolResult *out) {
  const char *agent = jstr(input, "agent");
  const char *brief = jstr(input, "brief");
  AgentKind target;
  if (!agent_parse(agent, &target)) {
    set_err(out, xfmt(ctx->a, "unknown agent: %s", agent));
    return 0;
  }
  if (target == ctx->agent) {
    set_err(out, xfmt(ctx->a, "%s cannot delegate to itself", agent));
    return 0;
  }
  *out = agent_delegate(ctx->session, ctx->agent, target, brief, ctx->call_id);
  return 0;
}

/* ----------------------------------------------------------------- schemas */

#define S(x) x

static const ToolDef bash_tool = {
    "bash",
    "Run a shell command via `bash -c`. Captures stdout+stderr, truncates at "
    "100KB/2000 lines, reports exit=<n>.",
    S("{\"type\":\"object\",\"properties\":{"
      "\"command\":{\"type\":\"string\",\"description\":\"Shell command to "
      "execute.\"},"
      "\"timeout_s\":{\"type\":\"integer\",\"description\":\"Timeout in "
      "seconds (default 120).\"}},"
      "\"required\":[\"command\"]}"),
    tool_bash};

static const ToolDef read_tool = {
    "read", "Read a text file. Returns the requested line range.",
    S("{\"type\":\"object\",\"properties\":{"
      "\"path\":{\"type\":\"string\",\"description\":\"Absolute or relative "
      "file path.\"},"
      "\"offset\":{\"type\":\"integer\",\"description\":\"1-indexed line to "
      "start from.\"},"
      "\"limit\":{\"type\":\"integer\",\"description\":\"Max number of lines "
      "to return (default 2000).\"}},"
      "\"required\":[\"path\"]}"),
    tool_read};

static const ToolDef write_tool = {
    "write", "Write a file. Creates parent directories. Overwrites freely.",
    S("{\"type\":\"object\",\"properties\":{"
      "\"path\":{\"type\":\"string\",\"description\":\"File path to write.\"},"
      "\"content\":{\"type\":\"string\",\"description\":\"Full file "
      "contents.\"}},"
      "\"required\":[\"path\",\"content\"]}"),
    tool_write};

static const ToolDef grep_tool = {
    "grep",
    "Search file contents with ripgrep (falls back to grep -R). Respects "
    ".gitignore when rg is present.",
    S("{\"type\":\"object\",\"properties\":{"
      "\"pattern\":{\"type\":\"string\",\"description\":\"Regex pattern "
      "(rg-flavored).\"},"
      "\"path\":{\"type\":\"string\",\"description\":\"Path to search in "
      "(default .).\"},"
      "\"glob\":{\"type\":\"string\",\"description\":\"Glob filter, e.g. "
      "'*.c'.\"},"
      "\"case_insensitive\":{\"type\":\"boolean\"}},"
      "\"required\":[\"pattern\"]}"),
    tool_grep};

static const ToolDef read_history_tool = {
    "read_history",
    "Read summaries of older session entries. Use expand_index for a single "
    "full entry.",
    S("{\"type\":\"object\",\"properties\":{"
      "\"offset\":{\"type\":\"integer\",\"description\":\"Entry index "
      "(0-based) where the scan starts.\"},"
      "\"limit\":{\"type\":\"integer\",\"description\":\"Max entries "
      "returned. Default 20.\"},"
      "\"types\":{\"type\":\"array\",\"items\":{\"type\":\"string\"},"
      "\"description\":\"Filter by entry type (message/tool_use/…).\"},"
      "\"role\":{\"type\":\"string\",\"description\":\"Filter messages by "
      "role.\"},"
      "\"query\":{\"type\":\"string\",\"description\":\"Case-insensitive "
      "substring of the rendered entry.\"},"
      "\"expand_index\":{\"type\":\"integer\",\"description\":\"Return full "
      "entry at this 0-based index.\"}}}"),
    tool_read_history};

static const ToolDef task_create_tool = {
    "task_create", "Create a new task list for this session. Archives any "
    "prior list.",
    S("{\"type\":\"object\",\"properties\":{"
      "\"title\":{\"type\":\"string\"},"
      "\"items\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}}},"
      "\"required\":[\"title\",\"items\"]}"),
    tool_task_create};

static const ToolDef task_update_tool = {
    "task_update", "Update the status or text of a task item.",
    S("{\"type\":\"object\",\"properties\":{"
      "\"id\":{\"type\":\"string\",\"description\":\"Item id like t1, t2 …\"},"
      "\"status\":{\"type\":\"string\",\"description\":\"pending|in_progress|"
      "done|skipped\"},"
      "\"text\":{\"type\":\"string\",\"description\":\"Optional: replace item "
      "text.\"}},"
      "\"required\":[\"id\"]}"),
    tool_task_update};

static const ToolDef task_list_tool = {
    "task_list", "Show the active task list as markdown.",
    S("{\"type\":\"object\",\"properties\":{}}"), tool_task_list};

static const ToolDef task_get_active_tool = {
    "task_get_active",
    "Return the active task file's JSON verbatim, or null.",
    S("{\"type\":\"object\",\"properties\":{}}"), tool_task_get_active};

static const ToolDef delegate_tool = {
    "delegate",
    "Hand off to another agent (explorer|planner|coder, never yourself). "
    "Returns its final text.",
    S("{\"type\":\"object\",\"properties\":{"
      "\"agent\":{\"type\":\"string\",\"description\":\"Target agent: "
      "explorer | planner | coder (not yourself)\"},"
      "\"brief\":{\"type\":\"string\",\"description\":\"Task description / "
      "question for the sub-agent.\"}},"
      "\"required\":[\"agent\",\"brief\"]}"),
    tool_delegate};

/* Order matches the prompt catalog. */
static const ToolDef *const all_tools[] = {
    &bash_tool,       &grep_tool,
    &read_tool,       &write_tool,
    &read_history_tool, &task_create_tool,
    &task_update_tool,  &task_list_tool,
    &task_get_active_tool, &delegate_tool,
};

const ToolDef *tool_find(const char *name) {
  for (size_t i = 0; i < sizeof(all_tools) / sizeof(all_tools[0]); i++)
    if (!strcmp(all_tools[i]->name, name)) return all_tools[i];
  return NULL;
}

const ToolDef **tools_for_agent(AgentKind k, size_t *n) {
  static const ToolDef *out[16];
  size_t m = 0;
  for (size_t i = 0; i < sizeof(all_tools) / sizeof(all_tools[0]); i++)
    if (agent_has_tool(k, all_tools[i]->name)) out[m++] = all_tools[i];
  *n = m;
  return out;
}

/* -------------------------------------------------------- human summaries */

static char *clip_arg(Arena *a, const char *s) {
  char *one = str_one_line(a, s);
  return str_clip_total(a, one, 80);
}

char *tool_arg_summary(Arena *a, const char *name, const jval *input) {
  sb b;
  sb_init(&b, a);
  if (!strcmp(name, "bash")) {
    sb_adds(&b, jstr(input, "command"));
  } else if (!strcmp(name, "read") || !strcmp(name, "write")) {
    sb_adds(&b, jstr(input, "path"));
  } else if (!strcmp(name, "grep")) {
    sb_adds(&b, jstr(input, "pattern"));
    if (jhas(input, "path") && *jstr(input, "path"))
      sb_addf(&b, " in %s", jstr(input, "path"));
  } else if (!strcmp(name, "read_history")) {
    if (jhas(input, "expand_index"))
      sb_addf(&b, "expand %lld", jint(input, "expand_index", 0));
    else
      sb_addf(&b, "%lld+%lld", jint(input, "offset", 0),
              jint(input, "limit", 20));
  } else if (!strcmp(name, "task_create")) {
    sb_adds(&b, jstr(input, "title"));
  } else if (!strcmp(name, "task_update")) {
    sb_adds(&b, jstr(input, "id"));
    sb_addc(&b, ' ');
    if (jhas(input, "status"))
      sb_adds(&b, jstr(input, "status"));
    else
      sb_adds(&b, "text");
  }
  return clip_arg(a, sb_cstr(&b));
}

static char *clip_first_line(Arena *a, const char *s) {
  const char *nl = strchr(s, '\n');
  size_t n = nl ? (size_t)(nl - s) : strlen(s);
  char *line = ar_strndup(a, s, n);
  return str_clip_total(a, line, 80);
}

char *tool_result_summary(Arena *a, const char *name, const jval *input,
                          const ToolResult *r) {
  if (!strcmp(r->content, "[cancelled by user]"))
    return ar_strdup(a, "cancelled");
  if (!strcmp(name, "bash")) {
    const char *content = r->content;
    const char *last_nl = NULL;
    for (const char *p = content; *p; p++)
      if (*p == '\n') last_nl = p;
    const char *last = last_nl ? last_nl + 1 : content;
    if (str_starts(last, "killed after")) return ar_strdup(a, last);
    if (str_starts(last, "exit=")) {
      char *before = before_last_line(a, content);
      return xfmt(a, "%s · %d lines", last, count_lines(before));
    }
    return xfmt(a, "error: %s", clip_first_line(a, content));
  }
  if (r->is_error) return xfmt(a, "error: %s", clip_first_line(a, r->content));
  if (!strcmp(name, "read"))
    return xfmt(a, "%d lines", count_lines(after_first_line(a, r->content)));
  if (!strcmp(name, "write"))
    return xfmt(a, "%zu bytes", strlen(jstr(input, "content")));
  if (!strcmp(name, "grep")) {
    int n = 0;
    const char *p = r->content;
    while (*p) {
      const char *nl = strchr(p, '\n');
      size_t len = nl ? (size_t)(nl - p) : strlen(p);
      if (len) n++;
      if (!nl) break;
      p = nl + 1;
    }
    if (!n) return ar_strdup(a, "no matches");
    return xfmt(a, "%d matches", n);
  }
  if (!strcmp(name, "read_history")) {
    if (jhas(input, "expand_index")) return ar_strdup(a, "1 entries");
    int n = 0;
    const char *p = r->content;
    while (*p) {
      if (*p == '[') n++;
      const char *nl = strchr(p, '\n');
      if (!nl) break;
      p = nl + 1;
    }
    return xfmt(a, "%d entries", n);
  }
  return ar_strdup(a, "ok");
}
