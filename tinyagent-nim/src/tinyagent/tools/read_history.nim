## `read_history(offset?, limit?, types?, role?, query?, expand_index?)` —
## windowed random-access into the session JSONL.
##
## Returns rendered summaries (~200 char preview per entry) or a single fully
## expanded entry when `expand_index` is set.

import std/[json, strutils, tables]
import ../core
import ../session/log
import ./registry

type
  HistCtx* = object
    sessionPath*: string

var gHist*: HistCtx

proc setHistCtx*(c: HistCtx) = gHist = c

const schemaJson = """
{
  "type":"object",
  "properties":{
    "offset":       {"type":"integer"},
    "limit":        {"type":"integer"},
    "types":        {"type":"array","items":{"type":"string"}},
    "role":         {"type":"string"},
    "query":        {"type":"string"},
    "expand_index": {"type":"integer"}
  }
}
"""

proc previewOf(entry: JsonNode): string =
  case entry{"type"}.getStr
  of "message":
    var t = ""
    if entry.hasKey("content"):
      for b in entry["content"]:
        if b{"type"}.getStr == "text":
          t.add b{"text"}.getStr
          t.add " "
    if t.len > 200: t = t[0..<200] & "…"
    entry{"role"}.getStr & "(" & entry{"agent"}.getStr & "): " & t.strip
  of "tool_use":
    "tool_use " & entry{"name"}.getStr & "(" &
      ($(entry{"input"}))[0..<min(100, ($entry{"input"}).len)] & "…)"
  of "tool_result":
    let c = entry{"content"}.getStr
    "tool_result: " & (if c.len > 200: c[0..<200] & "…" else: c)
  of "delegate_start":
    "delegate " & entry{"from"}.getStr & "->" & entry{"to"}.getStr & ": " &
      entry{"brief"}.getStr
  of "delegate_end":
    "delegate_end: " & (block:
      let s = entry{"summary"}.getStr
      if s.len > 200: s[0..<200] & "…" else: s)
  of "session_start":
    "session_start agent=" & entry{"agent"}.getStr &
      " model=" & entry{"model"}.getStr
  else:
    $entry{"type"}.getStr

proc matchEntry(e: JsonNode, types: seq[string], role, query: string): bool =
  let t = e{"type"}.getStr
  if types.len > 0 and t notin types: return false
  if role.len > 0:
    if e{"role"}.getStr != role: return false
  if query.len > 0:
    let s = $e
    if not s.toLowerAscii.contains(query.toLowerAscii): return false
  true

proc readHistoryTool*(input: JsonNode): ToolResult =
  let err = validateSchema(input, parseJson(schemaJson))
  if err.len > 0:
    return ToolResult(content: err, isError: true)
  if gHist.sessionPath.len == 0:
    return ToolResult(content: "history not initialized", isError: true)
  let entries = loadEntries(gHist.sessionPath)
  # expand_index first
  if input.hasKey("expand_index"):
    let i = input{"expand_index"}.getInt
    if i < 0 or i >= entries.len:
      return ToolResult(content: "index out of range: " & $i, isError: true)
    return ToolResult(content: entries[i].pretty(2), isError: false)
  let offset = input{"offset"}.getInt(0)
  let limit  = input{"limit"}.getInt(20)
  var types: seq[string] = @[]
  if input.hasKey("types"):
    for t in input["types"]: types.add t.getStr
  let role = input{"role"}.getStr("")
  let query = input{"query"}.getStr("")
  var buf = ""
  var shown = 0
  var idx = 0
  for e in entries:
    if shown >= offset + limit: break
    if matchEntry(e, types, role, query):
      if shown >= offset:
        buf &= "[" & $idx & "] " & previewOf(e) & "\n"
      inc shown
    inc idx
  if buf.len == 0: buf = "(no matching entries)\n"
  buf &= "(" & $entries.len & " entries in session, indices 0.." & $(entries.len - 1) & ")"
  ToolResult(content: buf, isError: false)

proc spec*(): ToolSpec =
  ToolSpec(
    name: "read_history",
    description: "Read older session entries (paged summaries, or one fully expanded).",
    inputSchema: parseJson(schemaJson)
  )

proc buildManifest*(entries: seq[JsonNode], cutoff: int): string =
  ## Prompt-injectable summary of entries [0, cutoff) — the ones that fell
  ## out of the safe buffer. Empty string if nothing was evicted.
  if cutoff <= 0: return ""
  var counts = initTable[string, int]()
  for i in 0 ..< min(cutoff, entries.len):
    let t = entries[i]{"type"}.getStr
    counts[t] = counts.getOrDefault(t) + 1
  var parts: seq[string] = @[]
  for k, v in counts: parts.add $v & " " & k
  "# History manifest\n" &
    "Entries [0.." & $(cutoff - 1) & "] have scrolled out of the safe buffer.\n" &
    "Counts: " & parts.join(", ") & ".\n" &
    "Call `read_history` with {offset, limit, types?, role?, query?} or " &
    "{expand_index} to retrieve older content.\n"
