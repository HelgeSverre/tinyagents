## Inline TUI: fixed footer + scroll region above. stdlib-only.
##
## This module owns raw-mode termios, terminal escapes, and a single `App`
## state object. Streaming text from the agent is written above the footer;
## the footer is redrawn on state changes and input edits.

import std/[posix, termios, terminal, strformat, strutils, options, os]
import ./core

const footerHeight* = 4

const
  escSave              = "\x1b7"
  escRestore           = "\x1b8"
  escClearLine         = "\x1b[2K"
  escHideCursor        = "\x1b[?25l"
  escShowCursor        = "\x1b[?25h"
  escResetScrollRegion = "\x1b[r"

proc escGoto*(r, c: int): string = fmt"{'\x1b'}[{r};{c}H"
proc escScrollRegion*(t, b: int): string = fmt"{'\x1b'}[{t};{b}r"
proc dim*(s: string): string = "\x1b[2m" & s & "\x1b[0m"
proc bold*(s: string): string = "\x1b[1m" & s & "\x1b[0m"
proc cyan*(s: string): string = "\x1b[36m" & s & "\x1b[0m"
proc green*(s: string): string = "\x1b[32m" & s & "\x1b[0m"
proc yellow*(s: string): string = "\x1b[33m" & s & "\x1b[0m"
proc magenta*(s: string): string = "\x1b[35m" & s & "\x1b[0m"
proc red*(s: string): string = "\x1b[31m" & s & "\x1b[0m"

type
  EventKind* = enum
    ekChar, ekBackspace, ekEnter, ekExit, ekEsc, ekIgnore
  Event* = object
    case kind*: EventKind
    of ekChar: ch*: char
    else: discard

  Footer* = object
    buffer*: string
    rows*, cols*: int
    cwd*: string
    agent*: string
    model*: string
    ctxUsed*: int
    ctxBudget*: int
    activity*: string

var origTermios: Termios
var termConfigured = false

proc setRawMode*() =
  if not termConfigured:
    discard tcGetAttr(STDIN_FILENO, addr origTermios)
    termConfigured = true
  var raw = origTermios
  raw.c_lflag = raw.c_lflag and not Cflag(ICANON or ECHO or ISIG)
  raw.c_cc[VMIN] = 1.char
  raw.c_cc[VTIME] = 0.char
  discard tcSetAttr(STDIN_FILENO, TCSANOW, addr raw)

proc setRawPolling*() =
  ## VMIN=0 VTIME=0 → non-blocking reads (returns 0 when no data ready).
  var raw = origTermios
  raw.c_lflag = raw.c_lflag and not Cflag(ICANON or ECHO or ISIG)
  raw.c_cc[VMIN] = 0.char
  raw.c_cc[VTIME] = 0.char
  discard tcSetAttr(STDIN_FILENO, TCSANOW, addr raw)

proc restoreMode*() =
  if termConfigured:
    discard tcSetAttr(STDIN_FILENO, TCSANOW, addr origTermios)

proc writeOut*(s: string) =
  stdout.write(s)
  stdout.flushFile()

proc readByte*(): char =
  var b: char
  let n = posix.read(STDIN_FILENO, addr b, 1)
  if n <= 0:
    raise newException(IOError, "stdin EOF")
  b

proc tryReadByte*(): Option[char] =
  var b: char
  let n = posix.read(STDIN_FILENO, addr b, 1)
  if n <= 0: none(char) else: some(b)

proc readEvent*(): Event =
  let c = readByte()
  case c.ord
  of 3, 4:      Event(kind: ekExit)
  of 10, 13:    Event(kind: ekEnter)
  of 8, 127:    Event(kind: ekBackspace)
  of 27:
    # Peek for CSI; if nothing follows, treat as bare Esc.
    setRawPolling()
    var drained = false
    let first = tryReadByte()
    if first.isSome:
      drained = true
      # Drain a CSI-style sequence (best effort).
      var _ = tryReadByte()
    # Restore blocking mode.
    var raw = origTermios
    raw.c_lflag = raw.c_lflag and not Cflag(ICANON or ECHO or ISIG)
    raw.c_cc[VMIN] = 1.char
    raw.c_cc[VTIME] = 0.char
    discard tcSetAttr(STDIN_FILENO, TCSANOW, addr raw)
    if drained: Event(kind: ekIgnore) else: Event(kind: ekEsc)
  of 32 .. 126: Event(kind: ekChar, ch: c)
  else:         Event(kind: ekIgnore)

proc renderFooter*(st: Footer) =
  let top = st.rows - footerHeight + 1
  let ctx =
    if st.ctxBudget > 0: fmt"{st.ctxUsed}/{st.ctxBudget}"
    else:                fmt"{st.ctxUsed}"
  let status = fmt"{homeShorten(st.cwd)} · {bold(st.agent)} · {dim(st.model)} · {ctx} · {st.activity}"
  let input  = bold("> ") & st.buffer & "\x1b[7m \x1b[0m"
  let hints  = dim("Enter submit · Esc cancel · Ctrl-D exit · Ctrl-C exit")
  let sep    = dim("-".repeat(max(1, st.cols)))
  var b = ""
  b &= escSave
  b &= escHideCursor
  b &= escGoto(top,     1); b &= escClearLine; b &= status
  b &= escGoto(top + 1, 1); b &= escClearLine; b &= input
  b &= escGoto(top + 2, 1); b &= escClearLine; b &= hints
  b &= escGoto(top + 3, 1); b &= escClearLine; b &= sep
  b &= escShowCursor
  b &= escRestore
  writeOut(b)

proc setup*(rows: int) =
  writeOut(escScrollRegion(1, rows - footerHeight))
  writeOut(escGoto(rows - footerHeight, 1))

proc teardown*(rows: int) =
  writeOut(escResetScrollRegion & escGoto(rows, 1) & escShowCursor & "\n")

# Writing content above the footer (in the scroll region).
#
# We position the cursor at the bottom of the scroll region and rely on the
# terminal's auto-scroll. We print `\n` last so the terminal scrolls up and
# keeps the footer rows pristine.
proc writeInline*(st: Footer, text: string) =
  let row = st.rows - footerHeight
  var b = escSave & escGoto(row, 1) & text
  if text.len == 0 or text[^1] != '\n': b &= "\n"
  b &= escRestore
  writeOut(b)
  renderFooter(st)

proc writeInlineNoNewline*(st: Footer, text: string) =
  ## Writes raw tokens (streaming). Caller renders footer periodically.
  let row = st.rows - footerHeight
  writeOut(escSave & escGoto(row, 1) & text & escRestore)

# Default Step-1 run loop used for sanity-checking without a provider.
proc run*() =
  let rows = terminalHeight()
  let cols = terminalWidth()
  var st = Footer(
    buffer: "", rows: rows, cols: cols,
    cwd: getCurrentDir(), agent: "tinyagent",
    model: "nim", activity: "idle",
    ctxUsed: 0, ctxBudget: 0)
  setRawMode()
  try:
    setup(rows)
    renderFooter(st)
    while true:
      let ev = readEvent()
      case ev.kind
      of ekExit: break
      of ekEnter:
        if st.buffer.len > 0:
          writeInline(st, bold("> ") & st.buffer)
          st.buffer = ""
      of ekChar:
        st.buffer.add ev.ch
      of ekBackspace:
        if st.buffer.len > 0:
          st.buffer.setLen(st.buffer.len - 1)
      else: discard
      renderFooter(st)
  finally:
    restoreMode()
    teardown(rows)
    echo "bye."
