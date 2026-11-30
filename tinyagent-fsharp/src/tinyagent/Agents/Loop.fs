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
    // (calling agent, call_id, input, cancel) -> result, and whether the
    // sub-agent actually started (false: refused before any delegate entry).
    Delegate: AgentKind -> string -> JsonElement -> CancellationToken -> ToolResult * bool
}

// ---------------------------------------------------------------------------
// Rebuilding a request from the log (SPEC → Data model)

let private textBlock (text: string) =
    buildElement (fun w ->
        w.WriteStartObject()
        w.WriteString("type", "text")
        w.WriteString("text", text)
        w.WriteEndObject())


let private agentOf = function
    | Log.Message (_, _, _, a, _, _, _) -> Some a
    | Log.ToolUse (_, _, _, _, _, a) -> Some a
    | Log.ToolResult (_, _, _, _, _, _, _, a) -> Some a
    | Log.SessionStart _ | Log.DelegateStart _ | Log.DelegateEnd _ -> None

// The entries tagged with `agent`, minus everything inside a delegate that
// `agent` itself started (rule 1). A sub-agent's user turn is the user
// `message` tagged with it that follows its `delegate_start`. Sessions written
// before that message existed have only the `delegate_start`; for those (and
// only when no such message follows) the `delegate_start` stands in as the
// user turn, so old sessions still resume. Untagged legacy tool results are kept here;
// pairing drops them unless their call belongs to this agent (rule 3).
// Each kept entry comes with its index in the log (its JSONL line number).
let private entriesFor (agent: string) (entries: Log.Entry[]) : (int * Log.Entry)[] =
    let callers = Stack<string>()
    let briefMessageFollows i =
        i + 1 < entries.Length
        && (match entries.[i + 1] with
            | Log.Message (_, _, Log.UserRole, a, _, _, _) -> a = agent
            | _ -> false)
    [| for i, e in Array.indexed entries do
        match e with
        | Log.DelegateStart (_, _, from, toA, _, _) ->
            if toA = agent && not (callers.Contains agent) && not (briefMessageFollows i) then yield i, e
            callers.Push from
        | Log.DelegateEnd _ -> if callers.Count > 0 then callers.Pop() |> ignore
        | _ when callers.Contains agent -> ()
        | _ ->
            match agentOf e with
            | Some a when a = agent -> yield i, e
            | Some "" ->
                match e with
                | Log.ToolResult _ -> yield i, e
                | _ -> ()
            | _ -> () |]

// Standalone tool_use entries are skipped: the assistant message carries them.
let private toTurns (entries: Log.Entry[]) : Wire.Turn[] =
    entries
    |> Array.choose (function
        | Log.Message (_, _, Log.UserRole, _, content, _, _) -> Some (Wire.User content)
        | Log.Message (_, _, Log.AssistantRole, _, content, _, _) -> Some (Wire.Assistant content)
        | Log.ToolResult (_, _, callId, isError, content, _, _, _) -> Some (Wire.ToolOutput(callId, content, isError))
        | Log.DelegateStart (_, _, _, _, _, brief) -> Some (Wire.User [| textBlock brief |])   // legacy logs only
        | Log.Message (_, _, Log.SystemRole, _, _, _, _)
        | Log.SessionStart _ | Log.ToolUse _ | Log.DelegateEnd _ -> None)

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

let private isUserMessage = function
    | Log.Message (_, _, Log.UserRole, _, _, _, _) | Log.DelegateStart _ -> true
    | _ -> false

