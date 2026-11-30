## Anthropic (Claude) messages.create client.
##
## Two entry points:
##   - `callOnce`    — non-streaming POST (used for --debug-prompt).
##   - `streamCall`  — SSE POST; deltas posted to a Channel[Delta].
##
## Sync HTTP via `std/httpclient`. Streaming uses `resp.bodyStream.readLine`
## which we verified delivers each SSE line promptly on macOS. The streaming
## call runs on a worker thread so the TUI stays responsive.

import std/[httpclient, json, os, strutils, streams]
import ../core

const
  anthropicUrl*      = "https://api.anthropic.com/v1/messages"
  anthropicVersion   = "2023-06-01"

type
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
      inputChunk*: string      # always "" here, accumulates in dkToolUseDelta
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

  NonStreamResult* = object
    blocks*: seq[ContentBlock]
    usage*: Usage
    stopReason*: string
    raw*: JsonNode

  AnthropicRequest* = object
    model*: string
    systemPrompt*: string
    messages*: JsonNode          # Array of {role, content: [...]}
    tools*: JsonNode             # Array of {name, description, input_schema}
    maxTokens*: int

proc apiKey(): string =
  result = getEnv("ANTHROPIC_API_KEY")
  if result.len == 0:
    raise newException(IOError, "ANTHROPIC_API_KEY not set")

proc newClient(): HttpClient =
  result = newHttpClient(timeout = 180_000)

proc headersOf(): HttpHeaders =
  newHttpHeaders({
    "x-api-key":         apiKey(),
    "anthropic-version": anthropicVersion,
    "content-type":      "application/json"
  })

proc buildBody*(req: AnthropicRequest, stream: bool): JsonNode =
  result = %*{
    "model":      req.model,
    "max_tokens": (if req.maxTokens > 0: req.maxTokens else: 4096),
    "messages":   req.messages
  }
  if req.systemPrompt.len > 0:
    result["system"] = %req.systemPrompt
  if req.tools != nil and req.tools.kind == JArray and req.tools.len > 0:
    result["tools"] = req.tools
  if stream: result["stream"] = %true

# ---------------------------------------------------------------------------
# Non-streaming (--debug-prompt / one-shot).

proc callOnce*(req: AnthropicRequest): NonStreamResult =
  let c = newClient()
  c.headers = headersOf()
  let body = buildBody(req, false)
  let resp = c.request(anthropicUrl, HttpPost, body = $body)
  let raw = parseJson(resp.body)
  if resp.code.int != 200:
    raise newException(IOError, "anthropic http " & $resp.code & ": " & resp.body)
  var r = NonStreamResult(raw: raw, blocks: @[], stopReason: raw{"stop_reason"}.getStr)
  if raw.hasKey("content"):
    for b in raw["content"]:
      r.blocks.add blockFromJson(b)
  if raw.hasKey("usage"):
    r.usage.inTok     = raw["usage"]{"input_tokens"}.getInt
    r.usage.outTok    = raw["usage"]{"output_tokens"}.getInt
    r.usage.cacheRead = raw["usage"]{"cache_read_input_tokens"}.getInt
  return r

# ---------------------------------------------------------------------------
# Streaming — thread entrypoint.
#
# We push Delta values into a Channel. The consumer reads in the main thread.

type
  StreamJob* = object
    req*: AnthropicRequest
    ch*:  ptr Channel[Delta]
    cancelFlag*: ptr bool   # set to true to abort

# A single index block can have many delta types. Track the current one.
type
  BlockAccumKind = enum
    baText, baToolUse, baThinking, baOther
  BlockAccum = object
    kind: BlockAccumKind
    toolName: string
    toolCallId: string
    inputBuf: string        # JSON partial for tool_use

proc send(ch: ptr Channel[Delta], d: Delta) = ch[].send(d)

proc parseSseEvent(line: string, dataBuf: var string): bool =
  ## Returns true when a full event is ready (empty line terminator).
  if line.len == 0:
    return true
  if line.startsWith("data:"):
    var payload = line[5 .. ^1]
    if payload.len > 0 and payload[0] == ' ': payload = payload[1..^1]
    dataBuf.add payload
  return false

