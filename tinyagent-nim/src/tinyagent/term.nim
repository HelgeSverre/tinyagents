## Colors (SPECIFICATION.md → Colors) and the SIGINT handler.
##
## Color is on only when stdout is a TTY and `NO_COLOR` is unset or empty, so
## piped `--prompt` output stays clean. Each styled item is one SGR span,
## closed with `ESC[0m` before the line ends. Raw mode lives in `lineedit`.

import std/[os, posix]
import ./core

var
  useColor* = false
  ttyEditor* = false   ## the line editor is in use: idle SIGINT is ignored

proc initTerm*() =
  useColor = isatty(STDOUT_FILENO) == 1 and getEnv("NO_COLOR").len == 0

template sgr(code, s: string): string =
  (if useColor: "\e[" & code & "m" & s & "\e[0m" else: s)

proc bold*(s: string): string = sgr("1", s)
proc gray*(s: string): string = sgr("90", s)      ## status line, tool results
proc yellow*(s: string): string = sgr("33", s)    ## tool calls, [cancelled]
proc red*(s: string): string = sgr("31", s)       ## errors
proc magenta*(s: string): string = sgr("35", s)   ## delegate lines

proc agentTag*(agent: string): string =
  ## `[coder]` / `[planner]` / `[explorer]`, bold in the agent's color.
  let code = case agent
    of "planner": "1;33"
    of "explorer": "1;35"
    else: "1;36"
  sgr(code, "[" & agent & "]")

proc onSigint(sig: cint) {.noconv.} =
  ## Busy: cancel the request and SIGTERM the running command's group (the
  ## bash tool escalates to SIGKILL). Idle with the line editor: a stray
  ## SIGINT between turns is dropped (at the prompt Ctrl-C is a key). Idle
  ## on a plain line read: exit 0.
  if gBusy:
    gCancel = true
    let pg = gChildPgid
    if pg > 0: discard kill(-pg, SIGTERM)
  elif not ttyEditor:
    discard posix.write(STDOUT_FILENO, cstring("\n"), 1)
    exitnow(0)

proc installSigint*() =
  var sa: Sigaction
  sa.sa_handler = onSigint
  discard sigemptyset(sa.sa_mask)
  sa.sa_flags = SA_RESTART
  discard sigaction(SIGINT, sa, nil)