// Newest entries within 30% of the context window, over the entries that go
// into this agent's request (standalone tool_use entries never do). An entry
// costs ceil(utf8_bytes(its JSON line) / 4) tokens; the walk stops at the first
// entry that doesn't fit. The buffer then starts at a user turn, and the newest
// user turn is always kept, even when it alone exceeds the budget.
let private bufferStart (entries: Log.Entry[]) (contextWindow: int) : int =
    let budget = int64 (float contextWindow * safeBufferRatio)
    let tokens e = (int64 (Encoding.UTF8.GetByteCount(Log.entryToJsonLine e)) + 3L) / 4L
    let rec go i acc =
        if i < 0 then 0
        else
            let acc' = acc + tokens entries.[i]
            if acc' > budget then i + 1 else go (i - 1) acc'
    let fit = go (entries.Length - 1) 0L
    match entries.[fit..] |> Array.tryFindIndex isUserMessage with
    | Some k -> fit + k
    | None ->
        entries |> Array.tryFindIndexBack isUserMessage |> Option.defaultValue entries.Length

// One line in the system prompt, in log indices (SPEC → Safe buffer).
let private manifestText (lastIndex: int) (firstKept: int option) =
    match firstKept with
    | None -> sprintf "History: entries 0..%d are all in context." lastIndex
    | Some k ->
        sprintf "History: entries 0..%d are not in context; call read_history to fetch them. Entries %d..%d follow."
            (k - 1) k lastIndex

let toolsForProvider (reg: Registry.Registry) : Wire.ToolSpec[] =
    Registry.values reg
    |> Array.map (fun t -> { Wire.ToolSpec.Name = t.Name; Description = t.Description; InputSchema = t.InputSchema })

let buildSystemPrompt (spec: AgentSpec) (sessionId: string) (cwd: string) (manifest: string) : string =
    renderSystemPrompt spec cwd (Git.currentBranch cwd |> Option.defaultValue "no git branch") (Task.renderActiveForPrompt sessionId) manifest

let private buildRequest (spec: AgentSpec) (ctx: LoopCtx) : Wire.Request =
    let agent = kindStr spec.Kind
    let all = Log.readAll (Paths.sessionJsonl ctx.SessionId)
    let mine = all |> entriesFor agent |> Array.filter (fun (_, e) -> match e with Log.ToolUse _ -> false | _ -> true)
    let entries = Array.map snd mine
    let start = bufferStart entries ctx.ContextWindow
    let firstKept = if start = 0 then None else Some (if start < mine.Length then fst mine.[start] else all.Length)
    let manifest = manifestText (all.Length - 1) firstKept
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
                Term.write (Term.agentPrefix agent + " ")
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
    | Wire.IdleTimeout secs -> failure <- Some (sprintf "no data from %s for %gs" (Wire.formatStr spec.Provider) secs)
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
    if s.Length > max then s.Substring(0, max - 1) + "…" else s   // 79 chars + `…`

// Number of `\n`, plus one for a non-empty unterminated last line.
let private lineCount (s: string) =
    let newlines = s |> Seq.filter ((=) '\n') |> Seq.length
    if s.Length > 0 && not (s.EndsWith "\n") then newlines + 1 else newlines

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
    // bash content is the output followed by an `exit=<n>` / `killed after …` line.
    let body, lastLine =
        let t = r.Content.TrimEnd('\n')
        match t.LastIndexOf '\n' with
        | -1 -> "", t
        | i -> t.Substring(0, i + 1), t.Substring(i + 1)
    match name with
    | "bash" when lastLine.StartsWith "exit=" -> sprintf "%s · %d lines" lastLine (lineCount body)
    | "bash" when lastLine.StartsWith "killed after " -> lastLine
    | _ when r.IsError -> "error: " + oneLine 80 firstLine
    | "read" -> sprintf "%d lines" (lineCount r.Content)
    | "write" -> sprintf "%d bytes" (Encoding.UTF8.GetByteCount(getString input "content" |> Option.defaultValue ""))
    | "grep" ->
        match r.Content.Trim() with
        | "(no matches)" | "" -> "no matches"
        | c -> sprintf "%d matches" (lineCount c)
    | "read_history" ->
        if (getInt input "expand_index").IsSome then "1 entries"
        else sprintf "%d entries" (r.Content.Split('\n') |> Array.filter (fun l -> l.StartsWith "[") |> Array.length)
    | _ -> "ok"

