## `task_*` tools + per-session task file.
##
## Tasks live at `~/.tinyagent/sessions/<ulid>/tasks-<uuid>.json`. Creating a
## new task list moves the previous one to `<ulid>/archive/`.
## Only one active task file per session; the agent loop reads `.active` to
## know which file is current.

import std/[json, os, strutils]
import ../core
import ./registry

type
  TaskCtx* = object
    tasksDir*: string
    sessionId*: string

var gCtx*: TaskCtx

proc setTaskCtx*(c: TaskCtx) = gCtx = c

proc activePath(): string = gCtx.tasksDir / ".active"

proc currentTaskFile*(): string =
  ## Returns absolute path to the current tasks-*.json, or "" if none.
  if gCtx.tasksDir.len == 0 or not fileExists(activePath()): return ""
  let name = readFile(activePath()).strip
  if name.len == 0: return ""
  result = gCtx.tasksDir / name

proc loadActive*(): JsonNode =
  let p = currentTaskFile()
  if p.len == 0 or not fileExists(p): return newJNull()
  try: return parseJson(readFile(p))
  except CatchableError: return newJNull()

proc saveActive(n: JsonNode) =
  let p = currentTaskFile()
  if p.len == 0: return
  writePrivateFile(p, n.pretty(2))

proc renderActive*(): string =
  ## The active list as markdown (`- [x] t1 text`), or "" when there is none.
  let j = loadActive()
  if j.kind == JNull: return ""
  var buf = "# " & j{"title"}.getStr & "\n"
  if j{"items"} == nil: return buf
  for it in j["items"]:
    let mark = case it{"status"}.getStr
               of "done":        "[x]"
               of "in_progress": "[~]"
               of "skipped":     "[-]"
               else:             "[ ]"
    buf &= "- " & mark & " " & it{"id"}.getStr & " " & it{"text"}.getStr & "\n"
  buf

# ---------------------------------------------------------------------------
# Schemas + runners.

const createSchema = """
{
  "type":"object",
  "properties":{
    "title":{"type":"string"},
    "items":{"type":"array","items":{"type":"string"}}
  },
  "required":["title","items"]
}"""
const updateSchema = """
{
  "type":"object",
  "properties":{
    "id":{"type":"string"},
    "status":{"type":"string"},
    "text":{"type":"string"}
  },
  "required":["id"]
}"""
const listSchema = """{"type":"object","properties":{}}"""
const getActiveSchema = """{"type":"object","properties":{}}"""

proc taskCreate*(input: JsonNode): ToolResult =
  let err = validateSchema(input, parseJson(createSchema))
  if err.len > 0:
    return ToolResult(content: err, isError: true)
  if gCtx.tasksDir.len == 0:
    return ToolResult(content: "task ctx not initialized", isError: true)
  ensurePrivateDir(gCtx.tasksDir)
  # Archive the prior active task list.
  let prior = currentTaskFile()
  if prior.len > 0 and fileExists(prior):
    let archive = gCtx.tasksDir / "archive"
    ensurePrivateDir(archive)
    try: moveFile(prior, archive / prior.extractFilename) except OSError: discard
  let id = newUlid()
  let newName = "tasks-" & id & ".json"
  var items = newJArray()
  var idx = 1
  for t in input["items"]:
    items.add %*{"id":"t" & $idx, "status":"pending", "text": t.getStr}
    inc idx
  let doc = %*{
    "id": id,
    "session_id": gCtx.sessionId,
    "created_at": nowIso(),
    "updated_at": nowIso(),
    "title": input{"title"}.getStr,
    "items": items
  }
  writePrivateFile(gCtx.tasksDir / newName, doc.pretty(2))
  writePrivateFile(activePath(), newName)
  ToolResult(content: $(%*{"task_id": id, "items": items.len}), isError: false, summary: "ok")

proc taskUpdate*(input: JsonNode): ToolResult =
  let err = validateSchema(input, parseJson(updateSchema))
  if err.len > 0:
    return ToolResult(content: err, isError: true)
  let id = input{"id"}.getStr
  let doc = loadActive()
  if doc.kind == JNull:
    return ToolResult(content: "no active task list", isError: true)
  var found = false
  if doc.hasKey("items"):
    for it in doc["items"]:
      if it{"id"}.getStr == id:
        if input.hasKey("status"):
          it["status"] = input["status"]
        if input.hasKey("text"):
          it["text"] = input["text"]
        found = true
        break
  if not found:
    return ToolResult(content: "no such task id: " & id, isError: true)
  doc["updated_at"] = %nowIso()
  saveActive(doc)
  ToolResult(content: "ok", isError: false, summary: "ok")

proc taskList*(input: JsonNode): ToolResult =
  let md = renderActive()
  ToolResult(content: (if md.len == 0: "no active task list" else: md),
             summary: "ok")

proc taskGetActive*(input: JsonNode): ToolResult =
  ## The active task file's JSON verbatim, or `null`.
  let p = currentTaskFile()
  let raw = if p.len > 0 and fileExists(p): readFile(p) else: "null"
  ToolResult(content: raw, summary: "ok")

proc specCreate*(): ToolSpec =
  ToolSpec(name: "task_create",
           description: "Create a new task list (archives any prior active list).",
           inputSchema: parseJson(createSchema))

proc specUpdate*(): ToolSpec =
  ToolSpec(name: "task_update",
           description: "Update a task's status or text by id.",
           inputSchema: parseJson(updateSchema))

proc specList*(): ToolSpec =
  ToolSpec(name: "task_list",
           description: "Return the active task list as markdown.",
           inputSchema: parseJson(listSchema))

proc specGetActive*(): ToolSpec =
  ToolSpec(name: "task_get_active",
           description: "Return the active task list as raw JSON.",
           inputSchema: parseJson(getActiveSchema))
