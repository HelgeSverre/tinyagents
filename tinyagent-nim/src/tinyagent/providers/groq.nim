## Groq (OpenAI-compatible) chat.completions client, streaming + non-streaming.
##
## Translates OpenAI-style tool calls into our internal Delta stream so the
## agent loop doesn't care which provider produced the tokens.

import std/[httpclient, json, os, strutils, streams]
import ../core
import ./anthropic  # reuse Delta / StreamJob-like shape

const groqUrl* = "https://api.groq.com/openai/v1/chat/completions"

proc apiKey(): string =
  result = getEnv("GROQ_API_KEY")
  if result.len == 0:
    raise newException(IOError, "GROQ_API_KEY not set")

proc headersOf(): HttpHeaders =
  newHttpHeaders({
    "authorization": "Bearer " & apiKey(),
    "content-type":  "application/json"
  })

type
  GroqRequest* = object
    model*:        string
    systemPrompt*: string
    messages*:     JsonNode    # our Anthropic-style messages; we convert
    tools*:        JsonNode    # Anthropic-style; converted to OpenAI style
    maxTokens*:    int

proc anthropicToolsToOpenAI(tools: JsonNode): JsonNode =
  result = newJArray()
  if tools == nil or tools.kind != JArray: return
  for t in tools:
    let fn = %*{
      "type": "function",
      "function": {
        "name":        t{"name"}.getStr,
        "description": t{"description"}.getStr,
        "parameters":  t{"input_schema"}
      }
    }
    result.add fn

proc anthropicMsgsToOpenAI(systemPrompt: string, msgs: JsonNode): JsonNode =
  ## Convert Anthropic content-block messages to OpenAI role-based messages.
  ## - system prompt -> {"role":"system", ...}
  ## - user/assistant text blocks -> flattened content string
  ## - tool_use blocks -> assistant.tool_calls
  ## - tool_result blocks -> {"role":"tool", "tool_call_id": ..., "content": ...}
  result = newJArray()
  if systemPrompt.len > 0:
    result.add %*{"role": "system", "content": systemPrompt}
  if msgs == nil: return
  for m in msgs:
    let role = m{"role"}.getStr
    let content = m{"content"}
    var textParts: seq[string] = @[]
    var toolCalls = newJArray()
    var toolResults: seq[JsonNode] = @[]
    if content.kind == JArray:
      for b in content:
        case b{"type"}.getStr
        of "text":
          textParts.add b{"text"}.getStr
        of "tool_use":
          toolCalls.add %*{
            "id":   b{"id"}.getStr,
            "type": "function",
            "function": {
              "name":      b{"name"}.getStr,
              "arguments": $b{"input"}
            }
          }
        of "tool_result":
          let c = b{"content"}
          let cs = if c.kind == JString: c.getStr else: $c
          toolResults.add %*{
            "role": "tool",
            "tool_call_id": b{"tool_use_id"}.getStr,
            "content": cs
          }
        else: discard
    elif content.kind == JString:
      textParts.add content.getStr
    if role == "user":
      # User messages are either text or pure tool_result carriers.
      if toolResults.len > 0:
        for tr in toolResults: result.add tr
      if textParts.len > 0:
        result.add %*{"role":"user", "content": textParts.join("\n")}
    elif role == "assistant":
      var asst = %*{"role":"assistant"}
      if textParts.len > 0:
        asst["content"] = %textParts.join("\n")
      else:
        asst["content"] = newJNull()
      if toolCalls.len > 0:
        asst["tool_calls"] = toolCalls
      result.add asst

proc buildBody*(req: GroqRequest, stream: bool): JsonNode =
  result = %*{
    "model":      req.model,
    "messages":   anthropicMsgsToOpenAI(req.systemPrompt, req.messages),
    "max_tokens": (if req.maxTokens > 0: req.maxTokens else: 4096)
  }
  let oTools = anthropicToolsToOpenAI(req.tools)
  if oTools.len > 0:
    result["tools"] = oTools
  if stream: result["stream"] = %true

# ---------------------------------------------------------------------------
# Non-streaming

proc callOnce*(req: GroqRequest): NonStreamResult =
  let c = newHttpClient(timeout = 180_000)
  c.headers = headersOf()
  let resp = c.request(groqUrl, HttpPost, body = $buildBody(req, false))
  let raw = parseJson(resp.body)
  if resp.code.int != 200:
    raise newException(IOError, "groq http " & $resp.code & ": " & resp.body)
  var r = NonStreamResult(raw: raw, blocks: @[], stopReason: "end_turn")
  if raw.hasKey("choices") and raw["choices"].len > 0:
    let ch = raw["choices"][0]
    let msg = ch{"message"}
    let finish = ch{"finish_reason"}.getStr
    r.stopReason = case finish
                   of "stop":       "end_turn"
                   of "tool_calls": "tool_use"
                   of "length":     "max_tokens"
                   else:            finish
    if msg.hasKey("content") and msg["content"].kind == JString and
       msg["content"].getStr.len > 0:
      r.blocks.add textBlock(msg["content"].getStr)
    if msg.hasKey("tool_calls") and msg["tool_calls"].kind == JArray:
      for tc in msg["tool_calls"]:
        let argStr = tc{"function"}{"arguments"}.getStr
        var argNode = newJObject()
        try: argNode = parseJson(argStr) except CatchableError: discard
        r.blocks.add toolUseBlock(tc{"id"}.getStr,
                                   tc{"function"}{"name"}.getStr,
                                   argNode)
  if raw.hasKey("usage"):
    r.usage.inTok  = raw["usage"]{"prompt_tokens"}.getInt
    r.usage.outTok = raw["usage"]{"completion_tokens"}.getInt
  return r

