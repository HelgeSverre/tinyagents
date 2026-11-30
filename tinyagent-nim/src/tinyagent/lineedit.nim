## The prompt line editor (SPECIFICATION.md → Prompt line editor).
##
## The only raw-mode code in the program. `readLine` puts the terminal in raw
## mode, owns exactly one row while the user types, and hands the terminal
## back in cooked mode before it returns — so a turn always runs cooked, and
## SIGINT works there as usual. Bytes are decoded into `Key`s (a variant
## object), and one `case` applies each key to the buffer.

import std/[posix, termios, unicode, strutils, sequtils, exitprocs]
import ./term

var ECHOCTL {.importc, header: "<termios.h>".}: Cflag

const
  prompt = "> "
  promptWidth = 2
  escTimeoutMs = 50   ## a lone ESC: nothing else arrived within this window
  pasteEnd = "\e[201~"

type
  KeyKind = enum
    kkInsert, kkPaste, kkBackspace, kkDelete, kkCtrlD, kkHangup,
    kkLeft, kkRight, kkWordLeft, kkWordRight, kkHome, kkEnd,
    kkKillToStart, kkKillToEnd, kkKillWord, kkHistPrev, kkHistNext,
    kkClear, kkInterrupt, kkSubmit, kkIgnore

  Key = object
    case kind: KeyKind
    of kkInsert: rune: Rune
    of kkPaste: text: seq[Rune]
    else: discard

  ReadKind* = enum
    rkLine, rkEof

  ReadResult* = object
    case kind*: ReadKind
    of rkLine: line*: string   ## trimmed of leading/trailing spaces
    of rkEof: discard

  Editor* = ref object
    history: seq[string]
    status: proc(): string     ## the status line, reprinted by Ctrl-L
    buf: seq[Rune]
    pos: int
    histIdx: int               ## == history.len while editing the live line
    draft: seq[Rune]

# ---------------------------------------------------------------------------
# Terminal modes. Plain globals so the SIGTERM/SIGHUP handler can reach them.

var
  saved: Termios        ## the settings found at startup
  haveSaved = false
  rawActive {.volatile.} = false

proc rawMode(t: Termios): Termios =
  result = t
  result.c_iflag = result.c_iflag and not (IXON or ICRNL or BRKINT)
  result.c_lflag = result.c_lflag and not (ICANON or ECHO or ISIG or IEXTEN)
  result.c_cc[VMIN] = 1.char
  result.c_cc[VTIME] = 0.char

proc turnMode(t: Termios): Termios =
  ## Cooked, as saved — except the kernel's `^C` echo, which would land
  ## after the streamed text and keep `[cancelled]`'s line from being fresh.
  result = t
  result.c_lflag = result.c_lflag and not ECHOCTL

proc writeAll(s: string) =
  stdout.write(s)
  stdout.flushFile

proc enterRaw() =
  var t = rawMode(saved)
  discard tcsetattr(STDIN_FILENO, TCSADRAIN, addr t)
  rawActive = true
  writeAll("\e[?2004h")

proc leaveRaw() =
  ## Back to cooked mode for the turn; bracketed paste off.
  if rawActive:
    writeAll("\e[?2004l")
    rawActive = false
  var t = turnMode(saved)
  discard tcsetattr(STDIN_FILENO, TCSADRAIN, addr t)

proc restoreTerminal*() =
  ## The saved settings, exactly. Every exit path ends here.
  if not haveSaved: return
  if rawActive:
    writeAll("\e[?2004l")
    rawActive = false
  discard tcsetattr(STDIN_FILENO, TCSADRAIN, addr saved)

proc onFatalSignal(sig: cint) {.noconv.} =
  ## SIGTERM / SIGHUP: async-signal-safe calls only, then die by the signal.
  if rawActive:
    discard posix.write(STDOUT_FILENO, cstring("\e[?2004l"), 8)
  if haveSaved: discard tcsetattr(STDIN_FILENO, TCSANOW, addr saved)
  discard signal(sig, SIG_DFL)
  discard kill(getpid(), sig)

proc newEditor*(status: proc(): string): Editor =
  ## Call only when stdin and stdout are TTYs.
  result = Editor(status: status)
  if tcgetattr(STDIN_FILENO, addr saved) == 0:
    haveSaved = true
    addExitProc(restoreTerminal)
    var sa: Sigaction
    sa.sa_handler = onFatalSignal
    discard sigemptyset(sa.sa_mask)
    for sig in [SIGTERM, SIGHUP]: discard sigaction(sig, sa, nil)

proc termCols(): int =
  var ws: IOctl_WinSize
  result = 80
  if ioctl(STDOUT_FILENO, TIOCGWINSZ, addr ws) == 0 and ws.ws_col > 0:
    result = ws.ws_col.int

# ---------------------------------------------------------------------------
# Display width (the spec's table, nothing more).

