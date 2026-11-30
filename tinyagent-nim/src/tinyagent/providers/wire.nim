## What both wire formats share: the provider enum, the request the agent
## loop hands over, the Delta stream it gets back, and the SSE line reader.
##
## Requests carry the session's provider-neutral (Anthropic-shaped) messages
## and tool schemas; each wire module converts them on the way out.

import std/[json, os, strutils, streams]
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

iterator sseData*(s: Stream, cancel: ptr bool): string =
  ## Yields each event's joined `data:` payload. `event:`/comment lines are
  ## ignored: both formats repeat the event type inside the JSON.
  var buf = ""
  var line = ""
  while not s.atEnd and not (cancel != nil and cancel[]):
    if not s.readLine(line): break
    if line.len > 0 and line[^1] == '\r': line.setLen(line.len - 1)
    if line.len == 0:
      if buf.len > 0:
        yield buf
        buf.setLen(0)
    elif line.startsWith("data:"):
      buf.add line[5 .. ^1].strip(trailing = false, chars = {' '})
  if buf.len > 0: yield buf
