module Tinyagent.Session.Log

open System
open System.IO
open System.Text
open System.Text.Json
open Tinyagent.Common
open Tinyagent.Providers.Json

// JSONL session log — one entry per line, append-only.
// We model entries as lightweight records. For provider interop we also
// keep raw JsonElement content blocks (so provider output is round-trippable).

type Role = UserRole | AssistantRole | SystemRole

let roleStr = function
    | UserRole -> "user"
    | AssistantRole -> "assistant"
    | SystemRole -> "system"

let roleFromStr (s: string) =
    match s with
    | "user" -> UserRole
    | "assistant" -> AssistantRole
    | "system" -> SystemRole
    | _ -> UserRole

type Usage = { InTok: int; OutTok: int; CacheRead: int }

// A raw content block with the provider's "type" field and any payload.
// For JSONL and provider messages we preserve the full block as JSON.
type ContentBlock = JsonElement

// Entry DU — mirrors SPEC.
type Entry =
    | SessionStart of id: string * ts: string * cwd: string * gitBranch: string option * agent: string * model: string
    | Message      of id: string * ts: string * role: Role * agent: string *
                      content: ContentBlock[] * usage: Usage option * stopReason: string option
    | ToolUse      of id: string * ts: string * callId: string * name: string * input: JsonElement * agent: string
    | ToolResult   of id: string * ts: string * callId: string * isError: bool * content: string *
                      truncated: bool * originalBytes: int * agent: string
    | DelegateStart of id: string * ts: string * fromA: string * toA: string * parentCallId: string * brief: string
    | DelegateEnd   of id: string * ts: string * fromA: string * toA: string * parentCallId: string * summary: string

let private writeEntryJson (w: Utf8JsonWriter) (e: Entry) =
    w.WriteStartObject()
    match e with
    | SessionStart (id, ts, cwd, gitBranch, agent, model) ->
        w.WriteString("type", "session_start")
        w.WriteString("id", id)
        w.WriteString("ts", ts)
        w.WriteString("cwd", cwd)
        match gitBranch with
        | Some b -> w.WriteString("git_branch", b)
        | None -> w.WriteNull "git_branch"
        w.WriteString("agent", agent)
        w.WriteString("model", model)
    | Message (id, ts, role, agent, content, usage, stopReason) ->
        w.WriteString("type", "message")
        w.WriteString("id", id)
        w.WriteString("ts", ts)
        w.WriteString("role", roleStr role)
        w.WriteString("agent", agent)
        w.WritePropertyName "content"
        w.WriteStartArray()
        for b in content do b.WriteTo w
        w.WriteEndArray()
        match usage with
        | Some u ->
            w.WritePropertyName "usage"
            w.WriteStartObject()
            w.WriteNumber("in", u.InTok)
            w.WriteNumber("out", u.OutTok)
            w.WriteNumber("cache_read", u.CacheRead)
            w.WriteEndObject()
        | None -> ()
        match stopReason with
        | Some r -> w.WriteString("stop_reason", r)
        | None -> ()
    | ToolUse (id, ts, callId, name, input, agent) ->
        w.WriteString("type", "tool_use")
        w.WriteString("id", id)
        w.WriteString("ts", ts)
        w.WriteString("agent", agent)
        w.WriteString("call_id", callId)
        w.WriteString("name", name)
        w.WritePropertyName "input"
        input.WriteTo w
    | ToolResult (id, ts, callId, isError, content, truncated, originalBytes, agent) ->
        w.WriteString("type", "tool_result")
        w.WriteString("id", id)
        w.WriteString("ts", ts)
        w.WriteString("agent", agent)
        w.WriteString("call_id", callId)
        w.WriteBoolean("is_error", isError)
        w.WriteString("content", content)
        w.WriteBoolean("truncated", truncated)
        w.WriteNumber("original_bytes", originalBytes)
    | DelegateStart (id, ts, fromA, toA, parentCallId, brief) ->
        w.WriteString("type", "delegate_start")
        w.WriteString("id", id)
        w.WriteString("ts", ts)
        w.WriteString("from", fromA)
        w.WriteString("to", toA)
        w.WriteString("parent_call_id", parentCallId)
        w.WriteString("brief", brief)
    | DelegateEnd (id, ts, fromA, toA, parentCallId, summary) ->
        w.WriteString("type", "delegate_end")
        w.WriteString("id", id)
        w.WriteString("ts", ts)
        w.WriteString("from", fromA)
        w.WriteString("to", toA)
        w.WriteString("parent_call_id", parentCallId)
        w.WriteString("summary", summary)
    w.WriteEndObject()

