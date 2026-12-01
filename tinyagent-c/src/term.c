/* Terminal state and signal handling. The prompt editor owns one row; this
 * file is the single place that saves/restores termios, so every exit path
 * (Ctrl-D, /exit, fatal error, SIGTERM, SIGHUP) restores the user's settings. */
#include "tinyagent.h"

volatile sig_atomic_t g_cancel = 0;
sig_atomic_t g_in_turn = 0;
int g_interactive = 0;

static struct termios saved_attrs;
static int saved_ok = 0;
static int raw_on = 0;

void term_save(void) {
  if (saved_ok) return;
  if (tcgetattr(STDIN_FILENO, &saved_attrs) == 0) saved_ok = 1;
}

static void paste(int on) {
  const char *seq = on ? "\x1b[?2004h" : "\x1b[?2004l";
  ssize_t ignored = write(STDOUT_FILENO, seq, strlen(seq));
  (void)ignored;
}

void term_enter_raw(void) {
  term_save();
  if (!saved_ok) return;
  struct termios t = saved_attrs;
  t.c_lflag &= (tcflag_t) ~(ICANON | ECHO | ISIG | IEXTEN);
  t.c_iflag &= (tcflag_t) ~(IXON | ICRNL | BRKINT);
  t.c_cc[VMIN] = 1;
  t.c_cc[VTIME] = 0;
  tcsetattr(STDIN_FILENO, TCSANOW, &t);
  raw_on = 1;
  paste(1);
}

/* Cooked mode for a turn: the saved settings, except ECHOCTL stays off so a
 * Ctrl-C that cancels a turn isn't echoed as "^C" into the streamed text. */
void term_leave_for_turn(void) {
  if (!saved_ok) return;
  if (!raw_on) return;
  struct termios t = saved_attrs;
#ifdef ECHOCTL
  t.c_lflag &= (tcflag_t) ~ECHOCTL;
#endif
  tcsetattr(STDIN_FILENO, TCSANOW, &t);
  raw_on = 0;
  paste(0);
}

void term_restore(void) {
  if (saved_ok) tcsetattr(STDIN_FILENO, TCSANOW, &saved_attrs);
  if (raw_on) {
    raw_on = 0;
    paste(0);
  }
}

int term_cols(void) {
  struct winsize ws;
  if (ioctl(STDOUT_FILENO, TIOCGWINSZ, &ws) == 0 && ws.ws_col > 0)
    return ws.ws_col;
  return 80;
}

static void on_sigint(int sig) {
  (void)sig;
  if (g_in_turn) {
    g_cancel = 1;
    return;
  }
  term_restore();
  _exit(0);
}

static void on_terminate(int sig) {
  term_restore();
  signal(sig, SIG_DFL);
  raise(sig);
}

void term_install_guards(void) { atexit(term_restore); }

void signals_install(void) {
  struct sigaction sa;
  memset(&sa, 0, sizeof sa);
  sigemptyset(&sa.sa_mask);
  sa.sa_handler = on_sigint;
  sa.sa_flags = 0; /* no SA_RESTART: a blocking read should wake up */
  sigaction(SIGINT, &sa, NULL);

  sa.sa_handler = on_terminate;
  sigaction(SIGTERM, &sa, NULL);
  sigaction(SIGHUP, &sa, NULL);

  signal(SIGPIPE, SIG_IGN);
}
