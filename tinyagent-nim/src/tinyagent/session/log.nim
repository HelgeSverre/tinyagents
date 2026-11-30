## Append-only JSONL session log.
##
## Entry shapes follow SPECIFICATION.md verbatim. This module owns the file
## handle and exposes typed `append*` helpers plus `loadEntries`/
## `lastSessionId` for `--resume`. There is no sidecar metadata: `cwd` comes
## from the `session_start` line, everything else is derived by scanning.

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
    tasksDir*: string
    f: File               ## nil until the first entry: the file is lazy
    pendingStart: JsonNode ## `session_start`, written with the first entry
    pwd*: string
    gitBranch*: string    ## "" outside a git repository

proc gitBranchOf*(dir: string): string =
  ## Branch from the nearest `.git` (directory, or worktree file with
  ## `gitdir:`), walking up; a short sha when detached; "" outside git.
  var d = absolutePath(dir)
  while true:
    let dotGit = d / ".git"
    var gitDir = ""
    if dirExists(dotGit): gitDir = dotGit
    elif fileExists(dotGit):
      try:
        let raw = readFile(dotGit).strip
        if raw.startsWith("gitdir:"):
          gitDir = raw["gitdir:".len .. ^1].strip
          if not gitDir.isAbsolute: gitDir = d / gitDir
      except CatchableError: discard
    if gitDir.len > 0:
      try:
        let raw = readFile(gitDir / "HEAD").strip
        if raw.startsWith("ref: refs/heads/"):
          return raw["ref: refs/heads/".len .. ^1]
        if raw.len >= 7: return raw[0 ..< 7]
      except CatchableError: discard
      return ""
    let parent = d.parentDir
    if parent.len == 0 or parent == d: return ""
    d = parent

proc writeLine(s: SessionLog, n: JsonNode) =
  if s.f == nil:
    let fresh = not fileExists(s.path)
    s.f = open(s.path, fmAppend)
    if fresh: setFilePermissions(s.path, {fpUserRead, fpUserWrite})
    if s.pendingStart != nil:
      s.f.write($s.pendingStart & "\n")
      s.pendingStart = nil
  s.f.write($n & "\n")
  s.f.flushFile

proc appendSessionStart*(s: SessionLog, agent: AgentKind, model: string) =
  ## Queued, not written: a session that never logs an entry (missing key,
  ## `/exit` straight away) leaves no file behind.
  s.pendingStart = %*{
    "type": $ekSessionStart,
    "id":   newUlid(),
    "ts":   nowIso(),
    "cwd":  s.pwd,
    "git_branch": (if s.gitBranch.len == 0: newJNull() else: %s.gitBranch),
    "agent": $agent,
    "model": model
  }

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
  if stopReason.len > 0:
    n["stop_reason"] = %stopReason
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

proc appendDelegateStart*(s: SessionLog, fromA, toA: AgentKind,
                          parentCallId, brief: string) =
  s.writeLine %*{
    "type": $ekDelegateStart,
    "id":   newUlid(),
    "ts":   nowIso(),
    "from": $fromA,
    "to":   $toA,
    "parent_call_id": parentCallId,
    "brief": brief
  }

proc appendDelegateEnd*(s: SessionLog, fromA, toA: AgentKind,
                        parentCallId, summary: string) =
  s.writeLine %*{
    "type": $ekDelegateEnd,
    "id":   newUlid(),
    "ts":   nowIso(),
    "from": $fromA,
    "to":   $toA,
    "parent_call_id": parentCallId,
    "summary": summary
  }

proc openSession*(id, pwd: string): SessionLog =
  ## A handle on `sessions/<id>.jsonl`; the file is opened (created mode
  ## 0600, or appended to) on the first entry. The task directory is created
  ## lazily by the task tools.
  let dir = sessionsDir()
  SessionLog(id: id, path: dir / (id & ".jsonl"), tasksDir: dir / id,
             pwd: pwd, gitBranch: gitBranchOf(pwd))

proc close*(s: SessionLog) =
  if s.f != nil:
    s.f.close
    s.f = nil

proc sessionPath*(id: string): string = sessionsDir() / (id & ".jsonl")

proc sessionStart*(logPath: string): JsonNode =
  ## The `session_start` line (the first line of the file), or an empty object.
  result = newJObject()
  for line in lines(logPath):
    try: result = parseJson(line)
    except CatchableError: discard
    break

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

