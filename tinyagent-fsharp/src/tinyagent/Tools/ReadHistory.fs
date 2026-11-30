module Tinyagent.Tools.ReadHistory

open System
open System.IO
open System.Text
open System.Text.Json
open Tinyagent.Tools.Types
open Tinyagent.Providers.Json
open Tinyagent.Session
open Tinyagent.Common

// read_history scans the session JSONL, applies filters, returns
// ~200-char previews per entry, or a single fully-expanded entry when
// expand_index is set.

let schema =
    schemaRaw """{
      "type": "object",
      "properties": {
        "offset":       { "type": "integer", "description": "Start index into filtered entries." },
        "limit":        { "type": "integer", "description": "Max results (default 20)." },
        "types":        { "type": "array", "items": {"type":"string"}, "description": "Filter by entry type(s)." },
        "role":         { "type": "string", "description": "Filter message entries by role." },
        "query":        { "type": "string", "description": "Case-insensitive substring filter." },
        "expand_index": { "type": "integer", "description": "If set, return the full JSON of that one entry (index into filtered result)." }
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

let private entryPreview (e: Log.Entry) : string =
    match e with
    | Log.SessionStart (_, _, cwd, _, agent, model) ->
        sprintf "session_start agent=%s model=%s cwd=%s" agent model cwd
    | Log.Message (_, _, role, agent, content, _, _) ->
        let text =
            content
            |> Array.choose (fun b ->
                match getString b "type" with
                | Some "text" -> getString b "text"
                | Some "tool_use" ->
                    let name = getString b "name" |> Option.defaultValue "?"
                    Some (sprintf "[tool_use %s]" name)
                | Some "tool_result" ->
                    getString b "content"
                | Some "thinking" -> getString b "thinking" |> Option.map (fun t -> "[thinking] " + t)
                | _ -> None)
            |> String.concat " "
        let t = if text.Length > 200 then text.Substring(0, 200) + "…" else text
        sprintf "message/%s [%s] %s" (Log.roleStr role) agent t
    | Log.ToolUse (_, _, callId, name, input, _) ->
        let iStr = elementToString input
        let iStr = if iStr.Length > 120 then iStr.Substring(0, 120) + "…" else iStr
        sprintf "tool_use %s(%s) call=%s" name iStr callId
    | Log.ToolResult (_, _, callId, isErr, content, _, _, _) ->
        let c = if content.Length > 200 then content.Substring(0, 200) + "…" else content
        sprintf "tool_result %s call=%s %s" (if isErr then "ERR" else "ok") callId c
    | Log.DelegateStart (_, _, fromA, toA, _, brief) ->
        sprintf "delegate_start %s→%s brief=%s" fromA toA brief
    | Log.DelegateEnd (_, _, _, _, pcid, summary) ->
        let s = if summary.Length > 200 then summary.Substring(0, 200) + "…" else summary
        sprintf "delegate_end parent=%s %s" pcid s

let private entryFullJson (e: Log.Entry) : string =
    Log.entryToJsonLine e

// Build manifest that goes into the system prompt.
// Describes how many older (evicted) entries exist, what types, and the index range.
type Manifest = {
    TotalEntries: int
    EvictedStart: int
    EvictedEnd: int       // exclusive
    TypeCounts: Map<string, int>
    AgentCounts: Map<string, int>
}

let buildManifest (entries: Log.Entry[]) (keptStartIdx: int) : Manifest =
    let evicted = entries |> Array.mapi (fun i e -> i, e) |> Array.filter (fun (i, _) -> i < keptStartIdx)
    let typeCounts =
        evicted
        |> Array.countBy (fun (_, e) -> entryType e)
        |> Map.ofArray
    let agentCounts =
        evicted
        |> Array.choose (fun (_, e) ->
            match e with
            | Log.Message (_, _, _, a, _, _, _) -> Some a
            | Log.ToolUse (_, _, _, _, _, a) -> Some a
            | Log.ToolResult (_, _, _, _, _, _, _, a) -> Some a
            | _ -> None)
        |> Array.countBy id
        |> Map.ofArray
    {
        TotalEntries = entries.Length
        EvictedStart = 0
        EvictedEnd = evicted.Length
        TypeCounts = typeCounts
        AgentCounts = agentCounts
    }

let manifestText (m: Manifest) : string =
    if m.EvictedEnd = 0 then "(no history yet evicted)"
    else
        let types =
            m.TypeCounts
            |> Map.toSeq
            |> Seq.map (fun (k, v) -> sprintf "%s=%d" k v)
            |> String.concat ", "
        let agents =
            m.AgentCounts
            |> Map.toSeq
            |> Seq.map (fun (k, v) -> sprintf "%s=%d" k v)
            |> String.concat ", "
        sprintf "entries %d..%d evicted (total=%d). types: %s. agents: %s. use read_history to fetch."
            m.EvictedStart (m.EvictedEnd - 1) m.TotalEntries types agents

// The tool itself. The session id must be captured by the registry builder.
let buildTool (sessionId: string) : Tool =
    {
        Name = "read_history"
        Description = "Fetch rendered previews of older session entries. Use expand_index for full entry JSON."
        InputSchema = schema
        Run = fun input _io ->
            let path = Paths.sessionJsonl sessionId
            let entries = Log.readAll path
            let offset = getInt input "offset" |> Option.defaultValue 0
            let limit  = getInt input "limit"  |> Option.defaultValue 20
            let typesFilter =
                getArray input "types"
                |> Array.choose (fun v ->
                    if v.ValueKind = JsonValueKind.String then Some (v.GetString()) else None)
                |> Set.ofArray
            let role = getString input "role"
            let query = getString input "query" |> Option.map (fun q -> q.ToLowerInvariant())
            let expand = getInt input "expand_index"

            let filtered =
                entries
                |> Array.filter (fun e ->
                    (Set.isEmpty typesFilter || Set.contains (entryType e) typesFilter)
                    && (role |> Option.forall (fun r -> entryRole e = Some r))
                    && (query |> Option.forall (fun q ->
                            (entryPreview e).ToLowerInvariant().Contains q)))

            match expand with
            | Some idx ->
                if idx < 0 || idx >= filtered.Length then fail (sprintf "read_history: expand_index %d out of range (%d)" idx filtered.Length)
                else ok (entryFullJson filtered.[idx])
            | None ->
                let page =
                    filtered
                    |> Array.skip (min offset filtered.Length)
                    |> Array.truncate limit
                let sb = StringBuilder()
                sb.AppendFormat("matched {0} entries (offset {1}, limit {2}):\n", filtered.Length, offset, limit) |> ignore
                page
                |> Array.iteri (fun i e ->
                    sb.AppendFormat("{0}. {1}\n", offset + i, entryPreview e) |> ignore)
                ok (sb.ToString())
    }