proc handleSseData*(data: string, blocks: var seq[BlockAccum],
                    ch: ptr Channel[Delta]) =
  if data.len == 0: return
  var j: JsonNode
  try: j = parseJson(data)
  except CatchableError:
    return
  let t = j{"type"}.getStr
  case t
  of "content_block_start":
    let idx = j{"index"}.getInt
    while blocks.len <= idx: blocks.add BlockAccum(kind: baOther)
    let cb = j{"content_block"}
    case cb{"type"}.getStr
    of "text":
      blocks[idx] = BlockAccum(kind: baText)
    of "tool_use":
      blocks[idx] = BlockAccum(
        kind: baToolUse,
        toolName: cb{"name"}.getStr,
        toolCallId: cb{"id"}.getStr,
        inputBuf: "")
      send(ch, Delta(kind: dkToolUseStart,
                     callId: cb{"id"}.getStr,
                     toolName: cb{"name"}.getStr))
    of "thinking":
      blocks[idx] = BlockAccum(kind: baThinking)
    else:
      blocks[idx] = BlockAccum(kind: baOther)
  of "content_block_delta":
    let idx = j{"index"}.getInt
    if idx >= blocks.len: return
    let d = j{"delta"}
    case d{"type"}.getStr
    of "text_delta":
      let tx = d{"text"}.getStr
      send(ch, Delta(kind: dkText, text: tx))
    of "input_json_delta":
      let chunk = d{"partial_json"}.getStr
      blocks[idx].inputBuf.add chunk
      send(ch, Delta(kind: dkToolUseDelta,
                     tdCallId: blocks[idx].toolCallId,
                     chunk: chunk))
    of "thinking_delta":
      send(ch, Delta(kind: dkThinking, thinking: d{"thinking"}.getStr))
    else: discard
  of "content_block_stop":
    discard
  of "message_delta":
    let d = j{"delta"}
    if d.hasKey("stop_reason") and d["stop_reason"].kind != JNull:
      send(ch, Delta(kind: dkStop, reason: d["stop_reason"].getStr))
    if j.hasKey("usage"):
      var u: Usage
      u.inTok     = j["usage"]{"input_tokens"}.getInt
      u.outTok    = j["usage"]{"output_tokens"}.getInt
      u.cacheRead = j["usage"]{"cache_read_input_tokens"}.getInt
      send(ch, Delta(kind: dkUsage, usage: u))
  of "message_start":
    if j.hasKey("message") and j["message"].hasKey("usage"):
      var u: Usage
      u.inTok     = j["message"]["usage"]{"input_tokens"}.getInt
      u.outTok    = j["message"]["usage"]{"output_tokens"}.getInt
      u.cacheRead = j["message"]["usage"]{"cache_read_input_tokens"}.getInt
      send(ch, Delta(kind: dkUsage, usage: u))
  of "message_stop":
    discard
  of "error":
    send(ch, Delta(kind: dkError, message: $j))
  else:
    discard

proc runStream*(job: StreamJob) {.thread.} =
  ## Worker thread: streams from Anthropic and pushes deltas to job.ch.
  try:
    let c = newHttpClient(timeout = 600_000)
    c.headers = headersOf()
    c.headers["accept"] = "text/event-stream"
    let body = buildBody(job.req, true)
    let resp = c.request(anthropicUrl, HttpPost, body = $body)
    if resp.code.int != 200:
      let txt = try: resp.body except CatchableError: ""
      send(job.ch, Delta(kind: dkError,
                          message: "http " & $resp.code & " " & txt))
      send(job.ch, Delta(kind: dkStop, reason: "error"))
      return
    var dataBuf = ""
    var line = ""
    var blocks: seq[BlockAccum] = @[]
    while not resp.bodyStream.atEnd:
      if job.cancelFlag != nil and job.cancelFlag[]:
        send(job.ch, Delta(kind: dkStop, reason: "canceled"))
        return
      if resp.bodyStream.readLine(line):
        # Strip optional \r (SSE uses CRLF on some servers).
        if line.len > 0 and line[^1] == '\r':
          line.setLen(line.len - 1)
        if parseSseEvent(line, dataBuf):
          handleSseData(dataBuf, blocks, job.ch)
          dataBuf.setLen(0)
      else:
        break
    if dataBuf.len > 0:
      handleSseData(dataBuf, blocks, job.ch)
    send(job.ch, Delta(kind: dkStop, reason: "end_turn"))
  except CatchableError as e:
    send(job.ch, Delta(kind: dkError, message: e.msg))
    send(job.ch, Delta(kind: dkStop, reason: "error"))
