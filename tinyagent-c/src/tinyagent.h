/* tinyagent-c — shared declarations.
 *
 * The whole program is one C17 translation unit set: arena + string builder,
 * a small hand-rolled JSON codec, curl-backed HTTP, an SSE reader, the prompt
 * line editor, the transcript renderer, the JSONL session log, the seven
 * tools and the agent loop. No third-party libraries.
 */
#ifndef TINYAGENT_H
#define TINYAGENT_H

#define _POSIX_C_SOURCE 200809L
/* ECHOCTL is a BSD extension on macOS and a default-source extension on
 * Linux; both are needed to keep Ctrl-C from being echoed into a turn. */
#ifdef __APPLE__
#define _DARWIN_C_SOURCE 1
#else
#define _DEFAULT_SOURCE 1
#endif

#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <math.h>
#include <signal.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/select.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

/* ------------------------------------------------------------------ arena */

typedef struct AChunk AChunk;
typedef struct Arena Arena;

Arena *arena_new(size_t chunk_size);
void *ar_alloc(Arena *a, size_t n);
void *ar_zalloc(Arena *a, size_t n);
char *ar_strdup(Arena *a, const char *s);
char *ar_strndup(Arena *a, const char *s, size_t n);
void *ar_realloc(Arena *a, void *p, size_t old, size_t nw);
void arena_reset(Arena *a);
void arena_destroy(Arena *a);

/* Process-lifetime arena (config, prompts, session identity) and the arena
 * reset at the start of every top-level user turn. */
extern Arena *g_arena;
extern Arena *turn_arena;

/* ---------------------------------------------------------- string builder */

typedef struct {
  Arena *a;
  char *buf;
  size_t len, cap;
} sb;

void sb_init(sb *b, Arena *a);
void sb_reset(sb *b);
void sb_addn(sb *b, const char *s, size_t n);
void sb_adds(sb *b, const char *s);
void sb_addc(sb *b, char c);
void sb_addf(sb *b, const char *fmt, ...);
char *sb_cstr(sb *b);

/* ------------------------------------------------------------------- util */

char *xfmt(Arena *a, const char *fmt, ...);
int str_starts(const char *s, const char *p);
int str_ends(const char *s, const char *p);
char *str_dup_arena(Arena *a, const char *s);
char *str_trim_dup(Arena *a, const char *s, size_t n);
char *str_one_line(Arena *a, const char *s);
char *str_replace_all(Arena *a, const char *s, const char *sub, const char *by);
int str_contains_ci(const char *hay, const char *needle);
char *str_clip_chars(Arena *a, const char *s, size_t max_chars); /* + … */
/* Cut to at most max_chars codepoints in total, using "…" as the last one. */
char *str_clip_total(Arena *a, const char *s, size_t max_chars);
char *str_take_chars(Arena *a, const char *s, size_t max_chars);
size_t str_utf8_len(const char *s);
int count_lines(const char *s);
const char *first_line_ptr(const char *s);
char *after_first_line(Arena *a, const char *s);
char *before_last_line(Arena *a, const char *s);
char *shell_quote(Arena *a, const char *s);
char *home_shorten(Arena *a, const char *path);
char *base_name(Arena *a, const char *path);

/* UTF-8 */
int utf8_decode(const char *s, size_t len, size_t i, uint32_t *cp);
int utf8_encode(uint32_t cp, char out[4]);
int utf8_width(uint32_t cp);

/* time and ids */
void iso_now(char out[32]);
void ulid_new(char out[27]);
void uuid_v4(char out[37]);

/* filesystem */
const char *home_dir(void);
char *tinyagent_dir(Arena *a);
char *sessions_dir(Arena *a);
void ensure_sessions_dir(void);
void mkdir_p(const char *path, mode_t perm);
char *read_file(Arena *a, const char *path, size_t *len);
int write_file(const char *path, const char *data, size_t len, mode_t perm);
int append_line(const char *path, const char *line);
int path_exists(const char *path);
int path_is_dir(const char *path);
char *git_branch(Arena *a); /* NULL outside a repo */

void die_usage(const char *fmt, ...) __attribute__((noreturn, format(printf, 1, 2)));

