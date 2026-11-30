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

// Model round-trips per user turn before the loop gives up with "loop_cap".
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

// Newest entries up to 30% of the context window, ~4 chars per token.
let private bufferStart (entries: Log.Entry[]) (contextWindow: int) : int =
    let budgetChars = int (float contextWindow * safeBufferRatio) * 4
    let size = function
        | Log.Message (_, _, _, _, content, _, _) ->
            content |> Array.sumBy (fun b ->
                match getString b "type" with
                | Some "text" -> (getString b "text" |> Option.defaultValue "").Length
                | Some "tool_use" -> tryGet b "input" |> Option.map (fun v -> (elementToString v).Length) |> Option.defaultValue 0
                | _ -> 0)
        | Log.ToolResult (_, _, _, _, c, _, _, _) -> c.Length
        | _ -> 0
    let rec go i acc =
        if i < 0 then 0
        else
            let acc' = acc + size entries.[i]
            if acc' > budgetChars && i < entries.Length - 1 then i + 1
            else go (i - 1) acc'
    go (entries.Length - 1) 0

let toolsForProvider (reg: Registry.Registry) : Wire.ToolSpec[] =
    Registry.values reg
    |> Array.map (fun t -> { Wire.ToolSpec.Name = t.Name; Description = t.Description; InputSchema = t.InputSchema })

let buildSystemPrompt (spec: AgentSpec) (sessionId: string) (cwd: string) (manifest: string) : string =
    renderSystemPrompt spec cwd (Git.currentBranch cwd) (Task.renderActiveForPrompt sessionId) manifest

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
        | Wire.Thinking t -> Term.write (Term.dim t)
        | Wire.MessageStop (reason, usage) ->
            flushText ()
            stop <- Some (reason, usage)
        | Wire.StreamError msg -> failure <- Some msg

    try
        (Provider.stream spec.Provider req onDelta cancel).GetAwaiter().GetResult()
    with
    | :? System.Net.Http.HttpRequestException as ex -> failure <- Some (sprintf "transport: %s" ex.Message)
    | :? IO.IOException as ex when not cancel.IsCancellationRequested -> failure <- Some (sprintf "transport: %s" ex.Message)
    | :? Tasks.TaskCanceledException when not cancel.IsCancellationRequested -> failure <- Some "transport: request timed out"
    cancel.ThrowIfCancellationRequested()
    flushText ()
    Term.newline ()
    match failure, stop with
    | Some msg, _ -> ProviderFailed msg
    | None, Some (reason, usage) -> Reply (blocks.ToArray(), reason, Some usage)
    | None, None -> Reply (blocks.ToArray(), "end_turn", None)

// ---------------------------------------------------------------------------
// Tool execution, printed inline

let private oneLine (max: int) (s: string) =
    let s = s.Replace('\n', ' ').Trim()
    if s.Length > max then s.Substring(0, max) + "…" else s

let private callPreview (name: string) (input: JsonElement) =
    let str k = getString input k |> Option.defaultValue ""
    match name with
    | "bash" -> oneLine 100 (str "command")
    | "read" | "write" -> str "path"
    | "grep" -> str "pattern"
    | "delegate" -> sprintf "%s, \"%s\"" (str "agent") (oneLine 80 (str "brief"))
    | _ -> oneLine 80 (elementToString input)

let private resultPreview (r: ToolResult) =
    let lines = r.Content.TrimEnd('\n').Split '\n'
    let first = oneLine 80 lines.[0]
    let more = if lines.Length > 1 then sprintf " (+%d lines)" (lines.Length - 1) else ""
    let s = sprintf "    → %s%s" first more
    if r.IsError then Term.red s else Term.grey s

let private runTool (spec: AgentSpec) (ctx: LoopCtx) (callId: string) (name: string) (input: JsonElement) (cancel: CancellationToken) =
    let marker = if name = "delegate" then "∘" else "⊙"
    Term.line (Term.grey (sprintf "  %s %s(%s)" marker name (callPreview name input)))
    let result =
        if name = "delegate" then ctx.Delegate spec.Kind callId input cancel
        else
            match Registry.tryFind spec.Tools name with
            | None -> fail (sprintf "tool not found: %s" name)
            | Some tool ->
                let io = { Emit = (fun l -> Term.line (Term.grey ("    " + l))); Cancel = cancel }
                try tool.Run input io
                with ex -> fail (sprintf "%s: %s" name ex.Message)
    Term.line (resultPreview result)
    result

// ---------------------------------------------------------------------------
// The agent step

// One user turn for `spec`: stream, run every tool call in the reply (whatever
// the stop_reason says), loop until a reply has no tool calls. Returns the
// final assistant text and how the turn ended: the provider's stop_reason,
// "error" (nothing written for that reply) or "loop_cap".
let runAgent (spec: AgentSpec) (ctx: LoopCtx) (userText: string) (cancel: CancellationToken) : string * string =
    let agent = kindStr spec.Kind
    ctx.Writer.Append (Log.Message(Ulid.create(), Time.nowIso(), Log.UserRole, agent, [| textBlock userText |], None, None))

    let rec step round lastText =
        if round >= maxRoundTrips then
            Term.line (Term.yellow (sprintf "[%s] stopped after %d model round-trips" agent maxRoundTrips))
            lastText, "loop_cap"
        else
            match streamOnce spec (buildRequest spec ctx) cancel with
            | ProviderFailed msg ->
                Term.line (Term.red (sprintf "[error] %s" msg))
                lastText, "error"
            | Reply (blocks, stopReason, usage) ->
                usage |> Option.iter ctx.OnUsage
                let text = Wire.textOf blocks ""
                if blocks.Length > 0 then
                    ctx.Writer.Append (Log.Message(Ulid.create(), Time.nowIso(), Log.AssistantRole, agent, blocks, usage, Some stopReason))
                match Wire.toolUsesOf blocks with
                | [||] -> text, stopReason
                | calls ->
                    for (callId, name, input) in calls do
                        cancel.ThrowIfCancellationRequested()
                        ctx.Writer.Append (Log.ToolUse(Ulid.create(), Time.nowIso(), callId, name, input, agent))
                        let r = runTool spec ctx callId name input cancel
                        ctx.Writer.Append (Log.ToolResult(Ulid.create(), Time.nowIso(), callId, r.IsError, r.Content, r.Truncated, r.OriginalBytes, agent))
                    cancel.ThrowIfCancellationRequested()
                    step (round + 1) text
    step 0 ""
