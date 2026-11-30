module Tinyagent.Agents.Loop

open System
open System.Collections.Generic
open System.Text
open System.Text.Json
open System.Threading
open Tinyagent
open Tinyagent.Common
open Tinyagent.Providers.Json
open Tinyagent.Providers
open Tinyagent.Session
open Tinyagent.Tools
open Tinyagent.Tools.Types
open Tinyagent.Agents.Spec

let safeBufferRatio = 0.30

// Model round-trips per agent loop before the loop gives up with "loop_cap".
let maxRoundTrips = 50

// TINYAGENT_CONTEXT_WINDOW (tokens), default 1M.
let contextWindowFromEnv () : int =
    match Wire.env "TINYAGENT_CONTEXT_WINDOW" |> Option.map Int32.TryParse with
    | Some (true, n) when n > 0 -> n
    | _ -> 1_000_000

type LoopCtx = {
    SessionId: string
    Cwd: string
    Writer: Log.Writer
    ContextWindow: int
    OnUsage: Log.Usage -> unit
    // `delegate` runs a whole sub-agent loop, which lives above this module:
    // (calling agent, call_id, input, cancel) -> result.
    Delegate: AgentKind -> string -> JsonElement -> CancellationToken -> ToolResult
}

// ---------------------------------------------------------------------------
// Rebuilding a request from the log (SPEC → Data model)

let private agentOf = function
    | Log.Message (_, _, _, a, _, _, _) -> Some a
    | Log.ToolUse (_, _, _, _, _, a) -> Some a
    | Log.ToolResult (_, _, _, _, _, _, _, a) -> Some a
    | Log.SessionStart _ | Log.DelegateStart _ | Log.DelegateEnd _ -> None

// The entries tagged with `agent`, minus everything inside a delegate that
// `agent` itself started (rule 1). Untagged legacy tool results are kept here;
// pairing drops them unless their call belongs to this agent (rule 3).
let private entriesFor (agent: string) (entries: Log.Entry[]) : Log.Entry[] =
    let callers = Stack<string>()
    [| for e in entries do
        match e with
        | Log.DelegateStart (_, _, from, _, _, _) -> callers.Push from
        | Log.DelegateEnd _ -> if callers.Count > 0 then callers.Pop() |> ignore
        | _ when callers.Contains agent -> ()
        | _ ->
            match agentOf e with
            | Some a when a = agent -> yield e
            | Some "" ->
                match e with
                | Log.ToolResult _ -> yield e
                | _ -> ()
            | _ -> () |]

// Standalone tool_use entries are skipped: the assistant message carries them.
let private toTurns (entries: Log.Entry[]) : Wire.Turn[] =
    entries
    |> Array.choose (function
        | Log.Message (_, _, Log.UserRole, _, content, _, _) -> Some (Wire.User content)
        | Log.Message (_, _, Log.AssistantRole, _, content, _, _) -> Some (Wire.Assistant content)
        | Log.ToolResult (_, _, callId, isError, content, _, _, _) -> Some (Wire.ToolOutput(callId, content, isError))
        | Log.Message (_, _, Log.SystemRole, _, _, _, _)
        | Log.SessionStart _ | Log.ToolUse _ | Log.DelegateStart _ | Log.DelegateEnd _ -> None)

let interruptedResult = "[tool call interrupted: no result recorded]"

// Rules 2–4: stub a result for every call without one, drop results whose call
// is not in the request, keep the first of duplicate call_ids. Also starts at
// the first user turn (the safe buffer can cut mid-exchange) and drops empty
// assistant turns. Rule 5 (Anthropic merging) lives in Anthropic.toMessages.
let repair (turns: Wire.Turn[]) : Wire.Turn[] =
    let out = ResizeArray<Wire.Turn>()
    let seen = HashSet<string>()
    let pending = ResizeArray<string>()
    let closePending () =
        for cid in pending do out.Add (Wire.ToolOutput(cid, interruptedResult, true))
        pending.Clear()
    let isDuplicateCall (b: JsonElement) =
        getString b "type" = Some "tool_use"
        && not (seen.Add (getString b "id" |> Option.defaultValue ""))
    let isEmptyText (b: JsonElement) =
        getString b "type" = Some "text" && String.IsNullOrEmpty(getString b "text" |> Option.defaultValue "")
    let start = turns |> Array.tryFindIndex (function Wire.User _ -> true | _ -> false)
    for t in (match start with Some i -> turns.[i..] | None -> [||]) do
        match t with
        | Wire.User _ ->
            closePending ()
            out.Add t
        | Wire.Assistant blocks ->
            closePending ()
            match blocks |> Array.filter (fun b -> not (isDuplicateCall b || isEmptyText b)) with
            | [||] -> ()
            | kept ->
                out.Add (Wire.Assistant kept)
                for (cid, _, _) in Wire.toolUsesOf kept do pending.Add cid
        | Wire.ToolOutput (cid, _, _) ->
            if pending.Remove cid then out.Add t
    closePending ()
    out.ToArray()