/* ------------------------------------------------------------------- JSON */

typedef enum { JNULL, JBOOL, JNUM, JSTR, JARR, JOBJ } jtype;

typedef struct jval jval;
struct jval {
  jtype t;
  union {
    int b;
    double n;
    struct {
      char *s;
      size_t n;
    } str;
    struct {
      jval **v;
      size_t n;
    } arr;
    struct {
      char **k;
      jval **v;
      size_t n;
    } obj;
  } u;
};

jval *json_parse(Arena *a, const char *s, size_t n);
jval *json_parse_cstr(Arena *a, const char *s);
jval *jget(const jval *j, const char *key);
const char *jstr(const jval *j, const char *key);
long long jint(const jval *j, const char *key, long long def);
int jboolv(const jval *j, const char *key, int def);
int jhas(const jval *j, const char *key);
size_t jlen(const jval *j);
jval *jat(const jval *j, size_t i);
jval *jnew_obj(Arena *a);
void jset(Arena *a, jval *obj, const char *key, jval *v);
jval *jnew_str(Arena *a, const char *s);
jval *jnew_num(Arena *a, double n);
void json_write(sb *b, const jval *j);
void json_quote(sb *b, const char *s, size_t n);

/* ---------------------------------------------------------------- config */

typedef enum { AGENT_EXPLORER, AGENT_PLANNER, AGENT_CODER } AgentKind;
typedef enum { PROVIDER_OPENAI, PROVIDER_ANTHROPIC } Provider;

const char *agent_name(AgentKind k);
int agent_parse(const char *s, AgentKind *out);
int agent_is_valid(const char *s);
Provider agent_provider(AgentKind k); /* dies on an unknown value */
const char *agent_model(AgentKind k);
const char *provider_name(Provider p);
const char *provider_key_var(Provider p);
char *provider_base_url(Arena *a, Provider p);
const char *reasoning_effort(void); /* NULL = omit the field */
long long context_window(void);
long long safe_buffer_budget(void);
int idle_timeout_s(void);
int agent_has_tool(AgentKind k, const char *name);
void config_validate(void);

/* 0 when every needed key is set; otherwise the missing variable's name. */
const char *check_keys(void);

/* --------------------------------------------------------------- session */

typedef struct {
  char *id;
  char *path;
  char *cwd;
  char *agent;
} Session;

typedef struct {
  long long in, out, cache_read;
} Usage;

extern Usage zero_usage;

Session *session_create(const char *cwd, AgentKind k, const char *model);
Session *session_load(const char *id);
char *session_find_last(void);
void session_append(Session *s, const char *json_line);

void append_message(Session *s, AgentKind k, const char *role,
                    const char *content_json, const Usage *usage,
                    const char *stop_reason);
void append_tool_use(Session *s, AgentKind k, const char *call_id,
                     const char *name, const jval *input);
void append_tool_result(Session *s, AgentKind k, const char *call_id,
                        int is_error, const char *content, int truncated,
                        int original_bytes);
void append_delegate_start(Session *s, AgentKind from, AgentKind to,
                           const char *parent_call_id, const char *brief);
void append_delegate_end(Session *s, AgentKind from, AgentKind to,
                         const char *parent_call_id, const char *summary);

typedef struct {
  char **lines;
  jval **json;
  size_t n, cap;
} RawLog;

void session_raw(Session *s, Arena *a, RawLog *out);
long session_last_index(Session *s);
Usage session_last_usage(Session *s, AgentKind k);

/* ------------------------------------------------------------------ tools */

typedef struct {
  const char *content;
  int is_error;
  int truncated;
  int original_bytes;
  int fatal;       /* abort the caller's turn (delegate failures) */
  int fatal_cancel; /* the abort is a cancellation, not an error */
} ToolResult;

typedef struct {
  Session *session;
  AgentKind agent;
  Arena *a;
  const char *call_id; /* the tool_use id of the call being run */
} ToolCtx;

typedef int (*ToolFn)(const jval *input, ToolCtx *ctx, ToolResult *out);

typedef struct {
  const char *name;
  const char *desc;
  const char *schema;
  ToolFn run;
} ToolDef;

