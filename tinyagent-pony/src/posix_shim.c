#define _DARWIN_C_SOURCE 1
#include <arpa/inet.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <pwd.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

static struct termios g_saved_termios;
static volatile sig_atomic_t g_term_saved = 0;
static volatile sig_atomic_t g_bracketed_on = 0;
static volatile sig_atomic_t g_cancelled = 0;
static volatile sig_atomic_t g_active_pgid = 0;

static void write_all_fd(int fd, const char *buf, size_t len) {
  size_t off = 0;
  while (off < len) {
    ssize_t n = write(fd, buf + off, len - off);
    if (n > 0) {
      off += (size_t)n;
    } else if (n < 0 && errno == EINTR) {
      continue;
    } else {
      break;
    }
  }
}

void ta_write_stdout(const char *buf, size_t len) {
  write_all_fd(STDOUT_FILENO, buf, len);
}

void ta_write_stderr(const char *buf, size_t len) {
  write_all_fd(STDERR_FILENO, buf, len);
}

int64_t ta_isatty(int64_t fd) {
  return isatty((int)fd) ? 1 : 0;
}

int64_t ta_term_cols(void) {
  struct winsize ws;
  memset(&ws, 0, sizeof(ws));
  if (ioctl(STDOUT_FILENO, TIOCGWINSZ, &ws) == 0 && ws.ws_col > 0) {
    return (int64_t)ws.ws_col;
  }
  if (ioctl(STDIN_FILENO, TIOCGWINSZ, &ws) == 0 && ws.ws_col > 0) {
    return (int64_t)ws.ws_col;
  }
  const char *c = getenv("COLUMNS");
  if (c && *c) {
    long v = strtol(c, NULL, 10);
    if (v > 0) return (int64_t)v;
  }
  return 80;
}

void ta_term_restore(void) {
  if (g_bracketed_on) {
    const char *off = "\x1b[?2004l";
    write_all_fd(STDOUT_FILENO, off, 8);
    g_bracketed_on = 0;
  }
  if (g_term_saved) {
    tcsetattr(STDIN_FILENO, TCSANOW, &g_saved_termios);
  }
}

static void ta_fatal_sig_handler(int sig) {
  if (g_bracketed_on) {
    const char *off = "\x1b[?2004l";
    (void)write(STDOUT_FILENO, off, 8);
    g_bracketed_on = 0;
  }
  if (g_term_saved) {
    tcsetattr(STDIN_FILENO, TCSANOW, &g_saved_termios);
  }
  pid_t pg = (pid_t)g_active_pgid;
  if (pg > 0) {
    kill(-pg, SIGTERM);
  }
  _exit(128 + sig);
}

int64_t ta_term_save(void) {
  if (tcgetattr(STDIN_FILENO, &g_saved_termios) != 0) {
    return -1;
  }
  g_term_saved = 1;
  atexit(ta_term_restore);
  struct sigaction sa;
  memset(&sa, 0, sizeof(sa));
  sa.sa_handler = ta_fatal_sig_handler;
  sigemptyset(&sa.sa_mask);
  sigaction(SIGTERM, &sa, NULL);
  sigaction(SIGHUP, &sa, NULL);
  return 0;
}

int64_t ta_term_raw(void) {
  if (!g_term_saved && ta_term_save() != 0) return -1;
  struct termios raw = g_saved_termios;
  raw.c_lflag &= ~(tcflag_t)(ICANON | ECHO | ISIG | IEXTEN);
  raw.c_iflag &= ~(tcflag_t)(IXON | ICRNL | BRKINT);
  raw.c_oflag |= (tcflag_t)OPOST;
  raw.c_cc[VMIN] = 1;
  raw.c_cc[VTIME] = 0;
  if (tcsetattr(STDIN_FILENO, TCSANOW, &raw) != 0) return -1;
  const char *on = "\x1b[?2004h";
  write_all_fd(STDOUT_FILENO, on, 8);
  g_bracketed_on = 1;
  return 0;
}

int64_t ta_term_cooked_turn(void) {
  if (!g_term_saved) return 0;
  if (g_bracketed_on) {
    const char *off = "\x1b[?2004l";
    write_all_fd(STDOUT_FILENO, off, 8);
    g_bracketed_on = 0;
  }
  struct termios cooked = g_saved_termios;
  cooked.c_lflag &= ~(tcflag_t)ECHOCTL;
  return tcsetattr(STDIN_FILENO, TCSANOW, &cooked) == 0 ? 0 : -1;
}

