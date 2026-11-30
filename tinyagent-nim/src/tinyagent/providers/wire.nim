## What both wire formats share: the provider enum, the request the agent
## loop hands over, the Delta stream it gets back, and the SSE line reader.
##
## Requests carry the session's provider-neutral (Anthropic-shaped) messages
## and tool schemas; each wire module converts them on the way out.

import std/[json, os, strutils, asyncdispatch, asyncnet, httpcore, net, times, uri]
import ../core

type
  ProviderKind* = enum
    pkOpenai    = "openai"
    pkAnthropic = "anthropic"

  MissingKeyError* = object of CatchableError
    ## Raised before the first request when a resolved provider has no key.

  DeltaKind* = enum
    dkText, dkToolUseStart, dkToolUseDelta, dkThinking, dkStop,
    dkUsage, dkError

  Delta* = object
    case kind*: DeltaKind
    of dkText:
      text*: string
    of dkToolUseStart:
      callId*: string
      toolName*: string
    of dkToolUseDelta:
      tdCallId*: string
      chunk*: string
    of dkThinking:
      thinking*: string
    of dkStop:
      reason*: string
    of dkUsage:
      usage*: Usage
    of dkError:
      message*: string

  ProviderRequest* = object
    provider*: ProviderKind
    apiKey*: string
    baseUrl*: string
    model*: string
    systemPrompt*: string
    messages*: JsonNode   ## neutral: [{role, content: [text|tool_use|tool_result]}]
    tools*: JsonNode      ## neutral: [{name, description, input_schema}]
    maxTokens*: int

  StreamJob* = object
    req*: ProviderRequest
    ch*: ptr Channel[Delta]
    cancelFlag*: ptr bool

proc parseProvider*(s: string): ProviderKind =
  case s.strip.toLowerAscii
  of "openai":    pkOpenai
  of "anthropic": pkAnthropic
  else: raise newException(ValueError, "unknown provider: " & s)

proc keyVar*(p: ProviderKind): string =
  case p
  of pkOpenai:    "OPENAI_API_KEY"
  of pkAnthropic: "ANTHROPIC_API_KEY"

proc apiKey*(p: ProviderKind): string =
  result = getEnv(keyVar(p))
  if result.len == 0:
    raise newException(MissingKeyError, keyVar(p) & " is not set (needed for the " &
                       $p & " provider)")

proc baseUrl*(p: ProviderKind): string =
  ## `{OPENAI,ANTHROPIC}_BASE_URL` with one trailing `/` stripped.
  let (envName, default) = case p
    of pkOpenai:    ("OPENAI_BASE_URL", "https://api.openai.com/v1")
    of pkAnthropic: ("ANTHROPIC_BASE_URL", "https://api.anthropic.com")
  result = getEnv(envName, default)
  if result.len == 0: result = default
  if result.endsWith("/"): result.setLen(result.len - 1)

proc newRequest*(p: ProviderKind, model, systemPrompt: string,
                 messages, tools: JsonNode, maxTokens: int): ProviderRequest =
  ProviderRequest(provider: p, apiKey: apiKey(p), baseUrl: baseUrl(p),
                  model: model, systemPrompt: systemPrompt,
                  messages: messages, tools: tools, maxTokens: maxTokens)

proc send*(ch: ptr Channel[Delta], d: Delta) = ch[].send(d)

proc errorMessage*(body: string): string =
  ## Both providers wrap failures as `{"error":{"message":…}}`.
  try:
    let j = parseJson(body)
    let m = j{"error"}{"message"}.getStr
    if m.len > 0: return m
  except CatchableError: discard
  body

proc httpErrorMessage*(code: int, body: string): string =
  ## A non-2xx response shows the provider's `error.message` only; a body
  ## without one falls back to the status and the raw body.
  try:
    let m = parseJson(body){"error"}{"message"}.getStr
    if m.len > 0: return m
  except CatchableError: discard
  "http " & $code & (if body.strip.len > 0: ": " & body.strip else: "")