const ToolDef *tool_find(const char *name);
const ToolDef **tools_for_agent(AgentKind k, size_t *n);

char *tool_arg_summary(Arena *a, const char *name, const jval *input);
char *tool_result_summary(Arena *a, const char *name, const jval *input,
                          const ToolResult *r);

/* ------------------------------------------------------------------ tasks */

typedef struct {
  char *id, *status, *text;
} TaskItem;

typedef struct {
  char *id, *session_id, *created_at, *updated_at, *title, *file;
  TaskItem *items;
  size_t n;
} TaskList;

TaskList *task_find_active(Arena *a, const char *session_id);
TaskList *task_create(Arena *a, const char *session_id, const char *title,
                      const char **items, size_t nitems);
int task_update(Arena *a, const char *session_id, const char *id,
                const char *status, const char *text);
char *task_markdown(Arena *a, const TaskList *t); /* "none" when NULL */
char *task_file_json(Arena *a, const TaskList *t);

/* ------------------------------------------------------------------ agent */

enum {
  STOP_END_TURN = 0,
  STOP_TOOL_USE,
  STOP_MAX_TOKENS,
  STOP_LOOP_CAP,
  STOP_CANCELLED,
  STOP_OTHER
};

typedef struct {
  char *text;
  int stop;
  char *error;       /* provider/transport error message, NULL on success */
  int error_reported; /* the delegate line already printed it */
  int cancelled;
} TurnResult;

TurnResult agent_user_turn(Session *s, AgentKind k, const char *text);
TurnResult agent_run(Session *s, AgentKind k);
ToolResult agent_delegate(Session *s, AgentKind from, AgentKind to,
                          const char *brief, const char *parent_call_id);

/* ----------------------------------------------------------------- render */

extern int g_color;
void render_init(void);
void render_out(const char *s);
void render_line(const char *s);
void render_fresh_line(void);

void render_round_start(AgentKind k);
void render_text(const char *text);
void render_tool_start(const char *name, const jval *input);
void render_tool_end(const char *name, const jval *input, const ToolResult *r);
void render_delegate_started(void);
void render_error(const char *msg);
void render_cancelled(void);

char *render_prompt_styled(Arena *a);
char *render_status_str(Arena *a, AgentKind k, const char *model, Usage u,
                        const char *cwd);
void render_print_status(AgentKind k, const char *model, Usage u,
                         const char *cwd);
void render_replay(Session *s);
char *render_human(Arena *a, long long n);

/* ------------------------------------------------------------ terminal/editor */

extern volatile sig_atomic_t g_cancel;
extern sig_atomic_t g_in_turn;
extern int g_interactive;

void signals_install(void);
void term_install_guards(void);
void term_save(void);
void term_enter_raw(void);
void term_leave_for_turn(void);
void term_restore(void);
int term_cols(void);

/* Returns a malloc'd (g_arena) trimmed line, or NULL on EOF. */
char *editor_read_line(void);
void editor_reset(void);
typedef char *(*StatusFn)(Arena *a);
void editor_set_status_fn(StatusFn fn);

/* ------------------------------------------------------------------- http */

typedef struct {
  int status;
  char *body;
  int curl_exit;
  char *curl_error;
  int cancelled;
  int idle_timed_out;
} HttpResponse;

typedef void (*ChunkFn)(const char *data, size_t n, void *ud);

HttpResponse http_post(const char *url, const char *const *headers,
                       size_t nheaders, const char *body, size_t bodylen,
                       ChunkFn on_chunk, void *ud);

/* -------------------------------------------------------------------- sse */

typedef struct {
  sb buf;
  sb data;
  char event[64];
  int has_event;
  int has_data;
  void (*on_event)(const char *event, const char *data, void *ud);
  void *ud;
} Sse;

void sse_init(Sse *s, Arena *a,
              void (*on_event)(const char *, const char *, void *), void *ud);
void sse_feed(Sse *s, const char *chunk, size_t n);

/* ---------------------------------------------------------- entry points */

int run_headless(AgentKind kind, Session *resumed, const char *text);
int run_debug_prompt(const char *text);
int run_interactive(AgentKind requested, int have_requested, Session *resumed,
                    const char *resume_id);

#endif /* TINYAGENT_H */