proc width(r: Rune): int =
  case r.int
  of 0x0300..0x036F, 0x200B..0x200F, 0xFE00..0xFE0F: 0
  of 0x1100..0x115F, 0x2E80..0x303E, 0x3041..0x33FF, 0x3400..0x4DBF,
     0x4E00..0x9FFF, 0xA000..0xA4CF, 0xAC00..0xD7A3, 0xF900..0xFAFF,
     0xFE30..0xFE4F, 0xFF00..0xFF60, 0xFFE0..0xFFE6, 0x1F300..0x1F64F,
     0x1F900..0x1F9FF, 0x20000..0x3FFFD: 2
  else: 1

proc width(s: openArray[Rune], a, b: int): int =
  for i in a ..< b: result += width(s[i])

# ---------------------------------------------------------------------------
# Input: bytes → keys.

proc readByte(timeoutMs: cint = -1): int =
  ## The next byte, -1 on timeout, -2 at end of input.
  var pfd = TPollfd(fd: STDIN_FILENO, events: POLLIN)
  while true:
    let r = poll(addr pfd, 1, timeoutMs)
    if r == 0: return -1
    if r < 0:
      if errno == EINTR: continue
      return -2
    var c: char
    let n = posix.read(STDIN_FILENO, addr c, 1)
    if n == 1: return c.int
    if n < 0 and errno == EINTR: continue
    return -2

proc decodeUtf8(lead: int): Key =
  ## A partial sequence waits (blocking) for its remaining bytes.
  let (more, init) =
    if lead in 0xC2..0xDF: (1, lead and 0x1F)
    elif lead in 0xE0..0xEF: (2, lead and 0x0F)
    elif lead in 0xF0..0xF4: (3, lead and 0x07)
    else: return Key(kind: kkIgnore)
  var cp = init
  for _ in 1 .. more:
    let b = readByte()
    if b < 0x80 or b > 0xBF: return Key(kind: kkIgnore)
    cp = (cp shl 6) or (b and 0x3F)
  Key(kind: kkInsert, rune: Rune(cp))

proc readPaste(): Key =
  ## Everything up to `ESC[201~`; CR, LF and Tab become a space each, other
  ## control characters are dropped.
  var raw = ""
  while not raw.endsWith(pasteEnd):
    let b = readByte()
    if b < 0: break
    raw.add b.char
  if raw.endsWith(pasteEnd): raw.setLen(raw.len - pasteEnd.len)
  var text: seq[Rune]
  for r in raw.runes:
    case r.int
    of 0x09, 0x0A, 0x0D: text.add Rune(' ')
    of 0x00..0x08, 0x0B, 0x0C, 0x0E..0x1F, 0x7F: discard
    else: text.add r
  Key(kind: kkPaste, text: text)

proc csiKey(params: string, final: char): Key =
  let kind = case final
    of 'A': (if params == "": kkHistPrev else: kkIgnore)
    of 'B': (if params == "": kkHistNext else: kkIgnore)
    of 'C': (case params
             of "": kkRight
             of "1;5": kkWordRight
             else: kkIgnore)
    of 'D': (case params
             of "": kkLeft
             of "1;5": kkWordLeft
             else: kkIgnore)
    of 'H': (if params == "": kkHome else: kkIgnore)
    of 'F': (if params == "": kkEnd else: kkIgnore)
    of '~': (case params
             of "3": kkDelete
             of "1", "7": kkHome
             of "4", "8": kkEnd
             of "200": return readPaste()
             else: kkIgnore)
    else: kkIgnore
  Key(kind: kind)

proc escapeKey(): Key =
  ## After ESC. Unknown sequences are consumed whole and ignored.
  let b = readByte(escTimeoutMs)
  case b
  of '['.int:
    var params = ""
    while true:
      let c = readByte(escTimeoutMs)
      if c < 0: return Key(kind: kkIgnore)
      if c in 0x40..0x7E: return csiKey(params, c.char)
      if c notin 0x20..0x3F: return Key(kind: kkIgnore)
      params.add c.char
  of 'O'.int:
    let kind = case readByte(escTimeoutMs)
      of 'A'.int: kkHistPrev
      of 'B'.int: kkHistNext
      of 'C'.int: kkRight
      of 'D'.int: kkLeft
      of 'H'.int: kkHome
      of 'F'.int: kkEnd
      else: kkIgnore
    return Key(kind: kind)
  of 'b'.int: return Key(kind: kkWordLeft)
  of 'f'.int: return Key(kind: kkWordRight)
  else: return Key(kind: kkIgnore)   # lone ESC (timeout) or Alt-<other>

