/* Task lists: sessions/<ulid>/tasks-<uuid>.json. One active list; creating a
 * new one moves the previous file, unchanged, into archive/. */
#include "tinyagent.h"

static char *task_dir(Arena *a, const char *session_id) {
  return xfmt(a, "%s/%s", sessions_dir(g_arena), session_id);
}

static char *task_path(Arena *a, const char *dir, const char *id) {
  return xfmt(a, "%s/tasks-%s.json", dir, id);
}

static const char *status_mark(const char *s) {
  if (!strcmp(s, "done")) return "[x]";
  if (!strcmp(s, "in_progress")) return "[~]";
  if (!strcmp(s, "skipped")) return "[-]";
  return "[ ]";
}

TaskList *task_find_active(Arena *a, const char *session_id) {
  char *dir = task_dir(a, session_id);
  DIR *d = opendir(dir);
  if (!d) return NULL;
  char *best = NULL;
  time_t best_mtime = 0;
  struct dirent *e;
  while ((e = readdir(d)) != NULL) {
    if (str_starts(e->d_name, "tasks-") && str_ends(e->d_name, ".json")) {
      char *full = xfmt(a, "%s/%s", dir, e->d_name);
      struct stat st;
      if (stat(full, &st) != 0) continue;
      if (!best || st.st_mtime >= best_mtime) {
        best_mtime = st.st_mtime;
        best = ar_strdup(a, full);
      }
    }
  }
  closedir(d);
  if (!best) return NULL;
  size_t len = 0;
  char *data = read_file(a, best, &len);
  if (!data) return NULL;
  jval *j = json_parse_cstr(a, data);
  if (!j) return NULL;
  TaskList *t = ar_zalloc(a, sizeof(TaskList));
  t->id = ar_strdup(a, jstr(j, "id"));
  t->session_id = ar_strdup(a, jstr(j, "session_id"));
  t->created_at = ar_strdup(a, jstr(j, "created_at"));
  t->updated_at = ar_strdup(a, jstr(j, "updated_at"));
  t->title = ar_strdup(a, jstr(j, "title"));
  t->file = ar_strdup(a, best);
  jval *items = jget(j, "items");
  if (items && items->t == JARR) {
    t->n = items->u.arr.n;
    t->items = ar_zalloc(a, t->n * sizeof(TaskItem));
    for (size_t i = 0; i < t->n; i++) {
      jval *it = items->u.arr.v[i];
      t->items[i].id = ar_strdup(a, jstr(it, "id"));
      t->items[i].status = ar_strdup(a, jstr(it, "status"));
      t->items[i].text = ar_strdup(a, jstr(it, "text"));
    }
  }
  return t;
}

static char *task_json(Arena *a, const TaskList *t) {
  sb b;
  sb_init(&b, a);
  sb_adds(&b, "{\n  \"id\": ");
  json_quote(&b, t->id, strlen(t->id));
  sb_adds(&b, ",\n  \"session_id\": ");
  json_quote(&b, t->session_id, strlen(t->session_id));
  sb_adds(&b, ",\n  \"created_at\": ");
  json_quote(&b, t->created_at, strlen(t->created_at));
  sb_adds(&b, ",\n  \"updated_at\": ");
  json_quote(&b, t->updated_at, strlen(t->updated_at));
  sb_adds(&b, ",\n  \"title\": ");
  json_quote(&b, t->title, strlen(t->title));
  sb_adds(&b, ",\n  \"items\": [");
  for (size_t i = 0; i < t->n; i++) {
    if (i) sb_addc(&b, ',');
    sb_adds(&b, "\n    {\"id\": ");
    json_quote(&b, t->items[i].id, strlen(t->items[i].id));
    sb_adds(&b, ", \"status\": ");
    json_quote(&b, t->items[i].status, strlen(t->items[i].status));
    sb_adds(&b, ", \"text\": ");
    json_quote(&b, t->items[i].text, strlen(t->items[i].text));
    sb_addc(&b, '}');
  }
  sb_adds(&b, t->n ? "\n  ]\n}\n" : "]\n}\n");
  return sb_cstr(&b);
}

static int write_task(const char *path, const TaskList *t) {
  Arena *a = arena_new(4096);
  char *json = task_json(a, t);
  int rc = write_file(path, json, strlen(json), 0600);
  arena_destroy(a);
  return rc;
}

TaskList *task_create(Arena *a, const char *session_id, const char *title,
                      const char **items, size_t nitems) {
  TaskList *prior = task_find_active(a, session_id);
  char *dir = task_dir(a, session_id);
  if (prior) {
    char *archive = xfmt(a, "%s/archive", dir);
    mkdir_p(archive, 0700);
    char *base = base_name(a, prior->file);
    char *dest = xfmt(a, "%s/%s", archive, base);
    rename(prior->file, dest);
  }
  mkdir_p(dir, 0700);
  char uuid[37];
  uuid_v4(uuid);
  TaskList *t = ar_zalloc(a, sizeof(TaskList));
  t->id = ar_strdup(a, uuid);
  t->session_id = ar_strdup(a, session_id);
  char ts[32];
  iso_now(ts);
  t->created_at = ar_strdup(a, ts);
  t->updated_at = ar_strdup(a, ts);
  t->title = ar_strdup(a, title);
  t->n = nitems;
  t->items = ar_zalloc(a, nitems * sizeof(TaskItem));
  for (size_t i = 0; i < nitems; i++) {
    t->items[i].id = xfmt(a, "t%zu", i + 1);
    t->items[i].status = ar_strdup(a, "pending");
    t->items[i].text = ar_strdup(a, items[i]);
  }
  t->file = task_path(a, dir, uuid);
  write_task(t->file, t);
  return t;
}

int task_update(Arena *a, const char *session_id, const char *id,
                const char *status, const char *text) {
  TaskList *t = task_find_active(a, session_id);
  if (!t) return -1;
  int found = 0;
  for (size_t i = 0; i < t->n; i++) {
    if (strcmp(t->items[i].id, id) != 0) continue;
    found = 1;
    if (status && *status) {
      if (strcmp(status, "pending") && strcmp(status, "in_progress") &&
          strcmp(status, "done") && strcmp(status, "skipped"))
        continue;
      t->items[i].status = ar_strdup(a, status);
    }
    if (text) t->items[i].text = ar_strdup(a, text);
  }
  if (!found) return -2;
  char ts[32];
  iso_now(ts);
  t->updated_at = ar_strdup(a, ts);
  write_task(t->file, t);
  return 0;
}

char *task_markdown(Arena *a, const TaskList *t) {
  if (!t) return ar_strdup(a, "none");
  sb b;
  sb_init(&b, a);
  sb_addf(&b, "## %s", t->title);
  for (size_t i = 0; i < t->n; i++)
    sb_addf(&b, "\n- %s %s %s", status_mark(t->items[i].status),
            t->items[i].id, t->items[i].text);
  return sb_cstr(&b);
}

char *task_file_json(Arena *a, const TaskList *t) {
  if (!t) return ar_strdup(a, "null");
  size_t len = 0;
  char *data = read_file(a, t->file, &len);
  return data ? data : ar_strdup(a, "null");
}
