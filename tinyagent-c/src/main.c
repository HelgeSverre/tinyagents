/* CLI parsing and the two entry modes: the interactive REPL and the headless
 * one-turn (`--prompt`) mode. Exit codes: 0 success, 1 runtime failure,
 * 2 usage or configuration error (SPEC → Configuration). */
#include "tinyagent.h"

#define LOOP_CAP_MSG "stopped after 50 model round-trips"

typedef struct {
  int have_agent;
  AgentKind agent;
  const char *resume; /* id or "last" */
  const char *cwd;
  const char *prompt;
  const char *debug;
  int help;
} Args;

static void usage(void) {
  fputs("tinyagent-c — minimal AI coding agent\n"
        "\n"
        "Usage: tinyagent-c [options]\n"
        "\n"
        "Options:\n"
        "  --agent <explorer|planner|coder>   The session's agent (default: coder)\n"
        "  --resume <id|last>                 Resume a prior session\n"
        "  --cwd <path>                       Working directory for a new session\n"
        "  --prompt <text>                    Run one headless turn, then exit\n"
        "  --debug-prompt <text>              One non-streaming request (coder)\n"
        "  -h, --help                         Show this help\n",
        stdout);
}

static Args parse_args(int argc, char **argv) {
  Args a;
  memset(&a, 0, sizeof a);
  for (int i = 1; i < argc; i++) {
    const char *arg = argv[i];
    if (!strcmp(arg, "-h") || !strcmp(arg, "--help")) {
      a.help = 1;
    } else if (!strcmp(arg, "--agent")) {
      if (++i >= argc) die_usage("--agent needs a value");
      if (!agent_parse(argv[i], &a.agent)) die_usage("unknown agent: %s", argv[i]);
      a.have_agent = 1;
    } else if (!strcmp(arg, "--resume")) {
      if (++i >= argc) die_usage("--resume needs a value");
      a.resume = argv[i];
    } else if (!strcmp(arg, "--cwd")) {
      if (++i >= argc) die_usage("--cwd needs a value");
      a.cwd = argv[i];
    } else if (!strcmp(arg, "--prompt")) {
      if (++i >= argc) die_usage("--prompt needs a value");
      a.prompt = argv[i];
    } else if (!strcmp(arg, "--debug-prompt")) {
      if (++i >= argc) die_usage("--debug-prompt needs a value");
      a.debug = argv[i];
    } else {
      die_usage("unknown or incomplete argument: %s", arg);
    }
  }
  return a;
}

static void ensure_keys(void) {
  const char *missing = check_keys();
  if (missing) {
    fprintf(stderr, "tinyagent: %s is not set\n", missing);
    exit(2);
  }
}

static Session *resume_session(const char *id) {
  const char *use = id;
  if (!strcmp(id, "last")) {
    char *last = session_find_last();
    if (!last) die_usage("no session to resume");
    use = last;
  }
  Session *s = session_load(use);
  if (!s) die_usage("no session %s", use);
  if (path_is_dir(s->cwd)) {
    chdir(s->cwd);
  } else {
    char buf[PATH_MAX];
    fprintf(stderr, "tinyagent: session cwd %s is gone; staying in %s\n",
            s->cwd, getcwd(buf, sizeof buf) ? buf : ".");
  }
  return s;
}

static AgentKind choose_agent(const Args *a, Session *resumed) {
  if (resumed) {
    AgentKind k;
    if (!agent_parse(resumed->agent, &k)) k = AGENT_CODER;
    if (a->have_agent && a->agent != k)
      die_usage("session %s runs the %s agent; --agent %s cannot change it",
                resumed->id, resumed->agent, agent_name(a->agent));
    return k;
  }
  return a->have_agent ? a->agent : AGENT_CODER;
}

static char *cwd_dup(void) {
  char buf[PATH_MAX];
  if (!getcwd(buf, sizeof buf)) return ar_strdup(g_arena, ".");
  return ar_strdup(g_arena, buf);
}

/* Status context for Ctrl-L. */
static Session *g_status_session;
static AgentKind g_status_agent;
static const char *g_status_model;
static char *g_status_cwd;

static char *status_cb(Arena *a) {
  Usage u = zero_usage;
  if (g_status_session) u = session_last_usage(g_status_session, g_status_agent);
  return render_status_str(a, g_status_agent, g_status_model, u, g_status_cwd);
}