let entryToJsonLine (e: Entry) : string =
    use ms = new MemoryStream()
    (
        use w = new Utf8JsonWriter(ms)
        writeEntryJson w e
    )
    Encoding.UTF8.GetString(ms.ToArray())

// Parse a single JSONL line into an Entry. On failure, returns None.
let parseLine (line: string) : Entry option =
    try
        let doc = JsonDocument.Parse line
        let r = doc.RootElement
        let t = getString r "type" |> Option.defaultValue ""
        let id = getString r "id" |> Option.defaultValue ""
        let ts = getString r "ts" |> Option.defaultValue ""
        match t with
        | "session_start" ->
            Some (SessionStart(id, ts,
                getString r "cwd" |> Option.defaultValue "",
                getString r "git_branch",
                getString r "agent" |> Option.defaultValue "coder",
                getString r "model" |> Option.defaultValue ""))
        | "message" ->
            let role = roleFromStr (getString r "role" |> Option.defaultValue "user")
            let agent = getString r "agent" |> Option.defaultValue ""
            let content =
                match tryGet r "content" with
                | Some v when v.ValueKind = JsonValueKind.Array ->
                    [| for x in v.EnumerateArray() -> x.Clone() |]
                | _ -> [||]
            let usage =
                match tryGet r "usage" with
                | Some u ->
                    Some {
                        InTok = getInt u "in" |> Option.defaultValue 0
                        OutTok = getInt u "out" |> Option.defaultValue 0
                        CacheRead = getInt u "cache_read" |> Option.defaultValue 0
                    }
                | None -> None
            let stop = getString r "stop_reason"
            Some (Message(id, ts, role, agent, content, usage, stop))
        | "tool_use" ->
            let callId = getString r "call_id" |> Option.defaultValue ""
            let name = getString r "name" |> Option.defaultValue ""
            let input =
                match tryGet r "input" with
                | Some v -> v.Clone()
                | None -> jsonString "{}"
            let agent = getString r "agent" |> Option.defaultValue ""
            Some (ToolUse(id, ts, callId, name, input, agent))
        | "tool_result" ->
            Some (ToolResult(
                id, ts,
                getString r "call_id" |> Option.defaultValue "",
                getBool r "is_error" |> Option.defaultValue false,
                getString r "content" |> Option.defaultValue "",
                getBool r "truncated" |> Option.defaultValue false,
                getInt r "original_bytes" |> Option.defaultValue 0,
                getString r "agent" |> Option.defaultValue ""))
        | "delegate_start" ->
            Some (DelegateStart(id, ts,
                getString r "from" |> Option.defaultValue "",
                getString r "to" |> Option.defaultValue "",
                getString r "parent_call_id" |> Option.defaultValue "",
                getString r "brief" |> Option.defaultValue ""))
        | "delegate_end" ->
            Some (DelegateEnd(id, ts,
                getString r "from" |> Option.defaultValue "",
                getString r "to" |> Option.defaultValue "",
                getString r "parent_call_id" |> Option.defaultValue "",
                getString r "summary" |> Option.defaultValue ""))
        | _ -> None
    with _ -> None

// A writer that keeps the file open for append. Flushes after each line.
type Writer(path: string) =
    do Paths.ensureSessionsDir ()
    // Session files hold tool output: 0600.
    let stream =
        let opts = FileStreamOptions(Mode = FileMode.Append, Access = FileAccess.Write, Share = FileShare.Read)
        if not (OperatingSystem.IsWindows()) then opts.UnixCreateMode <- Nullable Paths.ownerReadWrite
        new FileStream(path, opts)
    let text = new StreamWriter(stream, UTF8Encoding(false))
    do text.AutoFlush <- true
    member _.Path = path
    member _.Append (e: Entry) =
        text.Write (entryToJsonLine e)
        text.Write '\n'
    interface IDisposable with
        member _.Dispose() =
            text.Flush()
            text.Dispose()
            stream.Dispose()

let readAll (path: string) : Entry[] =
    if not (File.Exists path) then [||]
    else
        File.ReadLines path
        |> Seq.choose parseLine
        |> Seq.toArray

let findLastSessionId () : string option =
    if not (Directory.Exists Paths.sessionsDir) then None
    else
        Directory.EnumerateFiles(Paths.sessionsDir, "*.jsonl")
        |> Seq.map (fun p -> Path.GetFileNameWithoutExtension p, File.GetLastWriteTimeUtc p)
        |> Seq.sortByDescending snd
        |> Seq.tryHead
        |> Option.map fst
