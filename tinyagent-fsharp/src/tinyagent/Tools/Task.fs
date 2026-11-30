module Tinyagent.Tools.Task

open System
open System.IO
open System.Text
open System.Text.Json
open Tinyagent.Common
open Tinyagent.Tools.Types
open Tinyagent.Providers.Json

// task_create / task_update / task_list / task_get_active
// Stored at sessions/<ulid>/tasks-<uuid>.json
// Only one "active" file per session; creating a new one archives the old.

type Item = { Id: string; Status: string; Text: string }
type TaskList = {
    Id: string
    SessionId: string
    CreatedAt: string
    UpdatedAt: string
    Title: string
    Items: Item[]
}

let validStatuses = set [ "pending"; "in_progress"; "done"; "skipped" ]

let private taskToJson (t: TaskList) : string =
    use ms = new MemoryStream()
    (
        let opts = JsonWriterOptions(Indented = true)
        use w = new Utf8JsonWriter(ms, opts)
        w.WriteStartObject()
        w.WriteString("id", t.Id)
        w.WriteString("session_id", t.SessionId)
        w.WriteString("created_at", t.CreatedAt)
        w.WriteString("updated_at", t.UpdatedAt)
        w.WriteString("title", t.Title)
        w.WritePropertyName "items"
        w.WriteStartArray()
        for it in t.Items do
            w.WriteStartObject()
            w.WriteString("id", it.Id)
            w.WriteString("status", it.Status)
            w.WriteString("text", it.Text)
            w.WriteEndObject()
        w.WriteEndArray()
        w.WriteEndObject()
    )
    Encoding.UTF8.GetString(ms.ToArray())

let private parseTask (json: string) : TaskList option =
    try
        let doc = JsonDocument.Parse json
        let r = doc.RootElement
        let items =
            match tryGet r "items" with
            | Some v when v.ValueKind = JsonValueKind.Array ->
                [| for x in v.EnumerateArray() ->
                      {
                        Id = getString x "id" |> Option.defaultValue ""
                        Status = getString x "status" |> Option.defaultValue "pending"
                        Text = getString x "text" |> Option.defaultValue ""
                      } |]
            | _ -> [||]
        Some {
            Id = getString r "id" |> Option.defaultValue ""
            SessionId = getString r "session_id" |> Option.defaultValue ""
            CreatedAt = getString r "created_at" |> Option.defaultValue ""
            UpdatedAt = getString r "updated_at" |> Option.defaultValue ""
            Title = getString r "title" |> Option.defaultValue ""
            Items = items
        }
    with _ -> None

let private activeFilePath (sessionId: string) : string =
    let dir = Paths.sessionTasksDir sessionId
    if not (Directory.Exists dir) then ""
    else
        Directory.EnumerateFiles(dir, "tasks-*.json")
        |> Seq.sortByDescending File.GetLastWriteTimeUtc
        |> Seq.tryHead
        |> Option.defaultValue ""

let getActive (sessionId: string) : TaskList option =
    let path = activeFilePath sessionId
    if String.IsNullOrEmpty path then None
    else
        try parseTask (File.ReadAllText path) with _ -> None

let private archiveActive (sessionId: string) =
    let p = activeFilePath sessionId
    if not (String.IsNullOrEmpty p) then
        let archive = Paths.taskArchiveDir sessionId
        Paths.ensureOwnerDir archive
        let dest = Path.Combine(archive, Path.GetFileName p)
        try File.Move(p, dest, overwrite = true) with _ -> ()

let private renderActive (t: TaskList) : string =
    let statusGlyph = function
        | "done" -> "x"
        | "in_progress" -> "~"
        | "skipped" -> "-"
        | _ -> " "
    // `- [x] t1 text` per item (SPEC → Tool semantics).
    t.Items
    |> Array.map (fun it -> sprintf "- [%s] %s %s" (statusGlyph it.Status) it.Id it.Text)
    |> String.concat "\n"