# ---------------------------------------------------------------------------
# Streaming — convert OpenAI SSE deltas to our Delta type.

type
  GroqStreamJob* = object
    req*: GroqRequest
    ch*:  ptr Channel[Delta]
    cancelFlag*: ptr bool

proc send(ch: ptr Channel[Delta], d: Delta) = ch[].send(d)

# Track per-call-id tool accumulators. Groq/OpenAI streams emit tool_calls
# chunks indexed by their position in the array; we resolve call_ids lazily.
type
  GToolAcc = object
    callId: string
    name: string
    args: string

proc handleGroqSseData*(data: string, tools: var seq[GToolAcc],
                        ch: ptr Channel[Delta]) =
  if data == "[DONE]":
    return
  var j: JsonNode
  try: j = parseJson(data)
  except CatchableError:
    return
  if not j.hasKey("choices") or j["choices"].len == 0: return
  let ch0 = j["choices"][0]
  let delta = ch0{"delta"}
  if delta != nil:
    if delta.hasKey("content") and delta["content"].kind == JString:
      let t = delta["content"].getStr
      if t.len > 0:
        send(ch, Delta(kind: dkText, text: t))
    if delta.hasKey("tool_calls"):
      for tc in delta["tool_calls"]:
        let idx = tc{"index"}.getInt
        while tools.len <= idx: tools.add GToolAcc()
        var acc = tools[idx]
        if tc.hasKey("id") and tc["id"].kind == JString and
           tc["id"].getStr.len > 0:
          acc.callId = tc["id"].getStr
          acc.name = tc{"function"}{"name"}.getStr
          send(ch, Delta(kind: dkToolUseStart, callId: acc.callId,
                          toolName: acc.name))
        if tc.hasKey("function") and tc["function"].hasKey("name") and
           tc["function"]["name"].kind == JString and
           tc["function"]["name"].getStr.len > 0 and acc.name.len == 0:
          acc.name = tc["function"]["name"].getStr
          if acc.callId.len == 0:
            acc.callId = newCallId()
          send(ch, Delta(kind: dkToolUseStart, callId: acc.callId,
                          toolName: acc.name))
        if tc.hasKey("function") and tc["function"].hasKey("arguments"):
          let chunk = tc["function"]["arguments"].getStr
          acc.args.add chunk
          send(ch, Delta(kind: dkToolUseDelta, tdCallId: acc.callId,
                          chunk: chunk))
        tools[idx] = acc
  if ch0.hasKey("finish_reason") and ch0["finish_reason"].kind == JString:
    let fr = ch0["finish_reason"].getStr
    let mapped = case fr
                 of "stop":       "end_turn"
                 of "tool_calls": "tool_use"
                 of "length":     "max_tokens"
                 else:            fr
    send(ch, Delta(kind: dkStop, reason: mapped))
  if j.hasKey("x_groq") and j["x_groq"].hasKey("usage"):
    var u: Usage
    u.inTok  = j["x_groq"]["usage"]{"prompt_tokens"}.getInt
    u.outTok = j["x_groq"]["usage"]{"completion_tokens"}.getInt
    send(ch, Delta(kind: dkUsage, usage: u))

proc runStream*(job: GroqStreamJob) {.thread.} =
  try:
    let c = newHttpClient(timeout = 600_000)
    c.headers = headersOf()
    c.headers["accept"] = "text/event-stream"
    let resp = c.request(groqUrl, HttpPost, body = $buildBody(job.req, true))
    if resp.code.int != 200:
      let txt = try: resp.body except CatchableError: ""
      send(job.ch, Delta(kind: dkError,
                          message: "http " & $resp.code & " " & txt))
      send(job.ch, Delta(kind: dkStop, reason: "error"))
      return
    var dataBuf = ""
    var line = ""
    var tools: seq[GToolAcc] = @[]
    while not resp.bodyStream.atEnd:
      if job.cancelFlag != nil and job.cancelFlag[]:
        send(job.ch, Delta(kind: dkStop, reason: "canceled"))
        return
      if resp.bodyStream.readLine(line):
        if line.len > 0 and line[^1] == '\r': line.setLen(line.len - 1)
        if line.len == 0:
          if dataBuf.len > 0:
            handleGroqSseData(dataBuf, tools, job.ch)
            dataBuf.setLen(0)
        elif line.startsWith("data:"):
          var p = line[5 .. ^1]
          if p.len > 0 and p[0] == ' ': p = p[1..^1]
          dataBuf.add p
      else:
        break
    if dataBuf.len > 0:
      handleGroqSseData(dataBuf, tools, job.ch)
    send(job.ch, Delta(kind: dkStop, reason: "end_turn"))
  except CatchableError as e:
    send(job.ch, Delta(kind: dkError, message: e.msg))
    send(job.ch, Delta(kind: dkStop, reason: "error"))
