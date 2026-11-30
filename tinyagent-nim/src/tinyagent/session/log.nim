## Append-only JSONL session log + sibling meta.json.
##
## Entry shapes follow SPECIFICATION.md verbatim. This module owns file handles
## and exposes typed `append*` helpers plus `loadEntries`/`lastSessionId`
## for `--resume`.

import std/[json, os, strutils, times, algorithm, options]
import ../core
export options

type
  EntryKind* = enum
    ekSessionStart = "session_start"
    ekMessage      = "message"
    ekToolUse      = "tool_use"
    ekToolResult   = "tool_result"
    ekDelegateStart= "delegate_start"
    ekDelegateEnd  = "delegate_end"

  SessionLog* = ref object
    id*: string
    path*: string
    metaPath*: string
    tasksDir*: string
    f: File
    entryCount*: int
    pwd*: string
    gitBranch*: string
    lastAgent*: AgentKind
    lastModel*: string
    tokens*: Usage
    createdAt*: string

proc gitBranchOf*(dir: string): string =
  let head = dir / ".git" / "HEAD"
  if not fileExists(head): return ""
  try:
    let raw = readFile(head).strip
    if raw.startsWith("ref: refs/heads/"):
      return raw[("ref: refs/heads/").len .. ^1]
    if raw.len >= 7:
      return raw[0 ..< 7]
  except CatchableError: discard

proc writeMeta*(s: SessionLog) =
  let meta = %*{
    "id": s.id,
    "created_at": s.createdAt,
    "updated_at": nowIso(),
    "pwd": s.pwd,
    "git_branch": s.gitBranch,
    "last_agent": $s.lastAgent,
    "last_model": s.lastModel,
    "entry_count": s.entryCount,
    "tokens": {
      "in": s.tokens.inTok,
      "out": s.tokens.outTok,
      "cache_read": s.tokens.cacheRead
    }
  }
  writeFile(s.metaPath, meta.pretty(2))

proc writeLine(s: SessionLog, n: JsonNode) =
  s.f.write($n)
  s.f.write("\n")
  s.f.flushFile
  inc s.entryCount

proc appendSessionStart*(s: SessionLog, agent: AgentKind, model: string) =
  let n = %*{
    "type": $ekSessionStart,
    "id":   newUlid(),
    "ts":   nowIso(),
    "cwd":  s.pwd,
    "agent": $agent,
    "model": model
  }
  s.lastAgent = agent
  s.lastModel = model
  s.writeLine(n)

proc appendMessage*(s: SessionLog, role: string, agent: AgentKind,
                    blocks: seq[ContentBlock],
                    usage: Option[Usage] = none(Usage),
                    stopReason = "") =
  var n = %*{
    "type": $ekMessage,
    "id":   newUlid(),
    "ts":   nowIso(),
    "role": role,
    "agent": $agent,
    "content": toJsonArr(blocks)
  }
  if usage.isSome:
    let u = usage.get
    n["usage"] = %*{"in": u.inTok, "out": u.outTok, "cache_read": u.cacheRead}
    s.tokens.inTok     += u.inTok
    s.tokens.outTok    += u.outTok
    s.tokens.cacheRead += u.cacheRead
  if stopReason.len > 0:
    n["stop_reason"] = %stopReason
  s.lastAgent = agent
  s.writeLine(n)

proc appendToolUse*(s: SessionLog, callId, name: string, input: JsonNode,
                    agent: AgentKind) =
  let n = %*{
    "type":    $ekToolUse,
    "id":      newUlid(),
    "ts":      nowIso(),
    "call_id": callId,
    "name":    name,
    "agent":   $agent,
    "input":   input
  }
  s.writeLine(n)

proc appendToolResult*(s: SessionLog, callId: string, res: ToolResult,
                       agent: AgentKind) =
  let n = %*{
    "type":         $ekToolResult,
    "id":           newUlid(),
    "ts":           nowIso(),
    "call_id":      callId,
    "agent":        $agent,
    "is_error":     res.isError,
    "content":      res.content,
    "truncated":    res.truncated,
    "original_bytes": res.originalBytes
  }
  s.writeLine(n)

proc appendDelegateStart*(s: SessionLog, fromA, toA: AgentKind, brief: string,
                          parentCallId = "") =
  var n = %*{
    "type": $ekDelegateStart,
    "id":   newUlid(),
    "ts":   nowIso(),
    "from": $fromA,
    "to":   $toA,
    "brief": brief
  }
  if parentCallId.len > 0:
    n["parent_call_id"] = %parentCallId
  s.writeLine(n)

proc appendDelegateEnd*(s: SessionLog, parentCallId, summary: string) =
  let n = %*{
    "type": $ekDelegateEnd,
    "id":   newUlid(),
    "ts":   nowIso(),
    "parent_call_id": parentCallId,
    "summary": summary
  }
  s.writeLine(n)

proc openSession*(id: string, pwd: string): SessionLog =
  let dir = sessionsDir()
  let logPath = dir / (id & ".jsonl")
  let metaPath = dir / (id & ".meta.json")
  let tasksDir = dir / id
  if not dirExists(tasksDir): createDir(tasksDir)
  let isNew = not fileExists(logPath)
  let f = open(logPath, if isNew: fmWrite else: fmAppend)
  var s = SessionLog(
    id: id,
    path: logPath,
    metaPath: metaPath,
    tasksDir: tasksDir,
    f: f,
    entryCount: 0,
    pwd: pwd,
    gitBranch: gitBranchOf(pwd),
    lastAgent: akCoder,
    lastModel: "",
    tokens: Usage(),
    createdAt: nowIso()
  )
  # If resuming, recover entry count + tokens from meta if available.
  if not isNew and fileExists(metaPath):
    try:
      let m = parseJson(readFile(metaPath))
      if m.hasKey("created_at"): s.createdAt = m["created_at"].getStr
      if m.hasKey("entry_count"): s.entryCount = m["entry_count"].getInt
      if m.hasKey("tokens"):
        s.tokens.inTok     = m["tokens"]{"in"}.getInt
        s.tokens.outTok    = m["tokens"]{"out"}.getInt
        s.tokens.cacheRead = m["tokens"]{"cache_read"}.getInt
      if m.hasKey("last_agent"):
        try: s.lastAgent = parseAgentKind(m["last_agent"].getStr) except: discard
      if m.hasKey("last_model"): s.lastModel = m["last_model"].getStr
    except CatchableError: discard
  return s

proc close*(s: SessionLog) =
  if s.f != nil:
    s.f.close
    s.f = nil
    writeMeta(s)

# ---------------------------------------------------------------------------
# Reading back (for --resume + read_history).

proc loadEntries*(logPath: string): seq[JsonNode] =
  result = @[]
  if not fileExists(logPath): return
  for line in lines(logPath):
    let ls = line.strip
    if ls.len == 0: continue
    try: result.add parseJson(ls) except CatchableError: discard

proc lastSessionId*(): string =
  var candidates: seq[tuple[id: string, t: Time]] = @[]
  let dir = sessionsDir()
  for kind, p in walkDir(dir):
    if kind == pcFile and p.endsWith(".jsonl"):
      let id = splitFile(p).name
      candidates.add((id, getLastModificationTime(p)))
  if candidates.len == 0: return ""
  candidates.sort(proc(a, b: auto): int =
    cmp(a.t, b.t), order = SortOrder.Descending)
  return candidates[0].id