# ---------------------------------------------------------------------------
# Streaming POST. std/httpclient can't stream a body framed by
# `Connection: close` (it reads it in 4000-byte blocks), so this is a small
# HTTP/1.1 client over an unbuffered `AsyncSocket`: every `recv` returns
# whatever the OS has, which is what token streaming needs. The worker thread
# drives its own dispatcher in 50 ms slices so a cancel lands even while a
# read is pending.

type
  Framing = enum
    frClose, frLength, frChunked

  SseResponse* = ref object
    sock: AsyncSocket
    buf: string         ## received, not yet consumed bytes
    eof: bool
    framing: Framing
    left: int           ## bytes left in the body (frLength) or chunk (frChunked)
    bodyDone: bool
    code*: int          ## HTTP status; 0 if cancelled or stalled before headers
    errorBody*: string  ## body of a non-2xx response (JSON, not SSE)
    idleSecs*: int      ## the idle timeout in force
    stalled*: bool      ## no bytes for `idleSecs`: the request was abandoned

  Settled = enum
    seDone, seCancelled, seIdle

proc idleTimeout*(): int =
  ## `TINYAGENT_IDLE_TIMEOUT` (seconds), default 120; empty counts as unset.
  result = 120
  try:
    let v = parseInt(getEnv("TINYAGENT_IDLE_TIMEOUT").strip)
    if v > 0: result = v
  except ValueError: discard

proc settle[T](f: Future[T], cancel: ptr bool, idleSecs: int): Settled =
  ## Runs the dispatcher until `f` completes, a cancel, or `idleSecs` pass
  ## with `f` still pending (each read is one future, so this is the time
  ## since the last bytes arrived).
  let deadline = epochTime() + idleSecs.float
  while not f.finished:
    if cancel != nil and cancel[]: return seCancelled
    if epochTime() > deadline: return seIdle
    poll(50)
  seDone

when defined(ssl):
  var sslCtx {.threadvar.}: SslContext

proc wait[T](r: SseResponse, f: Future[T], cancel: ptr bool): bool =
  ## True once `f` completed; false on cancel or stall (recorded).
  case settle(f, cancel, r.idleSecs)
  of seDone: true
  of seCancelled: false
  of seIdle:
    r.stalled = true
    false

proc fill(r: SseResponse, cancel: ptr bool): bool =
  ## Reads whatever arrives next into `buf`. False on cancel, stall or EOF.
  if r.eof: return false
  let f = r.sock.recv(16384)
  if not r.wait(f, cancel): return false
  let data = f.read
  if data.len == 0:
    r.eof = true
    return false
  r.buf.add data
  true

proc takeLine(r: SseResponse, cancel: ptr bool, line: var string): bool =
  ## One CRLF-terminated line (without the CRLF).
  while true:
    let nl = r.buf.find("\r\n")
    if nl >= 0:
      line = r.buf[0 ..< nl]
      r.buf = r.buf[nl + 2 .. ^1]
      return true
    if not r.fill(cancel): return false

proc readBody(r: SseResponse, cancel: ptr bool): string =
  ## The next piece of the decoded body; "" when it is over (or cancelled /
  ## stalled, see the flags).
  if r.bodyDone: return ""
  case r.framing
  of frClose:
    if r.buf.len == 0 and not r.fill(cancel):
      r.bodyDone = true
      return ""
    result = move r.buf
    r.buf = ""
  of frLength, frChunked:
    if r.framing == frChunked and r.left == 0:
      var line: string
      if not r.takeLine(cancel, line): (r.bodyDone = true; return "")
      if line.len == 0 and not r.takeLine(cancel, line): (r.bodyDone = true; return "")
      try: r.left = parseHexInt(line.split(';')[0].strip)
      except ValueError: r.left = 0
    if r.left == 0:
      r.bodyDone = true
      return ""
    if r.buf.len == 0 and not r.fill(cancel):
      r.bodyDone = true
      return ""
    let n = min(r.left, r.buf.len)
    result = r.buf[0 ..< n]
    r.buf = r.buf[n .. ^1]
    r.left -= n

