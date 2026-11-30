## `read_history(offset?, limit?, types?, role?, query?, expand_index?)` —
## windowed random-access into the session JSONL.
##
## Returns rendered summaries (~200 char preview per entry) or a single fully
## expanded entry when `expand_index` is set.

import std/[json, strutils, unicode]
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

proc preview(s: string): string =
  result = s.replace('\n', ' ')
  if result.runeLen > 200: result = result.runeSubStr(0, 200) & "…"

proc render(entries: seq[JsonNode], i: int): string =
  ## `[<index>] <ts> <type> <who>: <preview>` — `who` is agent/role for a
  ## message, agent/tool name for tool entries, from→to for delegations.
  let e = entries[i]
  let kind = e{"type"}.getStr
  var who, body: string
  case kind
  of "message":
    who = e{"agent"}.getStr & "/" & e{"role"}.getStr
    for b in e{"content"}:
      case b{"type"}.getStr
      of "text": body.add b{"text"}.getStr & " "
      of "tool_use": body.add "[" & b{"name"}.getStr & " call] "
      else: discard
  of "tool_use":
    who = e{"agent"}.getStr & "/" & e{"name"}.getStr
    body = (if e{"input"} != nil: $e["input"] else: "{}")
  of "tool_result":
    var name = "?"
    for j in countdown(i - 1, 0):
      if entries[j]{"type"}.getStr == "tool_use" and
         entries[j]{"call_id"}.getStr == e{"call_id"}.getStr:
        name = entries[j]{"name"}.getStr
        break
    who = e{"agent"}.getStr & "/" & name
    body = (if e{"is_error"}.getBool: "[error] " else: "") & e{"content"}.getStr
  of "delegate_start":
    who = e{"from"}.getStr & "→" & e{"to"}.getStr
    body = e{"brief"}.getStr
  of "delegate_end":
    who = e{"from"}.getStr & "→" & e{"to"}.getStr
    body = e{"summary"}.getStr
  of "session_start":
    who = e{"agent"}.getStr
    body = "model=" & e{"model"}.getStr & " cwd=" & e{"cwd"}.getStr
  else: discard
  "[" & $i & "] " & e{"ts"}.getStr & " " & kind & " " & who & ": " &
    preview(body.strip)

proc readHistoryTool*(input: JsonNode): ToolResult =
  ## `offset` is the entry index the scan starts at; `types` / `role` /
  ## `query` (case-insensitive, on the rendered line) filter from there;
  ## `limit` caps the lines returned. `expand_index` ignores the rest.
  let err = validateSchema(input, parseJson(schemaJson))
  if err.len > 0:
    return ToolResult(content: err, isError: true)
  if gHist.sessionPath.len == 0:
    return ToolResult(content: "history not initialized", isError: true)
  let entries = loadEntries(gHist.sessionPath)
  if input.hasKey("expand_index"):
    let i = input{"expand_index"}.getInt
    if i < 0 or i >= entries.len:
      return ToolResult(content: "index out of range: " & $i & " (entries 0.." &
                        $(entries.len - 1) & ")", isError: true)
    return ToolResult(content: $entries[i], summary: "1 entries")
  let offset = max(0, input{"offset"}.getInt(0))
  let limit  = input{"limit"}.getInt(20)
  var types: seq[string] = @[]
  if input{"types"} != nil:
    for t in input["types"]: types.add t.getStr
  let role = input{"role"}.getStr
  let query = input{"query"}.getStr.toLowerAscii
  var lines: seq[string] = @[]
  for i in offset ..< entries.len:
    if lines.len >= limit: break
    let e = entries[i]
    if types.len > 0 and e{"type"}.getStr notin types: continue
    if role.len > 0 and e{"role"}.getStr != role: continue
    let line = render(entries, i)
    if query.len > 0 and query notin line.toLowerAscii: continue
    lines.add line
  var buf = lines.join("\n")
  if lines.len == 0: buf = "(no matching entries)"
  buf &= "\n(" & $entries.len & " entries in session, indices 0.." &
         $(entries.len - 1) & ")"
  ToolResult(content: buf, summary: $lines.len & " entries")

proc spec*(): ToolSpec =
  ToolSpec(
    name: "read_history",
    description: "Read older session entries (paged summaries, or one fully expanded).",
    inputSchema: parseJson(schemaJson)
  )

proc buildManifest*(entries: seq[JsonNode], cutoff: int): string =
  ## The one-line manifest: `cutoff` is the first entry still in the request.
  let last = entries.len - 1
  if cutoff <= 0: "History: entries 0.." & $last & " are all in context."
  else: "History: entries 0.." & $(cutoff - 1) &
        " are not in context; call read_history to fetch them. Entries " &
        $cutoff & ".." & $last & " follow."