static void ta_sigint_handler(int sig) {
  (void)sig;
  g_cancelled = 1;
  pid_t pg = (pid_t)g_active_pgid;
  if (pg > 0) {
    kill(-pg, SIGTERM);
  }
}

int64_t ta_sigint_init(void) {
  sigset_t set;
  sigemptyset(&set);
  sigaddset(&set, SIGINT);
  pthread_sigmask(SIG_UNBLOCK, &set, NULL);

  struct sigaction old_sa;
  memset(&old_sa, 0, sizeof(old_sa));
  int was_ignored = 0;
  if (sigaction(SIGINT, NULL, &old_sa) == 0 && old_sa.sa_handler == SIG_IGN) {
    was_ignored = 1;
  }

  struct sigaction sa;
  memset(&sa, 0, sizeof(sa));
  sa.sa_handler = ta_sigint_handler;
  sigemptyset(&sa.sa_mask);
  sa.sa_flags = 0; /* no SA_RESTART */
  sigaction(SIGINT, &sa, NULL);

  signal(SIGPIPE, SIG_IGN);
  return was_ignored ? 1 : 0;
}

void ta_sigint_clear(void) {
  g_cancelled = 0;
}

int64_t ta_sigint_check(void) {
  return g_cancelled ? 1 : 0;
}

int64_t ta_read_byte(int64_t timeout_ms) {
  struct pollfd pfd;
  pfd.fd = STDIN_FILENO;
  pfd.events = POLLIN;
  pfd.revents = 0;
  int rc = poll(&pfd, 1, (int)timeout_ms);
  if (rc == 0) return -2; /* timeout */
  if (rc < 0) {
    if (errno == EINTR) return -3;
    return -1;
  }
  unsigned char b = 0;
  ssize_t n = read(STDIN_FILENO, &b, 1);
  if (n == 1) return (int64_t)b;
  if (n == 0) return -1; /* EOF */
  if (errno == EINTR) return -3;
  return -1;
}

/* Blocking plain line read for non-TTY stdin.
 * Sets *status: 0 = line read, 1 = EOF, 2 = SIGINT. */
char *ta_read_line_plain(int64_t *status) {
  size_t cap = 256;
  size_t len = 0;
  char *buf = (char *)malloc(cap);
  if (!buf) {
    *status = 1;
    return NULL;
  }
  for (;;) {
    unsigned char ch = 0;
    ssize_t n = read(STDIN_FILENO, &ch, 1);
    if (n == 1) {
      if (ch == '\n') {
        if (len > 0 && buf[len - 1] == '\r') len--;
        buf[len] = '\0';
        *status = 0;
        return buf;
      }
      if (len + 2 >= cap) {
        cap *= 2;
        char *nb = (char *)realloc(buf, cap);
        if (!nb) {
          free(buf);
          *status = 1;
          return NULL;
        }
        buf = nb;
      }
      buf[len++] = (char)ch;
    } else if (n == 0) {
      if (len > 0) {
        if (buf[len - 1] == '\r') len--;
        buf[len] = '\0';
        *status = 0;
        return buf;
      }
      free(buf);
      *status = 1;
      return NULL;
    } else {
      if (errno == EINTR) {
        if (g_cancelled) {
          free(buf);
          *status = 2;
          return NULL;
        }
        continue;
      }
      free(buf);
      *status = 1;
      return NULL;
    }
  }
}