proc nextKey(): Key =
  let b = readByte()
  case b
  of -2, -1: Key(kind: kkHangup)
  of 0x1B: escapeKey()
  of 0x7F, 0x08: Key(kind: kkBackspace)
  of 0x01: Key(kind: kkHome)
  of 0x02: Key(kind: kkLeft)
  of 0x03: Key(kind: kkInterrupt)
  of 0x04: Key(kind: kkCtrlD)
  of 0x05: Key(kind: kkEnd)
  of 0x06: Key(kind: kkRight)
  of 0x0A, 0x0D: Key(kind: kkSubmit)
  of 0x0B: Key(kind: kkKillToEnd)
  of 0x0C: Key(kind: kkClear)
  of 0x0E: Key(kind: kkHistNext)
  of 0x10: Key(kind: kkHistPrev)
  of 0x15: Key(kind: kkKillToStart)
  of 0x17: Key(kind: kkKillWord)
  of 0x00, 0x07, 0x09, 0x0F, 0x11..0x14, 0x16, 0x18..0x1A, 0x1C..0x1F:
    Key(kind: kkIgnore)   # Tab and every other unlisted control byte
  of 0x20 .. 0x7E: Key(kind: kkInsert, rune: Rune(b))
  else: decodeUtf8(b)

# ---------------------------------------------------------------------------
# Rendering.

proc render(ed: Editor) =
  ## `\r`, prompt, the visible slice, erase to end of line, place the cursor.
  let cols = termCols()
  var start = 0
  while start < ed.pos and promptWidth + width(ed.buf, start, ed.pos) >= cols:
    inc start
  var stop = ed.buf.len
  while stop > start and promptWidth + width(ed.buf, start, stop) > cols:
    dec stop
  let col = promptWidth + width(ed.buf, start, ed.pos)
  writeAll("\r" & bold(prompt) & $ed.buf[start ..< stop] & "\e[0K\r\e[" &
           $col & "C")

proc renderFull(ed: Editor) =
  ## The whole buffer, unscrolled (it may wrap): on submit and Ctrl-C.
  writeAll("\r" & bold(prompt) & $ed.buf & "\e[0K")

# ---------------------------------------------------------------------------
# Editing.

proc isSpace(r: Rune): bool = r == Rune(' ')

proc wordLeft(ed: Editor): int =
  result = ed.pos
  while result > 0 and ed.buf[result - 1].isSpace: dec result
  while result > 0 and not ed.buf[result - 1].isSpace: dec result

proc wordRight(ed: Editor): int =
  result = ed.pos
  while result < ed.buf.len and ed.buf[result].isSpace: inc result
  while result < ed.buf.len and not ed.buf[result].isSpace: inc result

proc cut(ed: Editor, a, b: int) =
  ed.buf.delete(a ..< b)
  ed.pos = a

proc insert(ed: Editor, rs: openArray[Rune]) =
  ed.buf.insert(rs, ed.pos)
  ed.pos += rs.len

proc recall(ed: Editor, idx: int) =
  ## Moves through history; the live line is kept as a draft.
  if idx < 0 or idx > ed.history.len or idx == ed.histIdx: return
  if ed.histIdx == ed.history.len: ed.draft = ed.buf
  ed.histIdx = idx
  ed.buf = if idx == ed.history.len: ed.draft else: ed.history[idx].toRunes
  ed.pos = ed.buf.len

proc reset(ed: Editor) =
  ed.buf = @[]
  ed.pos = 0
  ed.draft = @[]
  ed.histIdx = ed.history.len

proc readLine*(ed: Editor): ReadResult =
  ## Edits one line in raw mode. Returns with the terminal cooked again.
  enterRaw()
  defer: leaveRaw()
  ed.reset()
  ed.render()
  while true:
    let key = nextKey()
    case key.kind
    of kkInsert: ed.insert([key.rune])
    of kkPaste: ed.insert(key.text)
    of kkBackspace:
      if ed.pos > 0: ed.cut(ed.pos - 1, ed.pos)
    of kkDelete:
      if ed.pos < ed.buf.len: ed.cut(ed.pos, ed.pos + 1)
    of kkCtrlD, kkHangup:
      if ed.buf.len == 0 or key.kind == kkHangup:
        writeAll("\r\n")
        return ReadResult(kind: rkEof)
      if ed.pos < ed.buf.len: ed.cut(ed.pos, ed.pos + 1)
    of kkLeft: ed.pos = max(0, ed.pos - 1)
    of kkRight: ed.pos = min(ed.buf.len, ed.pos + 1)
    of kkWordLeft: ed.pos = ed.wordLeft
    of kkWordRight: ed.pos = ed.wordRight
    of kkHome: ed.pos = 0
    of kkEnd: ed.pos = ed.buf.len
    of kkKillToStart: ed.cut(0, ed.pos)
    of kkKillToEnd: ed.buf.setLen(ed.pos)
    of kkKillWord: ed.cut(ed.wordLeft, ed.pos)
    of kkHistPrev: ed.recall(ed.histIdx - 1)
    of kkHistNext: ed.recall(ed.histIdx + 1)
    of kkClear: writeAll("\e[H\e[2J" & ed.status() & "\r\n")
    of kkInterrupt:
      ed.renderFull()
      writeAll("^C\r\n")
      ed.reset()
    of kkSubmit:
      ed.renderFull()
      writeAll("\r\n")
      let line = ($ed.buf).strip(chars = {' '})
      if line.len > 0 and (ed.history.len == 0 or ed.history[^1] != line):
        ed.history.add line
      return ReadResult(kind: rkLine, line: line)
    of kkIgnore: discard
    ed.render()
