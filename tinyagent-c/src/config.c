/* Configuration from the environment (SPEC → Providers → Resolution). */
#include "tinyagent.h"

static const char *env_nonempty(const char *name) {
  const char *v = getenv(name);
  return (v && *v) ? v : NULL;
}

const char *agent_name(AgentKind k) {
  switch (k) {
    case AGENT_EXPLORER: return "explorer";
    case AGENT_PLANNER: return "planner";
    case AGENT_CODER: return "coder";
  }
  return "coder";
}

int agent_parse(const char *s, AgentKind *out) {
  if (!strcmp(s, "explorer")) { *out = AGENT_EXPLORER; return 1; }
  if (!strcmp(s, "planner")) { *out = AGENT_PLANNER; return 1; }
  if (!strcmp(s, "coder")) { *out = AGENT_CODER; return 1; }
  return 0;
}

int agent_is_valid(const char *s) {
  AgentKind k;
  return agent_parse(s, &k);
}

const char *provider_name(Provider p) {
  return p == PROVIDER_ANTHROPIC ? "anthropic" : "openai";
}

const char *provider_key_var(Provider p) {
  return p == PROVIDER_ANTHROPIC ? "ANTHROPIC_API_KEY" : "OPENAI_API_KEY";
}

/* Uppercase agent name for environment variables. */
static const char *agent_upper(AgentKind k) {
  switch (k) {
    case AGENT_EXPLORER: return "EXPLORER";
    case AGENT_PLANNER: return "PLANNER";
    case AGENT_CODER: return "CODER";
  }
  return "CODER";
}

static const char *agent_var(AgentKind k, const char *suffix) {
  return xfmt(turn_arena, "TINYAGENT_%s_%s", agent_upper(k), suffix);
}

Provider agent_provider(AgentKind k) {
  const char *var = agent_var(k, "PROVIDER");
  const char *v = env_nonempty(var);
  if (!v) {
    var = "TINYAGENT_PROVIDER";
    v = env_nonempty(var);
  }
  if (!v || !strcmp(v, "openai")) return PROVIDER_OPENAI;
  if (!strcmp(v, "anthropic")) return PROVIDER_ANTHROPIC;
  die_usage("unknown provider \"%s\" in %s (expected openai or anthropic)", v,
            var);
}

static const char *default_model(Provider p, AgentKind k) {
  if (p == PROVIDER_ANTHROPIC)
    return k == AGENT_EXPLORER ? "claude-haiku-5-5" : "claude-opus-5-5";
  return "gpt-6-luna";
}

const char *agent_model(AgentKind k) {
  const char *var = agent_var(k, "MODEL");
  const char *v = env_nonempty(var);
  if (!v) {
    var = "TINYAGENT_MODEL";
    v = env_nonempty(var);
  }
  if (v) return v;
  return default_model(agent_provider(k), k);
}

char *provider_base_url(Arena *a, Provider p) {
  const char *v = env_nonempty(p == PROVIDER_ANTHROPIC ? "ANTHROPIC_BASE_URL"
                                                       : "OPENAI_BASE_URL");
  if (!v)
    v = p == PROVIDER_ANTHROPIC ? "https://api.anthropic.com"
                                : "https://api.openai.com/v1";
  size_t n = strlen(v);
  if (n > 0 && v[n - 1] == '/') n--;
  return ar_strndup(a, v, n);
}

const char *reasoning_effort(void) {
  const char *v = getenv("OPENAI_REASONING_EFFORT");
  if (!v) return "none";
  if (!*v) return NULL;
  return v;
}

long long context_window(void) {
  const char *v = env_nonempty("TINYAGENT_CONTEXT_WINDOW");
  if (v) {
    char *end = NULL;
    long long n = strtoll(v, &end, 10);
    if (end && *end == 0 && n > 0) return n;
  }
  return 1000000;
}

long long safe_buffer_budget(void) {
  return (long long)((double)context_window() * 0.30);
}

int idle_timeout_s(void) {
  const char *v = env_nonempty("TINYAGENT_IDLE_TIMEOUT");
  if (v) {
    char *end = NULL;
    long n = strtol(v, &end, 10);
    if (end && *end == 0 && n > 0) return (int)n;
  }
  return 120;
}

void config_validate(void) {
  /* A typo'd provider is a startup error, before anything else happens. */
  (void)agent_provider(AGENT_EXPLORER);
  (void)agent_provider(AGENT_PLANNER);
  (void)agent_provider(AGENT_CODER);
}

static int providers_equal(Provider a, Provider b) { return a == b; }

const char *check_keys(void) {
  Provider seen[2];
  size_t nseen = 0;
  for (int i = 0; i < 3; i++) {
    Provider p = agent_provider((AgentKind)i);
    int found = 0;
    for (size_t j = 0; j < nseen; j++)
      if (providers_equal(seen[j], p)) found = 1;
    if (!found && nseen < 2) seen[nseen++] = p;
  }
  for (size_t i = 0; i < nseen; i++) {
    const char *var = provider_key_var(seen[i]);
    if (!env_nonempty(var)) return var;
  }
  return NULL;
}

int agent_has_tool(AgentKind k, const char *name) {
  int explorer_bash = !strcmp(name, "bash");
  int explorer_grep = !strcmp(name, "grep");
  int explorer_read = !strcmp(name, "read");
  int hist = !strcmp(name, "read_history");
  int write = !strcmp(name, "write");
  int task = str_starts(name, "task_");
  int delegate = !strcmp(name, "delegate");
  switch (k) {
    case AGENT_EXPLORER:
      return explorer_bash || explorer_grep || explorer_read || hist;
    case AGENT_PLANNER:
      return explorer_grep || explorer_read || hist || task || delegate;
    case AGENT_CODER:
      return explorer_bash || explorer_grep || explorer_read || write || hist ||
             task || delegate;
  }
  return 0;
}