static double monotonic_sec(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

static void kill_pgid_graceful(pid_t pid) {
  if (pid <= 0) return;
  kill(-pid, SIGTERM);
  double deadline = monotonic_sec() + 2.0;
  int st = 0;
  while (monotonic_sec() < deadline) {
    pid_t w = waitpid(pid, &st, WNOHANG);
    if (w == pid || (w < 0 && errno == ECHILD)) return;
    struct timespec sl = {0, 20000000L}; /* 20ms */
    nanosleep(&sl, NULL);
  }
  kill(-pid, SIGKILL);
  while (waitpid(pid, &st, 0) < 0 && errno == EINTR) {}
}

static int64_t run_argv_capture(
    char *const argv[],
    int64_t timeout_s,
    size_t max_bytes,
    size_t max_lines,
    char **out_buf,
    size_t *out_len,
    int64_t *exit_code,
    int64_t *timed_out,
    int64_t *cancelled,
    int64_t *truncated,
    size_t *original_bytes) {
  *out_buf = NULL;
  *out_len = 0;
  *exit_code = -1;
  *timed_out = 0;
  *cancelled = 0;
  *truncated = 0;
  *original_bytes = 0;

  int pfd[2];
  if (pipe(pfd) != 0) return -1;

  pid_t pid = fork();
  if (pid < 0) {
    close(pfd[0]);
    close(pfd[1]);
    return -1;
  }
  if (pid == 0) {
    setpgid(0, 0);
    int devnull = open("/dev/null", O_RDONLY);
    if (devnull >= 0) {
      dup2(devnull, STDIN_FILENO);
      if (devnull > 2) close(devnull);
    }
    dup2(pfd[1], STDOUT_FILENO);
    dup2(pfd[1], STDERR_FILENO);
    close(pfd[0]);
    close(pfd[1]);
    signal(SIGINT, SIG_DFL);
    signal(SIGPIPE, SIG_DFL);
    execvp(argv[0], argv);
    _exit(127);
  }

  setpgid(pid, pid);
  close(pfd[1]);
  g_active_pgid = (sig_atomic_t)pid;

  int flags = fcntl(pfd[0], F_GETFL, 0);
  if (flags >= 0) fcntl(pfd[0], F_SETFL, flags | O_NONBLOCK);

  size_t cap = 4096;
  size_t len = 0;
  size_t lines = 0;
  size_t orig = 0;
  int trunc = 0;
  char *buf = (char *)malloc(cap);
  if (!buf) {
    close(pfd[0]);
    kill_pgid_graceful(pid);
    g_active_pgid = 0;
    return -1;
  }

  double start = monotonic_sec();
  double deadline = timeout_s > 0 ? start + (double)timeout_s : 0.0;
  char tmp[8192];

  for (;;) {
    if (g_cancelled) {
      *cancelled = 1;
      break;
    }
    if (timeout_s > 0 && monotonic_sec() >= deadline) {
      *timed_out = 1;
      break;
    }

    struct pollfd pf;
    pf.fd = pfd[0];
    pf.events = POLLIN;
    pf.revents = 0;
    int wait_ms = 50;
    if (timeout_s > 0) {
      double rem = (deadline - monotonic_sec()) * 1000.0;
      if (rem <= 0) {
        *timed_out = 1;
        break;
      }
      if (rem < wait_ms) wait_ms = (int)rem + 1;
    }
    int prc = poll(&pf, 1, wait_ms);
    if (prc > 0) {
      ssize_t n = read(pfd[0], tmp, sizeof(tmp));
      if (n > 0) {
        orig += (size_t)n;
        if (!trunc) {
          for (ssize_t i = 0; i < n; i++) {
            if (len >= max_bytes || (max_lines > 0 && lines >= max_lines)) {
              trunc = 1;
              break;
            }
            if (len + 2 >= cap) {
              cap *= 2;
              char *nb = (char *)realloc(buf, cap);
              if (!nb) {
                trunc = 1;
                break;
              }
              buf = nb;
            }
            buf[len++] = tmp[i];
            if (tmp[i] == '\n') lines++;
          }
        }
      } else if (n == 0) {
        break;
      } else if (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
        break;
      }
    } else if (prc < 0 && errno != EINTR) {
      break;
    }
  }

  close(pfd[0]);

  if (*cancelled || *timed_out) {
    kill_pgid_graceful(pid);
    *exit_code = -1;
  } else {
    int st = 0;
    while (waitpid(pid, &st, 0) < 0) {
      if (errno == EINTR) {
        if (g_cancelled) {
          *cancelled = 1;
          kill_pgid_graceful(pid);
          st = 0;
          break;
        }
        continue;
      }
      break;
    }
    if (!*cancelled) {
      if (WIFEXITED(st)) {
        *exit_code = (int64_t)WEXITSTATUS(st);
      } else if (WIFSIGNALED(st)) {
        *exit_code = (int64_t)(128 + WTERMSIG(st));
      } else {
        *exit_code = -1;
      }
    }
  }

  g_active_pgid = 0;
  buf[len] = '\0';
  *out_buf = buf;
  *out_len = len;
  *truncated = trunc ? 1 : 0;
  *original_bytes = orig;
  return 0;
}

int64_t ta_run_bash(
    const char *cmd,
    int64_t timeout_s,
    char **out_buf,
    size_t *out_len,
    int64_t *exit_code,
    int64_t *timed_out,
    int64_t *cancelled,
    int64_t *truncated,
    size_t *original_bytes) {
  char *argv[4];
  argv[0] = (char *)"bash";
  argv[1] = (char *)"-c";
  argv[2] = (char *)cmd;
  argv[3] = NULL;
  return run_argv_capture(
      argv, timeout_s, 102400, 2000,
      out_buf, out_len, exit_code, timed_out, cancelled, truncated, original_bytes);
}

static int find_in_path(const char *prog) {
  const char *path = getenv("PATH");
  if (!path) return 0;
  const char *p = path;
  char full[1024];
  while (*p) {
    const char *colon = strchr(p, ':');
    size_t dlen = colon ? (size_t)(colon - p) : strlen(p);
    if (dlen > 0 && dlen + 1 + strlen(prog) < sizeof(full)) {
      memcpy(full, p, dlen);
      full[dlen] = '/';
      strcpy(full + dlen + 1, prog);
      if (access(full, X_OK) == 0) return 1;
    }
    if (!colon) break;
    p = colon + 1;
  }
  return 0;
}

int64_t ta_run_grep(
    const char *pattern,
    const char *path,
    const char *glob_pat,
    int64_t case_insensitive,
    char **out_buf,
    size_t *out_len,
    int64_t *exit_code,
    int64_t *cancelled,
    int64_t *truncated,
    size_t *original_bytes) {
  char *argv[16];
  int argc = 0;
  int64_t timed_out = 0;
  if (find_in_path("rg")) {
    argv[argc++] = (char *)"rg";
    argv[argc++] = (char *)"--no-heading";
    argv[argc++] = (char *)"--line-number";
    argv[argc++] = (char *)"--color=never";
    if (case_insensitive) argv[argc++] = (char *)"-i";
    if (glob_pat && glob_pat[0]) {
      argv[argc++] = (char *)"--glob";
      argv[argc++] = (char *)glob_pat;
    }
    argv[argc++] = (char *)"--";
    argv[argc++] = (char *)pattern;
    argv[argc++] = (char *)(path && path[0] ? path : ".");
  } else {
    argv[argc++] = (char *)"grep";
    argv[argc++] = (char *)"-Rn";
    if (case_insensitive) argv[argc++] = (char *)"-i";
    if (glob_pat && glob_pat[0]) {
      argv[argc++] = (char *)"--include";
      argv[argc++] = (char *)glob_pat;
    }
    argv[argc++] = (char *)"--";
    argv[argc++] = (char *)pattern;
    argv[argc++] = (char *)(path && path[0] ? path : ".");
  }
  argv[argc] = NULL;
  return run_argv_capture(
      argv, 60, 102400, 2000,
      out_buf, out_len, exit_code, &timed_out, cancelled, truncated, original_bytes);
}

char *ta_git_branch(void) {
  char *argv[5];
  argv[0] = (char *)"git";
  argv[1] = (char *)"rev-parse";
  argv[2] = (char *)"--abbrev-ref";
  argv[3] = (char *)"HEAD";
  argv[4] = NULL;
  char *buf = NULL;
  size_t len = 0, orig = 0;
  int64_t ec = -1, to = 0, ca = 0, tr = 0;
  if (run_argv_capture(argv, 5, 512, 5, &buf, &len, &ec, &to, &ca, &tr, &orig) != 0) {
    return NULL;
  }
  if (ec != 0 || len == 0) {
    free(buf);
    return NULL;
  }
  while (len > 0 && (buf[len - 1] == '\n' || buf[len - 1] == '\r' || buf[len - 1] == ' ')) {
    buf[--len] = '\0';
  }
  if (len == 0) {
    free(buf);
    return NULL;
  }
  return buf;
}

/* ── Streaming HTTP via curl ─────────────────────────────────────────────── */

typedef struct {
  pid_t pid;
  int out_fd;
  int err_fd;
  char tmp_path[128];
  int64_t idle_timeout_s;
} TaHttp;

void *ta_http_start(
    const char *url,
    const char *headers_cfg,
    const char *body,
    size_t body_len,
    int64_t idle_timeout_s) {
  TaHttp *h = (TaHttp *)calloc(1, sizeof(TaHttp));
  if (!h) return NULL;
  h->idle_timeout_s = idle_timeout_s > 0 ? idle_timeout_s : 120;
  snprintf(h->tmp_path, sizeof(h->tmp_path), "/tmp/tinyagent-req-XXXXXX");
  int tfd = mkstemp(h->tmp_path);
  if (tfd < 0) {
    free(h);
    return NULL;
  }
  fchmod(tfd, 0600);
  write_all_fd(tfd, body, body_len);
  close(tfd);

  int in_p[2], out_p[2], err_p[2];
  if (pipe(in_p) != 0) {
    unlink(h->tmp_path);
    free(h);
    return NULL;
  }
  if (pipe(out_p) != 0) {
    close(in_p[0]); close(in_p[1]);
    unlink(h->tmp_path);
    free(h);
    return NULL;
  }
  if (pipe(err_p) != 0) {
    close(in_p[0]); close(in_p[1]);
    close(out_p[0]); close(out_p[1]);
    unlink(h->tmp_path);
    free(h);
    return NULL;
  }

  char data_arg[160];
  snprintf(data_arg, sizeof(data_arg), "@%s", h->tmp_path);
  char speed_time[32];
  snprintf(speed_time, sizeof(speed_time), "%lld", (long long)h->idle_timeout_s);

  pid_t pid = fork();
  if (pid < 0) {
    close(in_p[0]); close(in_p[1]);
    close(out_p[0]); close(out_p[1]);
    close(err_p[0]); close(err_p[1]);
    unlink(h->tmp_path);
    free(h);
    return NULL;
  }
  if (pid == 0) {
    setpgid(0, 0);
    dup2(in_p[0], STDIN_FILENO);
    dup2(out_p[1], STDOUT_FILENO);
    dup2(err_p[1], STDERR_FILENO);
    close(in_p[0]); close(in_p[1]);
    close(out_p[0]); close(out_p[1]);
    close(err_p[0]); close(err_p[1]);
    signal(SIGINT, SIG_DFL);
    signal(SIGPIPE, SIG_DFL);
    char *argv[] = {
      (char *)"curl",
      (char *)"-sS",
      (char *)"-N",
      (char *)"-i",
      (char *)"--connect-timeout", (char *)"30",
      (char *)"--speed-limit", (char *)"1",
      (char *)"--speed-time", speed_time,
      (char *)"-X", (char *)"POST",
      (char *)"--data-binary", data_arg,
      (char *)"-K", (char *)"-",
      (char *)url,
      NULL
    };
    execvp("curl", argv);
    _exit(127);
  }

  setpgid(pid, pid);
  close(in_p[0]);
  close(out_p[1]);
  close(err_p[1]);

  if (headers_cfg && headers_cfg[0]) {
    write_all_fd(in_p[1], headers_cfg, strlen(headers_cfg));
  }
  close(in_p[1]);

  int fl = fcntl(out_p[0], F_GETFL, 0);
  if (fl >= 0) fcntl(out_p[0], F_SETFL, fl | O_NONBLOCK);
  int efl = fcntl(err_p[0], F_GETFL, 0);
  if (efl >= 0) fcntl(err_p[0], F_SETFL, efl | O_NONBLOCK);

  h->pid = pid;
  h->out_fd = out_p[0];
  h->err_fd = err_p[0];
  g_active_pgid = (sig_atomic_t)pid;
  return h;
}

/* Returns >0 bytes read, 0 EOF, -1 cancelled, -2 idle timeout, -3 error. */
int64_t ta_http_read_chunk(void *vh, char *buf, size_t cap) {
  TaHttp *h = (TaHttp *)vh;
  if (!h) return -3;
  double deadline = monotonic_sec() + (double)h->idle_timeout_s;

  for (;;) {
    if (g_cancelled) return -1;
    double now = monotonic_sec();
    if (now >= deadline) return -2;

    int wait_ms = 50;
    double rem = (deadline - now) * 1000.0;
    if (rem < wait_ms) wait_ms = (int)rem + 1;

    struct pollfd pf;
    pf.fd = h->out_fd;
    pf.events = POLLIN;
    pf.revents = 0;
    int rc = poll(&pf, 1, wait_ms);
    if (rc > 0) {
      ssize_t n = read(h->out_fd, buf, cap);
      if (n > 0) return (int64_t)n;
      if (n == 0) return g_cancelled ? -1 : 0;
      if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) continue;
      return g_cancelled ? -1 : -3;
    } else if (rc < 0) {
      if (errno == EINTR) continue;
      return g_cancelled ? -1 : -3;
    }
  }
}