let cancelledResult = fail "[cancelled by user]"

// A provider failure ends the turn: no assistant message is written and the
// top level prints `error: <message>`.
exception ProviderError of string

// A turn ended by a sub-agent's provider error. The message was already
// printed once, in the `∘ delegate → error: …` line.
exception TurnAborted of string

// Raised by the `Delegate` callback when the sub-agent's turn failed: the
// caller prints it in its delegate line, logs the result, then aborts.
exception DelegateFailed of string

let private firstLine (s: string) = s.TrimStart('\n').Split('\n').[0]

// Transcript lines (SPEC → Transcript format → Colors): leading spaces default,
// the rest one SGR span.
let private callLine (s: string) = Term.line ("  " + Term.yellow s)
let private delegateLine (s: string) = Term.line ("  " + Term.magenta s)
let private resultLine (isError: bool) (s: string) =
    Term.line ("    " + (if isError then Term.red else Term.grey) ("→ " + s))

// Runs one call, printing its transcript lines (tool output itself is not
// echoed). A cancel during the call yields `[cancelled by user]`; the caller
// logs it and then stops. The second value is Some message when a sub-agent's
// failure must end this turn too.
let private runTool (spec: AgentSpec) (ctx: LoopCtx) (callId: string) (name: string) (input: JsonElement) (cancel: CancellationToken) =
    if name = "delegate" then
        let brief = (getString input "brief" |> Option.defaultValue "").Replace('\n', ' ')
        let brief = if brief.Length > 60 then brief.Substring(0, 60) else brief
        delegateLine (sprintf "∘ delegate(%s, \"%s\")" (getString input "agent" |> Option.defaultValue "") brief)
    else
        callLine (sprintf "⊙ %s(%s)" name (argSummary name input))
    let mutable started = false
    let mutable aborted = None
    let result =
        try
            if name = "delegate" then
                let r, s = ctx.Delegate spec.Kind callId input cancel
                started <- s
                r
            else
                match Registry.tryFind spec.Tools name with
                | None -> fail (sprintf "tool not found: %s" name)
                | Some tool -> tool.Run input { Emit = ignore; Cancel = cancel }
        with
        | ex when isCancel ex || cancel.IsCancellationRequested -> cancelledResult
        | DelegateFailed msg ->
            started <- true
            aborted <- Some msg
            fail msg
        | ex -> fail (sprintf "%s: %s" name ex.Message)
    let result = if cancel.IsCancellationRequested then cancelledResult else result
    match result with
    | _ when cancel.IsCancellationRequested && name = "delegate" -> delegateLine "∘ delegate → cancelled"
    | _ when cancel.IsCancellationRequested -> resultLine false "cancelled"
    | r when name = "delegate" && not r.IsError -> delegateLine (sprintf "∘ delegate → %d chars" r.Content.Length)
    | r when name = "delegate" && started -> delegateLine ("∘ delegate → error: " + oneLine 80 (firstLine r.Content))
    | r ->
        let summary = resultSummary name input r
        resultLine (summary.StartsWith "error: ") summary
    result, aborted

// ---------------------------------------------------------------------------
// Resume: the earlier turns, printed again in the transcript format