// Newest entries within 30% of the context window. An entry costs
// ceil(utf8_bytes(its JSON line) / 4) tokens; the walk stops at the first entry
// that doesn't fit. The newest entry is always kept, so a single oversized
// entry still yields a request instead of an empty one.
let private bufferStart (entries: Log.Entry[]) (contextWindow: int) : int =
    let budget = int64 (float contextWindow * safeBufferRatio)
    let tokens e = (int64 (Encoding.UTF8.GetByteCount(Log.entryToJsonLine e)) + 3L) / 4L
    let rec go i acc =
        if i < 0 then 0
        else
            let acc' = acc + tokens entries.[i]
            if acc' > budget && i < entries.Length - 1 then i + 1
            else go (i - 1) acc'
    go (entries.Length - 1) 0L

let toolsForProvider (reg: Registry.Registry) : Wire.ToolSpec[] =
    Registry.values reg
    |> Array.map (fun t -> { Wire.ToolSpec.Name = t.Name; Description = t.Description; InputSchema = t.InputSchema })

let buildSystemPrompt (spec: AgentSpec) (sessionId: string) (cwd: string) (manifest: string) : string =
    renderSystemPrompt spec cwd (Git.currentBranch cwd |> Option.defaultValue "no git branch") (Task.renderActiveForPrompt sessionId) manifest

let private buildRequest (spec: AgentSpec) (ctx: LoopCtx) : Wire.Request =
    let agent = kindStr spec.Kind
    let entries = Log.readAll (Paths.sessionJsonl ctx.SessionId) |> entriesFor agent
    let start = bufferStart entries ctx.ContextWindow
    let manifest = ReadHistory.buildManifest entries start |> ReadHistory.manifestText
    { Model = spec.Model
      System = buildSystemPrompt spec ctx.SessionId ctx.Cwd manifest
      Turns = entries.[start..] |> toTurns |> repair
      Tools = toolsForProvider spec.Tools
      MaxTokens = Wire.maxOutputTokens }

// ---------------------------------------------------------------------------
// One streamed model response

type private Streamed =
    | Reply of blocks: JsonElement[] * stopReason: string * usage: Log.Usage option
    | ProviderFailed of string
    | StreamCancelled of partialText: JsonElement[]

let rec isCancel (ex: exn) =
    match ex with
    | :? OperationCanceledException -> true
    | :? AggregateException as a -> a.InnerExceptions |> Seq.exists isCancel
    | _ -> false

let private textBlock (text: string) =
    buildElement (fun w ->
        w.WriteStartObject()
        w.WriteString("type", "text")
        w.WriteString("text", text)
        w.WriteEndObject())

let private toolUseBlock (cid: string) (name: string) (rawInput: string) =
    let input =
        try jsonString (if String.IsNullOrWhiteSpace rawInput then "{}" else rawInput)
        with _ -> jsonString "{}"
    buildElement (fun w ->
        w.WriteStartObject()
        w.WriteString("type", "tool_use")
        w.WriteString("id", cid)
        w.WriteString("name", name)
        w.WritePropertyName "input"
        input.WriteTo w
        w.WriteEndObject())

