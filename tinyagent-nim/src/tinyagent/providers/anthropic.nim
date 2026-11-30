## `anthropic` wire format — Messages API, SSE.
##
## The session log is already Anthropic-shaped, so conversion is mostly
## filtering: drop thinking blocks (no signatures here), empty text, and
## messages left empty after that.

import std/[httpclient, json]
import ../core
import ./wire

const anthropicVersion = "2023-06-01"

proc endpoint(req: ProviderRequest): string = req.baseUrl & "/v1/messages"

proc headersOf(req: ProviderRequest): HttpHeaders =
  newHttpHeaders({
    "x-api-key":         req.apiKey,
    "anthropic-version": anthropicVersion,
    "content-type":      "application/json"
  })

proc toWire(messages: JsonNode): JsonNode =
  result = newJArray()
  if messages == nil: return
  for m in messages:
    var blocks = newJArray()
    for b in m{"content"}:
      case b{"type"}.getStr
      of "text":
        if b{"text"}.getStr.len > 0: blocks.add b
      of "tool_use", "tool_result":
        blocks.add b
      else: discard
    if blocks.len > 0:
      result.add %*{"role": m{"role"}.getStr, "content": blocks}

proc buildBody*(req: ProviderRequest, stream: bool): JsonNode =
  result = %*{
    "model":      req.model,
    "max_tokens": req.maxTokens,
    "messages":   toWire(req.messages)
  }
  if req.systemPrompt.len > 0:
    result["system"] = %req.systemPrompt
  if req.tools != nil and req.tools.len > 0:
    result["tools"] = req.tools
  if stream: result["stream"] = %true

proc callOnce*(req: ProviderRequest): (int, string) =
  ## Non-streaming POST; returns (status, raw body).
  let c = newHttpClient(timeout = idleTimeout() * 1000)
  defer: c.close()
  c.headers = headersOf(req)
  let resp = c.request(endpoint(req), HttpPost, body = $buildBody(req, false))
  (resp.code.int, resp.body)

proc usageOf(u: JsonNode): Usage =
  Usage(inTok:     u{"input_tokens"}.getInt,
        outTok:    u{"output_tokens"}.getInt,
        cacheRead: u{"cache_read_input_tokens"}.getInt)

proc runStream*(job: StreamJob) =
  ## Streams one response, pushing Deltas; always ends with exactly one Stop.
  let ch = job.ch
  try:
    let headers = headersOf(job.req)
    headers["accept"] = "text/event-stream"
    let resp = postStream(endpoint(job.req), headers,
                          $buildBody(job.req, true), job.cancelFlag)
    defer: resp.close()
    if resp.stalled:
      send(ch, Delta(kind: dkError, message: resp.stallMessage(job.req.provider)))
      send(ch, Delta(kind: dkStop, reason: "error"))
      return
    if resp.code == 0:
      send(ch, Delta(kind: dkStop, reason: "cancelled"))
      return
    if resp.code div 100 != 2:
      send(ch, Delta(kind: dkError, message: "http " & $resp.code & ": " &
                     errorMessage(resp.errorBody)))
      send(ch, Delta(kind: dkStop, reason: "error"))
      return
    var toolIds: seq[string] = @[]   # content-block index -> tool call id
    var stop = "end_turn"
    for data in sseData(resp, job.cancelFlag):
      var j: JsonNode
      try: j = parseJson(data)
      except CatchableError: continue
      case j{"type"}.getStr
      of "message_start":
        send(ch, Delta(kind: dkUsage, usage: usageOf(j{"message"}{"usage"})))
      of "content_block_start":
        let idx = j{"index"}.getInt
        while toolIds.len <= idx: toolIds.add ""
        let cb = j{"content_block"}
        if cb{"type"}.getStr == "tool_use":
          toolIds[idx] = cb{"id"}.getStr
          send(ch, Delta(kind: dkToolUseStart, callId: toolIds[idx],
                         toolName: cb{"name"}.getStr))
      of "content_block_delta":
        let idx = j{"index"}.getInt
        let d = j{"delta"}
        case d{"type"}.getStr
        of "text_delta":
          send(ch, Delta(kind: dkText, text: d{"text"}.getStr))
        of "input_json_delta":
          if idx < toolIds.len:
            send(ch, Delta(kind: dkToolUseDelta, tdCallId: toolIds[idx],
                           chunk: d{"partial_json"}.getStr))
        of "thinking_delta":
          send(ch, Delta(kind: dkThinking, thinking: d{"thinking"}.getStr))
        else: discard
      of "message_delta":
        let r = j{"delta"}{"stop_reason"}
        if r != nil and r.kind == JString: stop = r.getStr
        if j.hasKey("usage"):
          send(ch, Delta(kind: dkUsage, usage: usageOf(j["usage"])))
      of "message_stop":
        break   # after message_delta, so the output-token count is in
      of "error":
        send(ch, Delta(kind: dkError, message: errorMessage(data)))
        stop = "error"
        break
      else: discard
    if resp.stalled:
      # Abandon the turn: no assistant message is logged for an error.
      send(ch, Delta(kind: dkError, message: resp.stallMessage(job.req.provider)))
      stop = "error"
    if job.cancelFlag != nil and job.cancelFlag[]: stop = "cancelled"
    send(ch, Delta(kind: dkStop, reason: stop))
  except CatchableError as e:
    send(ch, Delta(kind: dkError, message: e.msg))
    send(ch, Delta(kind: dkStop, reason: "error"))