let renderActiveForPrompt (sessionId: string) : string =
    match getActive sessionId with
    | None -> "none"
    | Some t -> sprintf "%s\n%s" t.Title (renderActive t)

// ---- tool: task_create ----
let createSchema =
    schemaRaw """{
      "type": "object",
      "properties": {
        "title": { "type": "string" },
        "items": {
          "type": "array",
          "items": { "type": "string" },
          "description": "Task item texts (statuses default to pending)."
        }
      },
      "required": ["title", "items"]
    }"""

let createTool (sessionId: string) : Tool =
    {
        Name = "task_create"
        Description = "Create a new task list. Archives any prior active list for this session."
        InputSchema = createSchema
        Run = fun input _io ->
            match getString input "title" with
            | None -> fail "task_create: missing 'title'"
            | Some title ->
                let items =
                    getArray input "items"
                    |> Array.mapi (fun i v ->
                        let text = if v.ValueKind = JsonValueKind.String then v.GetString() else elementToString v
                        { Id = sprintf "t%d" (i + 1); Status = "pending"; Text = text })
                archiveActive sessionId
                let id = Guid.NewGuid().ToString("N").Substring(0, 12)
                let now = Time.nowIso()
                let t = {
                    Id = id
                    SessionId = sessionId
                    CreatedAt = now
                    UpdatedAt = now
                    Title = title
                    Items = items
                }
                Paths.ensureSessionsDir ()
                Paths.ensureOwnerDir (Paths.sessionTasksDir sessionId)
                Paths.writeOwnerFile (Paths.taskFile sessionId id) (taskToJson t)
                ok (renderActive t)
    }

// ---- tool: task_update ----
let updateSchema =
    schemaRaw """{
      "type": "object",
      "properties": {
        "id":     { "type": "string", "description": "Item id (e.g. 't1')." },
        "status": { "type": "string", "description": "pending | in_progress | done | skipped" },
        "text":   { "type": "string", "description": "Replace item text." }
      },
      "required": ["id"]
    }"""

let updateTool (sessionId: string) : Tool =
    {
        Name = "task_update"
        Description = "Update a task item's status and/or text."
        InputSchema = updateSchema
        Run = fun input _io ->
            match getString input "id" with
            | None -> fail "task_update: missing 'id'"
            | Some id ->
                match getActive sessionId with
                | None -> fail "task_update: no active task list"
                | Some t ->
                    let status = getString input "status"
                    let text = getString input "text"
                    match status with
                    | Some s when not (validStatuses.Contains s) ->
                        fail (sprintf "task_update: bad status '%s'" s)
                    | _ ->
                    let items =
                        t.Items
                        |> Array.map (fun it ->
                            if it.Id = id then
                                { it with
                                    Status = defaultArg status it.Status
                                    Text   = defaultArg text   it.Text }
                            else it)
                    if not (items |> Array.exists (fun it -> it.Id = id)) then
                        fail (sprintf "task_update: no such item '%s'" id)
                    else
                        let t' = { t with Items = items; UpdatedAt = Time.nowIso() }
                        Paths.writeOwnerFile (Paths.taskFile sessionId t.Id) (taskToJson t')
                        ok (renderActive t')
    }

// ---- tool: task_list ----
let listSchema = schemaRaw """{"type":"object","properties":{}}"""

let listTool (sessionId: string) : Tool =
    {
        Name = "task_list"
        Description = "Return the active task list as markdown, or 'no active task list'."
        InputSchema = listSchema
        Run = fun _input _io ->
            match getActive sessionId with
            | None -> ok "no active task list"
            | Some t -> ok (renderActive t)
    }

// ---- tool: task_get_active ----
let getActiveSchema = schemaRaw """{"type":"object","properties":{}}"""

let getActiveTool (sessionId: string) : Tool =
    {
        Name = "task_get_active"
        Description = "Return the active task list as a structured JSON object."
        InputSchema = getActiveSchema
        Run = fun _input _io ->
            match activeFilePath sessionId with
            | "" -> ok "null"
            | path -> ok (File.ReadAllText path)
    }
