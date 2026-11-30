## `openai` wire format — Chat Completions, SSE.
##
## Converts the session's Anthropic-shaped blocks into role messages:
## tool_use -> assistant.tool_calls (arguments as a JSON string),
## tool_result -> one `role:"tool"` message each.

import std/[httpclient, json, os, strutils]
import ../core
import ./wire

proc endpoint(req: ProviderRequest): string = req.baseUrl & "/chat/completions"

proc headersOf(req: ProviderRequest): HttpHeaders =
  newHttpHeaders({
    "authorization": "Bearer " & req.apiKey,
    "content-type":  "application/json"
  })

proc toolsToWire(tools: JsonNode): JsonNode =
  result = newJArray()
  if tools == nil: return
  for t in tools:
    result.add %*{
      "type": "function",
      "function": {
        "name":        t{"name"}.getStr,
        "description": t{"description"}.getStr,
        "parameters":  t{"input_schema"}
      }
    }

proc messagesToWire(systemPrompt: string, messages: JsonNode): JsonNode =
  result = newJArray()
  if systemPrompt.len > 0:
    result.add %*{"role": "system", "content": systemPrompt}
  if messages == nil: return
  for m in messages:
    var text: seq[string] = @[]
    var calls = newJArray()
    var results: seq[JsonNode] = @[]
    for b in m{"content"}:
      case b{"type"}.getStr
      of "text":
        if b{"text"}.getStr.len > 0: text.add b{"text"}.getStr
      of "tool_use":
        calls.add %*{
          "id": b{"id"}.getStr,
          "type": "function",
          "function": {"name": b{"name"}.getStr, "arguments": $b{"input"}}
        }
      of "tool_result":
        # No error flag on Chat Completions: errors carry an "Error: " prefix.
        let c = b{"content"}
        let body = if c.kind == JString: c.getStr else: $c
        results.add %*{
          "role": "tool",
          "tool_call_id": b{"tool_use_id"}.getStr,
          "content": (if b{"is_error"}.getBool: "Error: " & body else: body)
        }
      else: discard
    case m{"role"}.getStr
    of "user":
      for r in results: result.add r
      if text.len > 0:
        result.add %*{"role": "user", "content": text.join("\n")}
    of "assistant":
      if text.len == 0 and calls.len == 0: continue
      var a = %*{"role": "assistant",
                 "content": (if text.len > 0: %text.join("\n") else: newJNull())}
      if calls.len > 0: a["tool_calls"] = calls
      result.add a
    else: discard

proc buildBody*(req: ProviderRequest, stream: bool): JsonNode =
  result = %*{
    "model":                 req.model,
    "max_completion_tokens": req.maxTokens,
    "messages":              messagesToWire(req.systemPrompt, req.messages)
  }
  # gpt-6-luna rejects function tools at any effort but "none"; an explicitly
  # empty variable omits the field for servers that don't know it.
  let effort = if existsEnv("OPENAI_REASONING_EFFORT"): getEnv("OPENAI_REASONING_EFFORT")
               else: "none"
  if effort.len > 0: result["reasoning_effort"] = %effort
  let tools = toolsToWire(req.tools)
  if tools.len > 0: result["tools"] = tools
  if stream:
    result["stream"] = %true
    result["stream_options"] = %*{"include_usage": true}

proc callOnce*(req: ProviderRequest): (int, string) =
  let c = newHttpClient(timeout = idleTimeout() * 1000)
  defer: c.close()
  c.headers = headersOf(req)
  let resp = c.request(endpoint(req), HttpPost, body = $buildBody(req, false))
  (resp.code.int, resp.body)

proc stopReason(finish: string): string =
  case finish
  of "tool_calls": "tool_use"
  of "length":     "max_tokens"
  else:            "end_turn"

proc runStream*(job: StreamJob) =
  ## Streams one response. finish_reason arrives before the usage chunk, so
  ## Stop is only sent once the stream is over (`[DONE]` or EOF).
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
    var callIds: seq[string] = @[]   # tool_calls[].index -> call id
    var stop = "end_turn"
    for data in sseData(resp, job.cancelFlag):
      if data == "[DONE]": break
      var j: JsonNode
      try: j = parseJson(data)
      except CatchableError: continue
      if j.hasKey("error"):
        send(ch, Delta(kind: dkError, message: errorMessage(data)))
        stop = "error"
        break
      let u = j{"usage"}
      if u != nil and u.kind == JObject:
        send(ch, Delta(kind: dkUsage, usage: Usage(
          inTok:     u{"prompt_tokens"}.getInt,
          outTok:    u{"completion_tokens"}.getInt,
          cacheRead: u{"prompt_tokens_details"}{"cached_tokens"}.getInt)))
      let choices = j{"choices"}
      if choices == nil or choices.len == 0: continue
      let choice = choices[0]
      let delta = choice{"delta"}
      let content = delta{"content"}
      if content != nil and content.kind == JString and content.getStr.len > 0:
        send(ch, Delta(kind: dkText, text: content.getStr))
      for tc in delta{"tool_calls"}.getElems:
        let idx = tc{"index"}.getInt
        while callIds.len <= idx: callIds.add ""
        let fn = tc{"function"}
        if callIds[idx].len == 0:
          let id = tc{"id"}.getStr
          callIds[idx] = if id.len > 0: id else: "call_" & newUlid()
          send(ch, Delta(kind: dkToolUseStart, callId: callIds[idx],
                         toolName: fn{"name"}.getStr))
        let args = fn{"arguments"}.getStr
        if args.len > 0:
          send(ch, Delta(kind: dkToolUseDelta, tdCallId: callIds[idx],
                         chunk: args))
      let finish = choice{"finish_reason"}
      if finish != nil and finish.kind == JString:
        stop = stopReason(finish.getStr)
    if resp.stalled:
      # Abandon the turn: no assistant message is logged for an error.
      send(ch, Delta(kind: dkError, message: resp.stallMessage(job.req.provider)))
      stop = "error"
    if job.cancelFlag != nil and job.cancelFlag[]: stop = "cancelled"
    send(ch, Delta(kind: dkStop, reason: stop))
  except CatchableError as e:
    send(ch, Delta(kind: dkError, message: e.msg))
    send(ch, Delta(kind: dkStop, reason: "error"))