int64_t ta_http_finish(void *vh, int64_t abort_now, char **stderr_out) {
  TaHttp *h = (TaHttp *)vh;
  if (stderr_out) *stderr_out = NULL;
  if (!h) return -1;

  if (abort_now) {
    kill_pgid_graceful(h->pid);
  }

  /* Drain stderr */
  if (stderr_out) {
    size_t cap = 512, len = 0;
    char *eb = (char *)malloc(cap);
    if (eb) {
      for (;;) {
        char tmp[512];
        ssize_t n = read(h->err_fd, tmp, sizeof(tmp));
        if (n > 0) {
          if (len + (size_t)n + 1 > cap) {
            cap = (len + (size_t)n + 1) * 2;
            char *nb = (char *)realloc(eb, cap);
            if (!nb) break;
            eb = nb;
          }
          memcpy(eb + len, tmp, (size_t)n);
          len += (size_t)n;
        } else {
          break;
        }
      }
      eb[len] = '\0';
      *stderr_out = eb;
    }
  }

  close(h->out_fd);
  close(h->err_fd);

  int st = 0;
  int64_t code = 0;
  if (!abort_now) {
    while (waitpid(h->pid, &st, 0) < 0) {
      if (errno == EINTR) continue;
      break;
    }
    if (WIFEXITED(st)) code = (int64_t)WEXITSTATUS(st);
    else if (WIFSIGNALED(st)) code = (int64_t)(128 + WTERMSIG(st));
    else code = -1;
  } else {
    code = -1;
  }

  g_active_pgid = 0;
  unlink(h->tmp_path);
  free(h);
  return code;
}

