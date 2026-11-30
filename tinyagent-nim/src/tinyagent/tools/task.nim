## `task_*` tools + per-session task file.
##
## Tasks live at `~/.tinyagent/sessions/<ulid>/tasks-<uuid>.json`. Creating a
## new task list archives the previous one to `tasks-<uuid>.archive.json`.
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
  writeFile(p, n.pretty(2))

proc renderActive*(): string =
  ## Markdown list of current tasks for prompt injection.
  let j = loadActive()
  if j.kind == JNull: return "none"
  var buf = "# " & j{"title"}.getStr & "\n"
  if j.hasKey("items"):
    for it in j["items"]:
      let mark = case it{"status"}.getStr
                 of "done":        "[x]"
                 of "in_progress": "[>]"
                 of "skipped":     "[-]"
                 else:             "[ ]"
      buf &= mark & " " & it{"text"}.getStr & "\n"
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
  createDir(gCtx.tasksDir)
  # Archive prior active task list.
  let prior = currentTaskFile()
  if prior.len > 0 and fileExists(prior):
    let archived = prior.replace(".json", ".archive.json")
    try: moveFile(prior, archived) except OSError: discard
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
  writeFile(gCtx.tasksDir / newName, doc.pretty(2))
  writeFile(activePath(), newName)
  ToolResult(content: $(%*{"task_id": id, "items": items.len}), isError: false)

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
  ToolResult(content: "ok", isError: false)

proc taskList*(input: JsonNode): ToolResult =
  let doc = loadActive()
  if doc.kind == JNull:
    return ToolResult(content: "(no active task list)", isError: false)
  ToolResult(content: renderActive(), isError: false)

proc taskGetActive*(input: JsonNode): ToolResult =
  let doc = loadActive()
  if doc.kind == JNull:
    return ToolResult(content: "(no active task list)", isError: false)
  ToolResult(content: $doc, isError: false)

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