let replay (entries: Log.Entry[]) =
    let calls = Dictionary<string, string * JsonElement>()
    let started = HashSet<string>()   // delegates that ran (not refused)
    let mutable depth = 0             // inside a delegate: its user message is the brief, not a prompt
    for e in entries do
        match e with
        | Log.Message (_, _, Log.UserRole, _, content, _, _) ->
            if depth = 0 then Term.line (Term.bold "> " + Wire.textOf content "")
        | Log.Message (_, _, Log.AssistantRole, agent, content, _, stop) ->
            match Wire.textOf content "" with
            | "" -> ()
            | text ->
                Term.newline ()
                Term.write (Term.agentPrefix agent + " " + text)
                Term.newline ()
            if stop = Some "cancelled" then Term.line (Term.yellow "[cancelled]")
        | Log.ToolUse (_, _, callId, name, input, _) ->
            calls.[callId] <- (name, input)
            if name = "delegate" then
                let brief = (getString input "brief" |> Option.defaultValue "").Replace('\n', ' ')
                let brief = if brief.Length > 60 then brief.Substring(0, 60) else brief
                delegateLine (sprintf "∘ delegate(%s, \"%s\")" (getString input "agent" |> Option.defaultValue "") brief)
            else
                callLine (sprintf "⊙ %s(%s)" name (argSummary name input))
        | Log.ToolResult (_, _, callId, isError, content, truncated, originalBytes, _) ->
            let r = { Content = content; IsError = isError; Truncated = truncated; OriginalBytes = originalBytes }
            match calls.TryGetValue callId with
            | true, (_, _) when content = cancelledResult.Content && isError ->
                if fst calls.[callId] = "delegate" then delegateLine "∘ delegate → cancelled" else resultLine false "cancelled"
            | true, ("delegate", _) when not isError -> delegateLine (sprintf "∘ delegate → %d chars" content.Length)
            | true, ("delegate", _) when started.Contains callId ->
                delegateLine ("∘ delegate → error: " + oneLine 80 (firstLine content))
            | true, ("delegate", _) -> resultLine true ("error: " + oneLine 80 (firstLine content))
            | true, (name, input) ->
                let summary = resultSummary name input r
                resultLine (summary.StartsWith "error: ") summary
            | _ -> ()
        | Log.DelegateStart (_, _, _, _, parentCallId, _) ->
            started.Add parentCallId |> ignore
            depth <- depth + 1
        | Log.DelegateEnd _ -> depth <- max 0 (depth - 1)
        | Log.SessionStart _ | Log.Message _ -> ()

// ---------------------------------------------------------------------------
// The agent step

// One agent loop for `spec`: stream, run every tool call in the reply
// (whatever the stop_reason says), loop until a reply has no tool calls.
// `prompt` is the user text to log first: the user's input, or, for a
// delegated sub-agent, the brief (logged right after its `delegate_start`). Returns the
// final assistant text and the provider's stop_reason, or "loop_cap" (50
// round-trips; a delegated sub-agent gets its own 50). A provider error raises
// ProviderError; a cancel logs what it interrupted, then raises
// OperationCanceledException.
let runAgent (spec: AgentSpec) (ctx: LoopCtx) (prompt: string) (cancel: CancellationToken) : string * string =
    let agent = kindStr spec.Kind
    let append e = ctx.Writer.Append e
    append (Log.Message(Ulid.create(), Time.nowIso(), Log.UserRole, agent, [| textBlock prompt |], None, None))

    let rec step round lastText =
        if round >= maxRoundTrips then
            Term.line (Term.red (sprintf "error: stopped after %d model round-trips" maxRoundTrips))
            lastText, "loop_cap"
        else
            match streamOnce spec (buildRequest spec ctx) cancel with
            | StreamCancelled partial ->
                if partial.Length > 0 then
                    append (Log.Message(Ulid.create(), Time.nowIso(), Log.AssistantRole, agent, partial, None, Some "cancelled"))
                raise (OperationCanceledException cancel)
            | ProviderFailed msg -> raise (ProviderError msg)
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
                        let r, aborted = runTool spec ctx callId name input cancel
                        append (Log.ToolResult(Ulid.create(), Time.nowIso(), callId, r.IsError, r.Content, r.Truncated, r.OriginalBytes, agent))
                        aborted |> Option.iter (fun msg -> raise (TurnAborted msg))
                    cancel.ThrowIfCancellationRequested()
                    step (round + 1) text
    step 0 ""
