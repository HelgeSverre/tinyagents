## Plain-terminal helpers: optional color and the SIGINT handler.
##
## No raw mode, no cursor movement. Color is on only when stdout is a TTY and
## `NO_COLOR` is unset or empty, so piped `--prompt` output stays clean.

import std/[os, posix]
import ./core

var useColor* = false

proc initTerm*() =
  useColor = isatty(STDOUT_FILENO) == 1 and getEnv("NO_COLOR").len == 0

template sgr(code, s: string): string =
  (if useColor: "\x1b[" & code & "m" & s & "\x1b[0m" else: s)

proc dim*(s: string): string = sgr("2", s)
proc bold*(s: string): string = sgr("1", s)
proc cyan*(s: string): string = sgr("36", s)
proc green*(s: string): string = sgr("32", s)
proc yellow*(s: string): string = sgr("33", s)
proc red*(s: string): string = sgr("31", s)

proc onSigint(sig: cint) {.noconv.} =
  ## Busy: cancel the request and SIGTERM the running command's group (the
  ## bash tool escalates to SIGKILL). Idle at the prompt: exit like Ctrl-D.
  if gBusy:
    gCancel = true
    let pg = gChildPgid
    if pg > 0: discard kill(-pg, SIGTERM)
  else:
    discard posix.write(STDOUT_FILENO, cstring("\n"), 1)
    exitnow(0)

proc installSigint*() =
  var sa: Sigaction
  sa.sa_handler = onSigint
  discard sigemptyset(sa.sa_mask)
  sa.sa_flags = SA_RESTART
  discard sigaction(SIGINT, sa, nil)
