module Tinyagent.Tools.ReadHistory

open System
open System.IO
open System.Text
open System.Text.Json
open Tinyagent.Tools.Types
open Tinyagent.Providers.Json
open Tinyagent.Session
open Tinyagent.Common

// read_history: ~200-char summaries of session entries by log index, or one
// entry's full JSON when expand_index is set.

let schema =
    schemaRaw """{
      "type": "object",
      "properties": {
        "offset":       { "type": "integer", "description": "Entry index (0-based JSONL line) to start scanning at (default 0)." },
        "limit":        { "type": "integer", "description": "Max results (default 20)." },
        "types":        { "type": "array", "items": {"type":"string"}, "description": "Filter by entry type(s)." },
        "role":         { "type": "string", "description": "Filter message entries by role." },
        "query":        { "type": "string", "description": "Case-insensitive substring filter." },
        "expand_index": { "type": "integer", "description": "If set, return the full JSON of the entry at this index; other arguments are ignored." }
      }
    }"""

let private entryType = function
    | Log.SessionStart _ -> "session_start"
    | Log.Message _ -> "message"
    | Log.ToolUse _ -> "tool_use"
    | Log.ToolResult _ -> "tool_result"
    | Log.DelegateStart _ -> "delegate_start"
    | Log.DelegateEnd _ -> "delegate_end"

let private entryRole = function
    | Log.Message (_, _, role, _, _, _, _) -> Some (Log.roleStr role)
    | _ -> None

let private entryTs = function
    | Log.SessionStart (_, ts, _, _, _, _) | Log.Message (_, ts, _, _, _, _, _)
    | Log.ToolUse (_, ts, _, _, _, _) | Log.ToolResult (_, ts, _, _, _, _, _, _)
    | Log.DelegateStart (_, ts, _, _, _, _) | Log.DelegateEnd (_, ts, _, _, _, _) -> ts

let private preview (s: string) =
    let s = s.Replace("\r\n", " ").Replace('\n', ' ').Replace('\r', ' ').Trim()
    if s.Length > 200 then s.Substring(0, 200) + "…" else s

// `[<index>] <ts> <type> <who>: <preview>`. `who` is agent/role for a message,
// agent/tool name for tool entries, from→to for delegations.
let private render (entries: Log.Entry[]) (i: int) : string =
    let e = entries.[i]
    let who, body =
        match e with
        | Log.SessionStart (_, _, cwd, _, agent, model) -> agent, sprintf "model=%s cwd=%s" model cwd
        | Log.Message (_, _, role, agent, content, _, _) ->
            let text =
                content
                |> Array.choose (fun b ->
                    match getString b "type" with
                    | Some "text" -> getString b "text"
                    | Some "tool_use" -> Some (sprintf "[%s call]" (getString b "name" |> Option.defaultValue "?"))
                    | _ -> None)
                |> String.concat " "
            sprintf "%s/%s" agent (Log.roleStr role), text
        | Log.ToolUse (_, _, _, name, input, agent) -> sprintf "%s/%s" agent name, elementToString input
        | Log.ToolResult (_, _, callId, isErr, content, _, _, agent) ->
            let name =
                entries.[.. i - 1]
                |> Array.tryPick (function Log.ToolUse (_, _, c, n, _, _) when c = callId -> Some n | _ -> None)
                |> Option.defaultValue "?"
            sprintf "%s/%s" agent name, (if isErr then "[error] " else "") + content
        | Log.DelegateStart (_, _, fromA, toA, _, brief) -> sprintf "%s→%s" fromA toA, brief
        | Log.DelegateEnd (_, _, fromA, toA, _, summary) -> sprintf "%s→%s" fromA toA, summary
    sprintf "[%d] %s %s %s: %s" i (entryTs e) (entryType e) who (preview body)

// `offset` is the entry index (0-based JSONL line) the scan starts at;
// `types` / `role` / `query` filter from there; `limit` caps the results.
// `expand_index` ignores the rest and returns that entry's full JSON.
let buildTool (sessionId: string) : Tool =
    {
        Name = "read_history"
        Description = "Read older session entries by index: one summary line per entry, or one entry's full JSON with expand_index."
        InputSchema = schema
        Run = fun input _io ->
            let entries = Log.readAll (Paths.sessionJsonl sessionId)
            match getInt input "expand_index" with
            | Some idx ->
                if idx < 0 || idx >= entries.Length then
                    fail (sprintf "read_history: expand_index %d out of range (entries 0..%d)" idx (entries.Length - 1))
                else ok (Log.entryToJsonLine entries.[idx])
            | None ->
                let offset = getInt input "offset" |> Option.defaultValue 0 |> max 0
                let limit  = getInt input "limit"  |> Option.defaultValue 20 |> max 0
                let types =
                    getArray input "types"
                    |> Array.choose (fun v -> if v.ValueKind = JsonValueKind.String then Some (v.GetString()) else None)
                    |> Set.ofArray
                let role = getString input "role"
                let query = getString input "query" |> Option.map (fun q -> q.ToLowerInvariant())
                let lines =
                    seq { offset .. entries.Length - 1 }
                    |> Seq.filter (fun i ->
                        let e = entries.[i]
                        (Set.isEmpty types || types.Contains (entryType e))
                        && (role |> Option.forall (fun r -> entryRole e = Some r)))
                    |> Seq.map (render entries)
                    |> Seq.filter (fun line -> query |> Option.forall (fun q -> line.ToLowerInvariant().Contains q))
                    |> Seq.truncate limit
                    |> Array.ofSeq
                let body = if lines.Length = 0 then "(no matching entries)" else String.concat "\n" lines
                ok (sprintf "%s\n(%d entries in session, indices 0..%d)" body entries.Length (entries.Length - 1))
    }
