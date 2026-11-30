/* The terminal facts OCaml's Unix module does not expose: the window width
   (TIOCGWINSZ) and the IEXTEN / ECHOCTL local flags. */
#include <sys/ioctl.h>
#include <termios.h>
#include <unistd.h>
#include <caml/mlvalues.h>

/* Columns of the terminal on stdout; 0 when unknown. */
value tinyagent_term_cols(value unit) {
  (void)unit;
  struct winsize ws;
  if (ioctl(STDOUT_FILENO, TIOCGWINSZ, &ws) == 0 && ws.ws_col > 0) return Val_int(ws.ws_col);
  return Val_int(0);
}

/* Local flag [which] (0 = IEXTEN, 1 = ECHOCTL) on [fd]: [on] = 1 sets it,
   0 clears it, -1 only asks. Returns the value it had before. */
value tinyagent_lflag(value fd, value which, value on) {
  struct termios t;
  tcflag_t flag = Int_val(which) == 0 ? IEXTEN : ECHOCTL;
  if (tcgetattr(Int_val(fd), &t) != 0) return Val_false;
  int was = (t.c_lflag & flag) != 0;
  if (Int_val(on) < 0) return Val_bool(was);
  if (Int_val(on)) t.c_lflag |= flag; else t.c_lflag &= ~flag;
  tcsetattr(Int_val(fd), TCSANOW, &t);
  return Val_bool(was);
}