let private streamOnce (spec: AgentSpec) (req: Wire.Request) (cancel: CancellationToken) : Streamed =
    let agent = kindStr spec.Kind
    let blocks = ResizeArray<JsonElement>()
    let text = StringBuilder()
    let toolInput = Dictionary<string, StringBuilder>()
    let toolName = Dictionary<string, string>()
    let mutable stop = None
    let mutable failure = None
    let mutable prefixed = false

    let flushText () =
        if text.Length > 0 then
            blocks.Add (textBlock (text.ToString()))
            text.Clear() |> ignore

    let onDelta = function
        | Wire.TextDelta t ->
            if not prefixed then
                Term.newline ()
                Term.write (Term.cyan (sprintf "[%s] " agent))
                prefixed <- true
            text.Append t |> ignore
            Term.write t
        | Wire.ToolUseStart (cid, name) ->
            prefixed <- false   // text after a tool call opens a new `[agent]` block
            toolInput.[cid] <- StringBuilder()
            toolName.[cid] <- name
        | Wire.ToolUseDelta (cid, chunk) ->
            match toolInput.TryGetValue cid with
            | true, sb -> sb.Append chunk |> ignore
            | _ -> ()
        | Wire.ToolUseStop cid ->
            flushText ()
            match toolName.TryGetValue cid with
            | true, name -> blocks.Add (toolUseBlock cid name (toolInput.[cid].ToString()))
            | _ -> ()
        | Wire.Thinking _ -> ()   // not part of the transcript
        | Wire.MessageStop (reason, usage) ->
            flushText ()
            stop <- Some (reason, usage)
        | Wire.StreamError msg -> failure <- Some msg

    try
        (Provider.stream spec.Provider req onDelta cancel).GetAwaiter().GetResult()
    with
    | _ when cancel.IsCancellationRequested -> ()
    | :? System.Net.Http.HttpRequestException as ex -> failure <- Some (sprintf "transport: %s" ex.Message)
    | :? IO.IOException as ex -> failure <- Some (sprintf "transport: %s" ex.Message)
    | :? Tasks.TaskCanceledException -> failure <- Some "transport: request timed out"
    flushText ()
    Term.newline ()
    match failure, stop with
    | _ when cancel.IsCancellationRequested ->
        // Only the text survives a cancel; half-received tool calls are dropped.
        StreamCancelled (blocks.ToArray() |> Array.filter (fun b -> getString b "type" = Some "text"))
    | Some msg, _ -> ProviderFailed msg
    | None, Some (reason, usage) -> Reply (blocks.ToArray(), reason, Some usage)
    | None, None -> Reply (blocks.ToArray(), "end_turn", None)

// ---------------------------------------------------------------------------
// Tool execution, printed inline

// Transcript lines (SPEC → Terminal interaction → Transcript format).

let private oneLine (max: int) (s: string) =
    let s = s.Replace("\r\n", " ").Replace('\n', ' ').Replace('\r', ' ').Trim()
    if s.Length > max then s.Substring(0, max - 1) + "…" else s

let private lineCount (s: string) =
    match s.TrimEnd('\n') with
    | "" -> 0
    | t -> t.Split('\n').Length

let private argSummary (name: string) (input: JsonElement) =
    let str k = getString input k |> Option.defaultValue ""
    let num k d = getInt input k |> Option.defaultValue d
    let summary =
        match name with
        | "bash" -> str "command"
        | "read" | "write" -> str "path"
        | "grep" ->
            match getString input "path" with
            | Some p -> sprintf "%s in %s" (str "pattern") p
            | None -> str "pattern"
        | "read_history" ->
            match getInt input "expand_index" with
            | Some i -> sprintf "expand %d" i
            | None -> sprintf "%d+%d" (num "offset" 0) (num "limit" 20)
        | "task_create" -> str "title"
        | "task_update" ->
            match getString input "status" with
            | Some st -> sprintf "%s %s" (str "id") st
            | None -> sprintf "%s text" (str "id")
        | "task_list" | "task_get_active" -> ""
        | _ -> elementToString input
    oneLine 80 summary

let private resultSummary (name: string) (input: JsonElement) (r: ToolResult) =
    let firstLine = r.Content.TrimStart('\n').Split('\n').[0]
    match name with
    | "bash" when firstLine.StartsWith "exit=" ->
        sprintf "%s · %d lines" firstLine (lineCount (r.Content.Substring(min r.Content.Length (firstLine.Length + 1))))
    | "bash" when firstLine.StartsWith "killed after " -> firstLine
    | _ when r.IsError -> "error: " + oneLine 80 firstLine
    | "read" -> sprintf "%d lines" (lineCount r.Content)
    | "write" -> sprintf "%d bytes" (Encoding.UTF8.GetByteCount(getString input "content" |> Option.defaultValue ""))
    | "grep" ->
        match r.Content.Trim() with
        | "(no matches)" | "" -> "no matches"
        | c -> sprintf "%d matches" (lineCount c)
    | "read_history" ->
        if (getInt input "expand_index").IsSome then "1 entries"
        else sprintf "%d entries" (max 0 (lineCount r.Content - 1))   // minus the header line
    | _ -> "ok"

