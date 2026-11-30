## Core types shared across the tinyagent codebase.
##
## Nim-flavoured sum types (variant objects) for content blocks, events,
## tool results, and agent identity. Keep this module dependency-light —
## only stdlib — so every other module can import it without cycles.

import std/[json, times, strutils, os, random]

type
  AgentKind* = enum
    akExplorer = "explorer"
    akPlanner  = "planner"
    akCoder    = "coder"

  BlockKind* = enum
    bkText, bkToolUse, bkToolResult, bkThinking

  ContentBlock* = object
    case kind*: BlockKind
    of bkText:
      text*: string
    of bkToolUse:
      callId*: string
      toolName*: string
      input*: JsonNode
    of bkToolResult:
      resCallId*: string
      isError*: bool
      content*: string
    of bkThinking:
      thought*: string

  ToolResult* = object
    content*: string
    isError*: bool
    truncated*: bool
    originalBytes*: int

  Usage* = object
    inTok*:     int
    outTok*:    int
    cacheRead*: int

proc parseAgentKind*(s: string): AgentKind =
  case s.toLowerAscii
  of "explorer": akExplorer
  of "planner":  akPlanner
  of "coder":    akCoder
  else:          raise newException(ValueError, "unknown agent: " & s)

# (We rely on the compiler-generated `$` for AgentKind — the enum members
# are declared with string values like `akCoder = "coder"`, so `$akCoder`
# produces "coder" automatically.)

# ---------------------------------------------------------------------------
# ULID-ish identifier (Crockford base32, time + random). 26 chars.

const crockford = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"
var ulidRng: Rand = initRand(cast[int64](epochTime() * 1e6))

proc newUlid*(): string =
  ## 26-char Crockford base32 identifier. Timestamp ms || 80 random bits.
  var ts = int64(epochTime() * 1000)
  var tsPart = newString(10)
  for i in countdown(9, 0):
    tsPart[i] = crockford[int(ts and 0x1F)]
    ts = ts shr 5
  var randPart = newString(16)
  for i in 0 ..< 16:
    randPart[i] = crockford[ulidRng.rand(31)]
  result = tsPart & randPart

proc newCallId*(): string =
  ## Anthropic-shaped tool call id, used when we synthesize one.
  "toolu_" & newUlid()

proc nowIso*(): string =
  ## RFC3339 UTC with millisecond precision (Anthropic-friendly).
  let t = now().utc
  t.format("yyyy-MM-dd'T'HH:mm:ss'.'fff'Z'")

# ---------------------------------------------------------------------------
# Convenience builders.

proc textBlock*(s: string): ContentBlock =
  ContentBlock(kind: bkText, text: s)

proc toolUseBlock*(callId, name: string, input: JsonNode): ContentBlock =
  ContentBlock(kind: bkToolUse, callId: callId, toolName: name, input: input)

proc toolResultBlock*(callId: string, content: string, isError = false): ContentBlock =
  ContentBlock(kind: bkToolResult, resCallId: callId, isError: isError, content: content)

# Truncation helper used by bash and other large-output tools.
const maxToolBytes* = 100_000
const maxToolLines* = 2_000

proc truncateOutput*(s: string): (string, bool, int) =
  ## Returns (body, truncated, original_bytes). Truncates at 100 KB / 2000 lines.
  let original = s.len
  if original <= maxToolBytes:
    var nl = 0
    for c in s:
      if c == '\n': inc nl
    if nl <= maxToolLines:
      return (s, false, original)
  var out2 = newStringOfCap(min(maxToolBytes, s.len))
  var lines = 0
  for i in 0 ..< s.len:
    if out2.len >= maxToolBytes: break
    if s[i] == '\n':
      inc lines
      if lines > maxToolLines: break
    out2.add s[i]
  out2.add "\n\n[... truncated; original_bytes=" & $original & " ...]"
  return (out2, true, original)

# ---------------------------------------------------------------------------
# JSON <-> ContentBlock encoding matching Anthropic's on-the-wire and our JSONL.

proc toJson*(b: ContentBlock): JsonNode =
  case b.kind
  of bkText:
    result = %*{"type":"text","text": b.text}
  of bkToolUse:
    result = %*{"type":"tool_use","id": b.callId,"name": b.toolName,"input": b.input}
  of bkToolResult:
    result = %*{
      "type":"tool_result",
      "tool_use_id": b.resCallId,
      "content": b.content,
      "is_error": b.isError }
  of bkThinking:
    result = %*{"type":"thinking","thinking": b.thought}

proc toJsonArr*(bs: seq[ContentBlock]): JsonNode =
  result = newJArray()
  for b in bs: result.add toJson(b)

proc blockFromJson*(n: JsonNode): ContentBlock =
  case n{"type"}.getStr
  of "text":
    ContentBlock(kind: bkText, text: n{"text"}.getStr)
  of "tool_use":
    ContentBlock(kind: bkToolUse,
                 callId: n{"id"}.getStr,
                 toolName: n{"name"}.getStr,
                 input: (if n.hasKey("input"): n["input"] else: newJObject()))
  of "tool_result":
    ContentBlock(kind: bkToolResult,
                 resCallId: n{"tool_use_id"}.getStr,
                 isError: n{"is_error"}.getBool(false),
                 content: (if n{"content"}.kind == JString: n{"content"}.getStr else: $n{"content"}))
  of "thinking":
    ContentBlock(kind: bkThinking, thought: n{"thinking"}.getStr)
  else:
    ContentBlock(kind: bkText, text: $n)

# ---------------------------------------------------------------------------
# Small path helper shared by tui + config code paths.

proc homeShorten*(path: string): string =
  let h = getEnv("HOME")
  if h.len > 0 and path.startsWith(h):
    "~" & path[h.len .. ^1]
  else:
    path

proc tinyagentDir*(): string =
  result = getEnv("HOME") / ".tinyagent"
  if not dirExists(result):
    createDir(result)
  let sessions = result / "sessions"
  if not dirExists(sessions): createDir(sessions)

proc sessionsDir*(): string =
  result = tinyagentDir() / "sessions"