/* ── Filesystem, time, randomness, env ───────────────────────────────────── */

static int mkdir_p_mode(const char *path, mode_t mode) {
  char tmp[2048];
  size_t len = strlen(path);
  if (len == 0 || len >= sizeof(tmp)) return -1;
  memcpy(tmp, path, len + 1);
  for (char *p = tmp + 1; *p; p++) {
    if (*p == '/') {
      *p = '\0';
      if (mkdir(tmp, mode) != 0 && errno != EEXIST) return -1;
      *p = '/';
    }
  }
  if (mkdir(tmp, mode) != 0 && errno != EEXIST) return -1;
  return 0;
}

int64_t ta_mkdir_0700(const char *path) {
  return mkdir_p_mode(path, 0700) == 0 ? 0 : -1;
}

int64_t ta_mkdir_p(const char *path) {
  return mkdir_p_mode(path, 0755) == 0 ? 0 : -1;
}

int64_t ta_append_file_0600(const char *path, const char *data, size_t len) {
  int fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0600);
  if (fd < 0) return -1;
  write_all_fd(fd, data, len);
  close(fd);
  return 0;
}

int64_t ta_write_file(const char *path, const char *data, size_t len, int64_t mode) {
  int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, (mode_t)mode);
  if (fd < 0) return -1;
  write_all_fd(fd, data, len);
  close(fd);
  return 0;
}