let cancelledResult = fail "[cancelled by user]"

// Runs one call, printing its transcript lines. A cancel (SIGINT) during the
// call yields `[cancelled by user]`; the caller logs it and then stops.
let private runTool (spec: AgentSpec) (ctx: LoopCtx) (callId: string) (name: string) (input: JsonElement) (cancel: CancellationToken) =
    if name = "delegate" then
        let brief = (getString input "brief" |> Option.defaultValue "").Replace('\n', ' ')
        let brief = if brief.Length > 60 then brief.Substring(0, 60) else brief
        Term.line (Term.grey (sprintf "  ∘ delegate(%s, \"%s\")" (getString input "agent" |> Option.defaultValue "") brief))
    else
        Term.line (Term.grey (sprintf "  ⊙ %s(%s)" name (argSummary name input)))
    let result =
        try
            if name = "delegate" then ctx.Delegate spec.Kind callId input cancel
            else
                match Registry.tryFind spec.Tools name with
                | None -> fail (sprintf "tool not found: %s" name)
                | Some tool ->
                    let io = { Emit = (fun l -> Term.line (Term.grey ("    " + l))); Cancel = cancel }
                    tool.Run input io
        with
        | ex when isCancel ex || cancel.IsCancellationRequested -> cancelledResult
        | ex -> fail (sprintf "%s: %s" name ex.Message)
    let result = if cancel.IsCancellationRequested then cancelledResult else result
    match result with
    | _ when cancel.IsCancellationRequested -> Term.line (Term.yellow "    → cancelled")
    | r when name = "delegate" && not r.IsError -> Term.line (Term.grey (sprintf "  ∘ delegate → %d chars" r.Content.Length))
    | r -> Term.line ((if r.IsError then Term.red else Term.grey) ("    → " + resultSummary name input r))
    result

// ---------------------------------------------------------------------------
// The agent step

// One agent loop for `spec`: stream, run every tool call in the reply
// (whatever the stop_reason says), loop until a reply has no tool calls.
// Returns the final assistant text and how the loop ended: the provider's
// stop_reason, "error" (nothing written for that reply) or "loop_cap" (50
// round-trips; a delegated sub-agent gets its own 50). A cancel logs what it
// interrupted, then raises OperationCanceledException.
let runAgent (spec: AgentSpec) (ctx: LoopCtx) (userText: string) (cancel: CancellationToken) : string * string =
    let agent = kindStr spec.Kind
    let append e = ctx.Writer.Append e
    append (Log.Message(Ulid.create(), Time.nowIso(), Log.UserRole, agent, [| textBlock userText |], None, None))

    let rec step round lastText =
        if round >= maxRoundTrips then
            Term.line (Term.yellow (sprintf "stopped: %d model round-trips (loop_cap)" maxRoundTrips))
            lastText, "loop_cap"
        else
            match streamOnce spec (buildRequest spec ctx) cancel with
            | StreamCancelled partial ->
                if partial.Length > 0 then
                    append (Log.Message(Ulid.create(), Time.nowIso(), Log.AssistantRole, agent, partial, None, Some "cancelled"))
                raise (OperationCanceledException cancel)
            | ProviderFailed msg ->
                Term.line (Term.red ("error: " + msg))
                lastText, "error"
            | Reply (blocks, stopReason, usage) ->
                usage |> Option.iter ctx.OnUsage
                let text = Wire.textOf blocks ""
                if blocks.Length > 0 then
                    append (Log.Message(Ulid.create(), Time.nowIso(), Log.AssistantRole, agent, blocks, usage, Some stopReason))
                match Wire.toolUsesOf blocks with
                | [||] -> text, stopReason
                | calls ->
                    // Sequential, in order: tool_use₁, tool_result₁, tool_use₂, …
                    for (callId, name, input) in calls do
                        cancel.ThrowIfCancellationRequested()
                        append (Log.ToolUse(Ulid.create(), Time.nowIso(), callId, name, input, agent))
                        let r = runTool spec ctx callId name input cancel
                        append (Log.ToolResult(Ulid.create(), Time.nowIso(), callId, r.IsError, r.Content, r.Truncated, r.OriginalBytes, agent))
                    cancel.ThrowIfCancellationRequested()
                    step (round + 1) text
    step 0 ""