static int headless(const Args *a, AgentKind k, Session *resumed,
                    const char *text) {
  (void)a;
  ensure_keys();
  render_init();
  Session *s = resumed ? resumed
                       : session_create(cwd_dup(), k, agent_model(k));
  fprintf(stderr, "session: %s\n", s->path);
  fflush(stderr);
  g_cancel = 0;
  g_in_turn = 1;
  TurnResult r = agent_user_turn(s, k, text);
  g_in_turn = 0;
  if (r.error) {
    if (!r.error_reported) render_error(r.error);
    return 1;
  }
  if (r.cancelled) {
    if (!r.error_reported) render_cancelled();
    return 1;
  }
  if (r.stop == STOP_END_TURN || r.stop == STOP_TOOL_USE) {
    render_fresh_line();
    return 0;
  }
  if (r.stop == STOP_LOOP_CAP) {
    render_error(LOOP_CAP_MSG);
    return 1;
  }
  render_fresh_line();
  fprintf(stderr, "tinyagent: turn ended with %s\n",
          r.stop == STOP_MAX_TOKENS ? "max_tokens" : "non-end_turn");
  return 1;
}

static char *read_plain_line(void) {
  Arena *a = turn_arena;
  char *line = NULL;
  size_t cap = 0;
  ssize_t n = getline(&line, &cap, stdin);
  if (n < 0) {
    free(line);
    return NULL;
  }
  char *trimmed = str_trim_dup(g_arena, line, (size_t)n);
  /* echo the submitted line (piped mode has no terminal echo) */
  render_out(line);
  if (n == 0 || line[n - 1] != '\n') render_out("\n");
  free(line);
  (void)a;
  return trimmed;
}

static int interactive(const Args *a, AgentKind k, Session *resumed) {
  (void)a;
  char *cwd = cwd_dup();
  g_status_agent = k;
  g_status_model = agent_model(k);
  g_status_cwd = cwd;
  g_status_session = resumed;

  render_init();
  term_install_guards();
  signals_install();
  g_interactive = 1;

  Usage u = resumed ? session_last_usage(resumed, k) : zero_usage;
  render_print_status(k, g_status_model, u, cwd);
  if (resumed) render_replay(resumed);

  editor_set_status_fn(status_cb);

  int tty = isatty(STDIN_FILENO) && isatty(STDOUT_FILENO);
  Session *sess = resumed;
  for (;;) {
    char *line;
    if (tty) {
      line = editor_read_line();
      if (!line) {
        render_out("\n");
        return 0;
      }
    } else {
      Arena *ra = arena_new(1024);
      render_out(render_prompt_styled(ra));
      arena_destroy(ra);
      line = read_plain_line();
      if (!line) {
        render_out("\n");
        return 0;
      }
    }

    if (!*line) continue;
    if (!strcmp(line, "/exit") || !strcmp(line, "/quit")) return 0;
    if (!strcmp(line, "/help")) {
      render_line("/help");
      render_line("/exit");
      render_line("/quit");
      continue;
    }
    if (line[0] == '/') {
      Arena *ra = arena_new(1024);
      render_line(xfmt(ra, "unknown command: %s  (try /help)", line));
      arena_destroy(ra);
      continue;
    }

    /* The key check runs on first submit, before the session or the user
     * message is written. */
    ensure_keys();
    arena_reset(turn_arena);
    if (!sess) {
      sess = session_create(cwd, k, g_status_model);
      g_status_session = sess;
    }
    g_cancel = 0;
    g_in_turn = 1;
    TurnResult r = agent_user_turn(sess, k, line);
    g_in_turn = 0;

    if (r.cancelled) {
      if (!r.error_reported) render_cancelled();
    } else if (r.error) {
      if (!r.error_reported) render_error(r.error);
    } else if (r.stop == STOP_LOOP_CAP) {
      render_error(LOOP_CAP_MSG);
    } else if (r.stop != STOP_END_TURN && r.stop != STOP_TOOL_USE) {
      render_fresh_line();
      fprintf(stderr, "tinyagent: turn ended with %s\n",
              r.stop == STOP_MAX_TOKENS ? "max_tokens" : "non-end_turn");
    } else {
      render_fresh_line();
    }
    render_print_status(k, g_status_model, session_last_usage(sess, k), cwd);
  }
}

int main(int argc, char **argv) {
  g_arena = arena_new(65536);
  turn_arena = arena_new(65536);
  signal(SIGPIPE, SIG_IGN);

  Args a = parse_args(argc, argv);
  if (a.help) {
    usage();
    return 0;
  }
  config_validate();
  if (a.cwd) {
    if (chdir(a.cwd) != 0) die_usage("--cwd: %s", strerror(errno));
  }

  if (a.debug) {
    const char *var = provider_key_var(agent_provider(AGENT_CODER));
    if (!getenv(var) || !*getenv(var)) {
      fprintf(stderr, "tinyagent: %s is not set\n", var);
      return 2;
    }
    return run_debug_prompt(a.debug);
  }

  Session *resumed = a.resume ? resume_session(a.resume) : NULL;
  AgentKind k = choose_agent(&a, resumed);

  if (a.prompt) return headless(&a, k, resumed, a.prompt);
  return interactive(&a, k, resumed);
}
