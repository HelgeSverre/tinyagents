/* HTTP via the `curl` binary. Zero HTTP/TLS libraries. Nothing secret goes on
 * curl's command line (visible in ps): the URL and headers are a curl config
 * fed on stdin (`-K -`), the body is a 0600 temp file that is removed after
 * use. stdout streams through a pipe; an idle timer measures the gap between
 * received chunks (curl's --speed-limit averages and fires late). */
#include "tinyagent.h"

static double now_s(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

static char *mk_temp(void) {
  const char *dir = getenv("TMPDIR");
  if (!dir || !*dir) dir = "/tmp";
  char *path = xfmt(turn_arena, "%s/tinyagent-XXXXXX", dir);
  int fd = mkstemp(path);
  if (fd < 0) {
    path[0] = 0;
    return path;
  }
  close(fd);
  return path;
}

/* Quote a value in curl's config syntax. */
static void config_quote(sb *b, const char *v) {
  sb_addc(b, '"');
  for (const char *p = v; *p; p++) {
    if (*p == '"' || *p == '\\') sb_addc(b, '\\');
    if (*p == '\n' || *p == '\r') continue;
    sb_addc(b, *p);
  }
  sb_addc(b, '"');
}

static void write_all_fd(int fd, const char *p, size_t n) {
  size_t off = 0;
  while (off < n) {
    ssize_t w = write(fd, p + off, n - off);
    if (w < 0) {
      if (errno == EINTR) continue;
      return;
    }
    off += (size_t)w;
  }
}

static const char *status_marker = "__HTTP_STATUS__:";

static int parse_status(const char *err, char **msg) {
  const char *last = NULL;
  const char *p = err;
  while ((p = strstr(p, status_marker)) != NULL) {
    last = p;
    p += strlen(status_marker);
  }
  if (!last) {
    *msg = ar_strdup(turn_arena, err);
    return 0;
  }
  int status = atoi(last + strlen(status_marker));
  size_t n = (size_t)(last - err);
  while (n > 0 && (err[n - 1] == '\n' || err[n - 1] == '\r' ||
                   err[n - 1] == ' ' || err[n - 1] == '\t'))
    n--;
  *msg = ar_strndup(turn_arena, err, n);
  return status;
}

HttpResponse http_post(const char *url, const char *const *headers,
                       size_t nheaders, const char *body, size_t bodylen,
                       ChunkFn on_chunk, void *ud) {
  HttpResponse r;
  memset(&r, 0, sizeof r);
  r.curl_exit = -1;

  char *body_path = mk_temp();
  int body_fd = open(body_path, O_WRONLY | O_TRUNC);
  if (body_fd >= 0) {
    write_all_fd(body_fd, body, bodylen);
    close(body_fd);
  }
  char *err_path = mk_temp();

  Arena *cfg_a = arena_new(4096);
  sb cfg;
  sb_init(&cfg, cfg_a);
  sb_adds(&cfg, "url = ");
  config_quote(&cfg, url);
  sb_addc(&cfg, '\n');
  for (size_t i = 0; i < nheaders; i++) {
    sb_adds(&cfg, "header = ");
    config_quote(&cfg, headers[i]);
    sb_addc(&cfg, '\n');
  }
  char *cfg_text = sb_cstr(&cfg);
  size_t cfg_len = cfg.len;

  int cfg_pipe[2], out_pipe[2];
  if (pipe(cfg_pipe) != 0 || pipe(out_pipe) != 0) {
    r.curl_exit = -1;
    r.curl_error = ar_strdup(turn_arena, "pipe failed");
    unlink(body_path);
    unlink(err_path);
    arena_destroy(cfg_a);
    return r;
  }
  int err_fd = open(err_path, O_WRONLY | O_TRUNC);
  if (err_fd < 0) {
    close(cfg_pipe[0]); close(cfg_pipe[1]);
    close(out_pipe[0]); close(out_pipe[1]);
    r.curl_error = ar_strdup(turn_arena, "cannot open temp file");
    unlink(body_path);
    unlink(err_path);
    arena_destroy(cfg_a);
    return r;
  }

  char conn[16];
  snprintf(conn, sizeof conn, "%d", 30);
  char *data_arg = xfmt(turn_arena, "@%s", body_path);
  char *args[] = {"curl", "-sS", "-N", "-X", "POST", "-K", "-",
                  "--connect-timeout", conn, "--data-binary", data_arg,
                  "-w", "%{stderr}__HTTP_STATUS__:%{http_code}", NULL};

  pid_t pid = fork();
  if (pid == 0) {
    dup2(cfg_pipe[0], STDIN_FILENO);
    dup2(out_pipe[1], STDOUT_FILENO);
    dup2(err_fd, STDERR_FILENO);
    close(cfg_pipe[0]);
    close(cfg_pipe[1]);
    close(out_pipe[0]);
    close(out_pipe[1]);
    close(err_fd);
    execvp("curl", args);
    _exit(127);
  }
  close(cfg_pipe[0]);
  close(out_pipe[1]);
  close(err_fd);

  if (pid < 0) {
    close(cfg_pipe[1]);
    close(out_pipe[0]);
    r.curl_error = ar_strdup(turn_arena, "cannot spawn curl");
    unlink(body_path);
    unlink(err_path);
    arena_destroy(cfg_a);
    return r;
  }

  write_all_fd(cfg_pipe[1], cfg_text, cfg_len);
  close(cfg_pipe[1]);

  int out_fd = out_pipe[0];
  double last = now_s();
  double kill_at = 0;
  int killed = 0;
  int idle = idle_timeout_s();
  sb acc;
  sb_init(&acc, turn_arena);

  for (;;) {
    double t = now_s();
    if (g_cancel) r.cancelled = 1;
    if ((r.cancelled || r.idle_timed_out) && !killed) {
      kill(pid, SIGTERM);
      killed = 1;
      kill_at = t;
    }
    if (killed && t - kill_at > 2.0) {
      kill(pid, SIGKILL);
      kill_at = t;
    }
    if (!r.cancelled && !r.idle_timed_out && t - last > (double)idle) {
      r.idle_timed_out = 1;
      continue; /* the next iteration sends SIGTERM */
    }

    fd_set rf;
    FD_ZERO(&rf);
    FD_SET(out_fd, &rf);
    struct timeval tv = {0, 50000};
    int sel = select(out_fd + 1, &rf, NULL, NULL, &tv);
    if (sel < 0) {
      if (errno == EINTR) continue;
      break;
    }
    if (sel == 0) {
      int wst = 0;
      pid_t w = waitpid(pid, &wst, WNOHANG);
      if (w == pid) {
        /* Child gone; drain what is still buffered, then stop. */
        char chunk[8192];
        for (;;) {
          ssize_t n = read(out_fd, chunk, sizeof chunk);
          if (n <= 0) break;
          sb_addn(&acc, chunk, (size_t)n);
          if (on_chunk) on_chunk(chunk, (size_t)n, ud);
          last = now_s();
        }
        r.curl_exit = WIFEXITED(wst) ? WEXITSTATUS(wst)
                                     : 128 + (WIFSIGNALED(wst) ? WTERMSIG(wst) : 0);
        goto done;
      }
      continue;
    }
    char chunk[65536];
    ssize_t n = read(out_fd, chunk, sizeof chunk);
    if (n == 0) break;
    if (n < 0) {
      if (errno == EINTR) continue;
      break;
    }
    last = now_s();
    sb_addn(&acc, chunk, (size_t)n);
    if (on_chunk) on_chunk(chunk, (size_t)n, ud);
  }

  {
    int wst = 0;
    for (;;) {
      pid_t w = waitpid(pid, &wst, 0);
      if (w == pid) {
        r.curl_exit = WIFEXITED(wst) ? WEXITSTATUS(wst)
                                     : 128 + (WIFSIGNALED(wst) ? WTERMSIG(wst) : 0);
        break;
      }
      if (w < 0 && errno != EINTR) break;
    }
  }
done:
  close(out_fd);

  size_t elen = 0;
  char *err = read_file(turn_arena, err_path, &elen);
  char *emsg = NULL;
  r.status = parse_status(err ? err : "", &emsg);
  r.curl_error = emsg;
  r.body = sb_cstr(&acc);

  unlink(body_path);
  unlink(err_path);
  arena_destroy(cfg_a);
  return r;
}