int64_t ta_read_file(const char *path, char **out_buf, size_t *out_len) {
  *out_buf = NULL;
  *out_len = 0;
  int fd = open(path, O_RDONLY);
  if (fd < 0) return (int64_t)errno;
  struct stat st;
  if (fstat(fd, &st) != 0) {
    int e = errno;
    close(fd);
    return (int64_t)e;
  }
  if (S_ISDIR(st.st_mode)) {
    close(fd);
    return (int64_t)EISDIR;
  }
  size_t cap = st.st_size > 0 ? (size_t)st.st_size + 1 : 4096;
  char *buf = (char *)malloc(cap);
  if (!buf) {
    close(fd);
    return (int64_t)ENOMEM;
  }
  size_t len = 0;
  for (;;) {
    if (len + 4096 >= cap) {
      cap = (len + 4096) * 2;
      char *nb = (char *)realloc(buf, cap);
      if (!nb) {
        free(buf);
        close(fd);
        return (int64_t)ENOMEM;
      }
      buf = nb;
    }
    ssize_t n = read(fd, buf + len, cap - len - 1);
    if (n > 0) len += (size_t)n;
    else if (n == 0) break;
    else if (errno == EINTR) continue;
    else {
      int e = errno;
      free(buf);
      close(fd);
      return (int64_t)e;
    }
  }
  close(fd);
  buf[len] = '\0';
  *out_buf = buf;
  *out_len = len;
  return 0;
}