proc postStream*(url: string, headers: HttpHeaders, body: string,
                 cancel: ptr bool): SseResponse =
  ## Connecting and waiting for the response headers count as idle time.
  result = SseResponse(idleSecs: idleTimeout())
  let u = parseUri(url)
  let https = u.scheme == "https"
  let port = if u.port.len > 0: parseInt(u.port) elif https: 443 else: 80
  let dialing = asyncnet.dial(u.hostname, Port(port), buffered = false)
  if not result.wait(dialing, cancel): return
  result.sock = dialing.read
  if https:
    when defined(ssl):
      if sslCtx == nil: sslCtx = newContext(verifyMode = CVerifyPeer)
      sslCtx.wrapConnectedSocket(result.sock, handshakeAsClient, u.hostname)
    else:
      raise newException(IOError, "https needs a build with -d:ssl")
  var path = (if u.path.len > 0: u.path else: "/")
  if u.query.len > 0: path &= "?" & u.query
  var head = "POST " & path & " HTTP/1.1\r\nHost: " & u.hostname &
             (if u.port.len > 0: ":" & u.port else: "") & "\r\n" &
             "Content-Length: " & $body.len & "\r\nConnection: close\r\n"
  for k, v in headers: head &= k & ": " & v & "\r\n"
  let sending = result.sock.send(head & "\r\n" & body)
  if not result.wait(sending, cancel): return
  sending.read
  # Status line and headers.
  var line: string
  if not result.takeLine(cancel, line):
    if result.eof: raise newException(IOError, "connection closed before a response")
    return
  let parts = line.splitWhitespace
  let code = (if parts.len >= 2: parseInt(parts[1]) else: 0)
  var length = -1
  while true:
    if not result.takeLine(cancel, line):
      if result.eof: raise newException(IOError, "connection closed in the response headers")
      return
    if line.len == 0: break
    let colon = line.find(':')
    if colon < 0: continue
    let (k, v) = (line[0 ..< colon].strip.toLowerAscii, line[colon + 1 .. ^1].strip)
    if k == "transfer-encoding" and "chunked" in v.toLowerAscii:
      result.framing = frChunked
    elif k == "content-length" and result.framing != frChunked:
      length = parseInt(v)
      result.framing = frLength
  if result.framing == frLength: result.left = length
  result.code = code
  if code div 100 != 2:
    var b = ""
    while true:
      let piece = result.readBody(cancel)
      if piece.len == 0: break
      b.add piece
    if result.stalled or (cancel != nil and cancel[]): return
    result.errorBody = b

proc close*(r: SseResponse) =
  ## Closing drops the socket, also mid-read after a stall.
  if r != nil and r.sock != nil and not r.sock.isClosed: r.sock.close()

proc stallMessage*(r: SseResponse, p: ProviderKind): string =
  "no data from " & $p & " for " & $r.idleSecs & "s"

iterator sseData*(r: SseResponse, cancel: ptr bool): string =
  ## Yields each event's joined `data:` payload. `event:`/comment lines are
  ## ignored: both formats repeat the event type inside the JSON.
  var pending = ""   # bytes not yet terminated by a newline
  var data = ""
  var done = false
  while not done:
    let chunk = r.readBody(cancel)
    if chunk.len > 0:
      pending.add chunk
    else:
      if r.stalled or (cancel != nil and cancel[]): break
      done = true
      pending.add "\n\n"   # flush a final event that lacks its blank line
    var start = 0
    while true:
      let nl = pending.find('\n', start)
      if nl < 0: break
      var line = pending[start ..< nl]
      start = nl + 1
      if line.len > 0 and line[^1] == '\r': line.setLen(line.len - 1)
      if line.len == 0:
        if data.len > 0:
          yield data
          data.setLen(0)
      elif line.startsWith("data:"):
        data.add line[5 .. ^1].strip(trailing = false, chars = {' '})
    pending = pending[start .. ^1]