int64_t ta_file_exists(const char *path) {
  struct stat st;
  return stat(path, &st) == 0 ? 1 : 0;
}

int64_t ta_is_dir(const char *path) {
  struct stat st;
  return (stat(path, &st) == 0 && S_ISDIR(st.st_mode)) ? 1 : 0;
}

int64_t ta_chdir(const char *path) {
  return chdir(path) == 0 ? 0 : -1;
}

char *ta_getcwd(void) {
  char buf[2048];
  if (!getcwd(buf, sizeof(buf))) return NULL;
  return strdup(buf);
}

int64_t ta_rename(const char *oldp, const char *newp) {
  return rename(oldp, newp) == 0 ? 0 : -1;
}

char *ta_list_dir(const char *dir) {
  DIR *d = opendir(dir);
  if (!d) return NULL;
  size_t cap = 1024, len = 0;
  char *buf = (char *)malloc(cap);
  if (!buf) {
    closedir(d);
    return NULL;
  }
  struct dirent *ent;
  while ((ent = readdir(d)) != NULL) {
    if (strcmp(ent->d_name, ".") == 0 || strcmp(ent->d_name, "..") == 0) continue;
    size_t nlen = strlen(ent->d_name);
    if (len + nlen + 2 > cap) {
      cap = (len + nlen + 2) * 2;
      char *nb = (char *)realloc(buf, cap);
      if (!nb) break;
      buf = nb;
    }
    memcpy(buf + len, ent->d_name, nlen);
    len += nlen;
    buf[len++] = '\n';
  }
  closedir(d);
  buf[len] = '\0';
  return buf;
}

void ta_random_bytes(uint8_t *buf, size_t len) {
  arc4random_buf(buf, len);
}

int64_t ta_now_ms(void) {
  struct timeval tv;
  gettimeofday(&tv, NULL);
  return (int64_t)tv.tv_sec * 1000LL + (int64_t)(tv.tv_usec / 1000);
}

char *ta_now_rfc3339(void) {
  struct timeval tv;
  gettimeofday(&tv, NULL);
  struct tm tm_utc;
  gmtime_r(&tv.tv_sec, &tm_utc);
  char *buf = (char *)malloc(32);
  if (!buf) return NULL;
  snprintf(
      buf, 32, "%04d-%02d-%02dT%02d:%02d:%02d.%03dZ",
      tm_utc.tm_year + 1900, tm_utc.tm_mon + 1, tm_utc.tm_mday,
      tm_utc.tm_hour, tm_utc.tm_min, tm_utc.tm_sec,
      (int)(tv.tv_usec / 1000));
  return buf;
}

char *ta_now_date(void) {
  time_t now = time(NULL);
  struct tm tm_utc;
  gmtime_r(&now, &tm_utc);
  char *buf = (char *)malloc(16);
  if (!buf) return NULL;
  snprintf(buf, 16, "%04d-%02d-%02d", tm_utc.tm_year + 1900, tm_utc.tm_mon + 1, tm_utc.tm_mday);
  return buf;
}

char *ta_getenv(const char *name) {
  const char *v = getenv(name);
  if (!v) return NULL;
  return strdup(v);
}

char *ta_home_dir(void) {
  const char *h = getenv("HOME");
  if (h && h[0]) return strdup(h);
  struct passwd *pw = getpwuid(getuid());
  if (pw && pw->pw_dir) return strdup(pw->pw_dir);
  return strdup("/");
}

void ta_free(void *p) {
  free(p);
}
