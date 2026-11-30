module Tinyagent.Agents.Loop

open System
open System.IO
open System.Text
open System.Text.Json
open System.Threading
open System.Threading.Tasks
open Tinyagent
open Tinyagent.Common
open Tinyagent.Providers.Json
open Tinyagent.Providers
open Tinyagent.Session
open Tinyagent.Tools
open Tinyagent.Tools.Types
open Tinyagent.Agents.Spec

// Safe buffer config
let safeBufferRatio = 0.30

// TINYAGENT_CONTEXT_WINDOW (tokens), default 1M.
let contextWindowFromEnv () : int =
    match Wire.env "TINYAGENT_CONTEXT_WINDOW" |> Option.map System.Int32.TryParse with
    | Some (true, n) when n > 0 -> n
    | _ -> 1_000_000

type LoopCtx = {
    SessionId: string
    Cwd: string
    Ui: Tui.Ui
    Writer: Log.Writer
    ContextWindow: int
    // Invoked per tool_use with (call_id, name, input). Used by delegate handling.
    // Returns Some result to override, or None to use the registered tool.
    OverrideTool: string -> string -> JsonElement -> ToolResult option
}

// Emit rendered tool-result text to the TUI (head + tail).
let private renderResultForTui (result: ToolResult) : string =
    let c = result.Content
    let lines = c.Split '\n'
    let preview =
        if lines.Length <= 40 then c
        else
            let head = lines |> Array.truncate 20
            let tail = lines |> Array.skip (lines.Length - 20)
            (String.concat "\n" head) + "\n... [collapsed] ...\n" + (String.concat "\n" tail)
    preview

// Filter entries to only those relevant to a given agent's conversation.
// - Messages tagged with `agent` are kept only if they match.
// - tool_use entries from other agents are skipped; their corresponding tool_results too.
// - tool_result entries whose call_id matches a kept tool_use are kept.
let private filterForAgent (agentName: string) (entries: Log.Entry[]) : Log.Entry[] =
    let keptCallIds = System.Collections.Generic.HashSet<string>()
    let out = ResizeArray<Log.Entry>()
    for e in entries do
        match e with
        | Log.Message (_, _, _, a, _, _, _) when a = agentName -> out.Add e
        | Log.ToolUse (_, _, callId, _, _, a) when a = agentName ->
            keptCallIds.Add callId |> ignore
            out.Add e
        | Log.ToolResult (_, _, callId, _, _, _, _) when keptCallIds.Contains callId ->
            out.Add e
        | _ -> ()
    out.ToArray()

// JSONL entries → provider-neutral turns. tool_use entries are skipped: the
// assistant message already carries its tool_use blocks.
let private toTurns (entries: Log.Entry[]) : Wire.Turn[] =
    entries
    |> Array.choose (function
        | Log.Message (_, _, Log.UserRole, _, content, _, _) -> Some (Wire.User content)
        | Log.Message (_, _, Log.AssistantRole, _, content, _, _) -> Some (Wire.Assistant content)
        | Log.ToolResult (_, _, callId, isError, content, _, _) -> Some (Wire.ToolOutput(callId, content, isError))
        | Log.Message (_, _, Log.SystemRole, _, _, _, _)
        | Log.SessionStart _ | Log.ToolUse _ | Log.DelegateStart _ | Log.DelegateEnd _ -> None)

// Both wire formats reject unpaired tool calls. Drop tool outputs whose call
// fell out of the safe buffer, and stub a result for any call that never got
// one (a crash or cancel mid-turn), so a resumed session always replays.
let private pairToolCalls (turns: Wire.Turn[]) : Wire.Turn[] =
    let out = ResizeArray<Wire.Turn>()
    let mutable pending : string list = []
    let closePending () =
        for cid in List.rev pending do
            out.Add (Wire.ToolOutput(cid, "(no result recorded)", true))
        pending <- []
    for t in turns do
        match t with
        | Wire.ToolOutput (cid, _, _) when List.contains cid pending ->
            pending <- pending |> List.filter ((<>) cid)
            out.Add t
        | Wire.ToolOutput _ -> ()
        | Wire.User _ ->
            closePending ()
            out.Add t
        | Wire.Assistant blocks ->
            closePending ()
            out.Add t
            pending <- Wire.toolUsesOf blocks |> Array.map (fun (cid, _, _) -> cid) |> Array.rev |> List.ofArray
    closePending ()
    out.ToArray()

// Compute safe buffer: keep newest entries up to ratio of context window.
// Rough estimation: assume 4 chars per token.
let private sliceBufferByBudget (entries: Log.Entry[]) (contextWindow: int) : int * int =
    let budgetTokens = int (float contextWindow * safeBufferRatio)
    let budgetChars = budgetTokens * 4
    let mutable acc = 0
    let mutable startIdx = entries.Length
    let mutable i = entries.Length - 1
    while i >= 0 && acc < budgetChars do
        let approx =
            match entries.[i] with
            | Log.Message (_, _, _, _, content, _, _) ->
                content
                |> Array.sumBy (fun b ->
                    match getString b "type" with
                    | Some "text" -> (getString b "text" |> Option.defaultValue "").Length
                    | Some "tool_result" -> (getString b "content" |> Option.defaultValue "").Length
                    | Some "tool_use" ->
                        match tryGet b "input" with
                        | Some v -> (elementToString v).Length
                        | _ -> 0
                    | _ -> 0)
            | Log.ToolResult (_, _, _, _, c, _, _) -> c.Length
            | _ -> 0
        if acc + approx > budgetChars && i < entries.Length - 1 then
            // stop; keep i+1.. as the buffer
            startIdx <- i + 1
            i <- -1
        else
            acc <- acc + approx
            startIdx <- i
            i <- i - 1
    startIdx, entries.Length

// Convert agent tools to ToolSpec[] for the provider.
let toolsForProvider (reg: Registry.Registry) : Wire.ToolSpec[] =
    Registry.values reg
    |> Array.map (fun t ->
        { Wire.ToolSpec.Name = t.Name
          Description = t.Description
          InputSchema = t.InputSchema })

// Build the system prompt including tasks + manifest.
let buildSystemPrompt (spec: AgentSpec) (sessionId: string) (cwd: string) (manifest: string) : string =
    let taskBlock = Task.renderActiveForPrompt sessionId
    let branch = Git.currentBranch cwd
    renderSystemPrompt spec cwd branch taskBlock manifest

// Run one streaming request. Returns (assistant content blocks, stop_reason, usage).
// stop_reason is "error" when the provider or transport failed.
let private runOneStream
        (spec: AgentSpec)
        (ctx: LoopCtx)
        (systemPrompt: string)
        (history: Log.Entry[])
        (cancel: CancellationToken)
        : Async<JsonElement[] * string * Log.Usage option> = async {
    let ui = ctx.Ui
    let assistantBlocks = ResizeArray<JsonElement>()
    let toolInputBuf = System.Collections.Generic.Dictionary<string, StringBuilder>()
    let toolName = System.Collections.Generic.Dictionary<string, string>()
    let currentText = StringBuilder()
    let mutable stopReason = "end_turn"
    let mutable usage = None
    let mutable toolOpen = false

    let flushText () =
        if currentText.Length > 0 then
            let txt = currentText.ToString()
            assistantBlocks.Add (buildElement (fun w ->
                w.WriteStartObject()
                w.WriteString("type", "text")
                w.WriteString("text", txt)
                w.WriteEndObject()))
            currentText.Clear() |> ignore

    let closeToolEcho () =
        if toolOpen then
            ui.EmitChunk (Tui.grey ")\n")
            toolOpen <- false

    let onDelta (d: Wire.Delta) =
        match d with
        | Wire.TextDelta t ->
            currentText.Append t |> ignore
            ui.EmitChunk t
        | Wire.ToolUseStart (cid, name) ->
            closeToolEcho ()
            toolInputBuf.[cid] <- StringBuilder()
            toolName.[cid] <- name
            toolOpen <- true
            ui.EmitChunk (Tui.grey (sprintf "\n[tool] %s(" name))
        | Wire.ToolUseDelta (cid, partial) ->
            match toolInputBuf.TryGetValue cid with
            | true, sb ->
                sb.Append partial |> ignore
                ui.EmitChunk (Tui.grey partial)
            | _ -> ()
        | Wire.ToolUseStop cid ->
            closeToolEcho ()
            flushText ()
            let raw =
                match toolInputBuf.TryGetValue cid with
                | true, sb -> sb.ToString()
                | _ -> ""
            let input =
                try jsonString (if raw = "" then "{}" else raw)
                with _ -> jsonString "{}"
            assistantBlocks.Add (buildElement (fun w ->
                w.WriteStartObject()
                w.WriteString("type", "tool_use")
                w.WriteString("id", cid)
                w.WriteString("name", toolName.[cid])
                w.WritePropertyName "input"
                input.WriteTo w
                w.WriteEndObject()))
        | Wire.Thinking t ->
            ui.EmitChunk (Tui.grey t)
        | Wire.MessageStop (reason, u) ->
            flushText ()
            stopReason <- reason
            usage <- Some u
        | Wire.StreamError msg ->
            closeToolEcho ()
            flushText ()
            ui.EmitLine (Tui.red (sprintf "[stream error] %s" msg))
            stopReason <- "error"

    let req : Wire.Request = {
        Model = spec.Model
        System = systemPrompt
        Turns = toTurns history |> pairToolCalls
        Tools = toolsForProvider spec.Tools
    }
    let! ct = Async.CancellationToken
    use linked = CancellationTokenSource.CreateLinkedTokenSource(ct, cancel)
    try
        do! Provider.stream spec.Provider req onDelta linked.Token |> Async.AwaitTask
    with
    | :? System.Net.Http.HttpRequestException as ex -> onDelta (Wire.StreamError (sprintf "transport: %s" ex.Message))
    | :? IOException as ex -> onDelta (Wire.StreamError (sprintf "transport: %s" ex.Message))
    flushText ()
    return assistantBlocks.ToArray(), stopReason, usage
}

// The top-level agent step: run until a reply carries no tool calls.
// Returns (final assistant text, last stop_reason).
let runAgent
        (spec: AgentSpec)
        (ctx: LoopCtx)
        (userText: string option)  // None if re-entering after delegate
        (cancel: CancellationToken)
        : Async<string * string> = async {

    let ui = ctx.Ui
    let writer = ctx.Writer
    let agent = kindStr spec.Kind

    match userText with
    | Some txt when not (String.IsNullOrWhiteSpace txt) ->
        let block =
            buildElement (fun w ->
                w.WriteStartObject()
                w.WriteString("type", "text")
                w.WriteString("text", txt)
                w.WriteEndObject())
        writer.Append (Log.Message(Ulid.create(), Time.nowIso(), Log.UserRole, agent, [| block |], None, None))
    | _ -> ()

    let mutable finalText = ""
    let mutable lastStop = "end_turn"
    let mutable keepLooping = true

    while keepLooping do
        // Reload history from disk, filtered to this agent's conversation.
        let allEntries = Log.readAll (Paths.sessionJsonl ctx.SessionId) |> filterForAgent agent
        let startIdx, endIdx = sliceBufferByBudget allEntries ctx.ContextWindow
        let buffer = allEntries.[startIdx .. endIdx - 1]
        let manifestText = ReadHistory.buildManifest allEntries startIdx |> ReadHistory.manifestText
        let systemPrompt = buildSystemPrompt spec ctx.SessionId ctx.Cwd manifestText

        ui.UpdateStatus (fun s -> { s with Agent = agent; Model = spec.Model; Activity = "streaming" })
        ui.EmitLine (Tui.cyan (sprintf "[%s]" agent))

        let! blocks, stopReason, usage = runOneStream spec ctx systemPrompt buffer cancel
        lastStop <- stopReason

        if blocks.Length > 0 then
            writer.Append (Log.Message(Ulid.create(), Time.nowIso(), Log.AssistantRole, agent, blocks, usage, Some stopReason))
        usage |> Option.iter (fun u ->
            ui.UpdateStatus (fun s -> { s with TokensUsed = u.InTok + u.OutTok; TokensBudget = ctx.ContextWindow }))

        finalText <- Wire.textOf blocks ""
        let toolUses = Wire.toolUsesOf blocks

        if toolUses.Length = 0 || stopReason = "error" then
            keepLooping <- false
        else
            for (callId, name, input) in toolUses do
                writer.Append (Log.ToolUse(Ulid.create(), Time.nowIso(), callId, name, input, agent))
                ui.UpdateStatus (fun s -> { s with Activity = sprintf "%s(...)" name })
                let result =
                    match ctx.OverrideTool callId name input with
                    | Some r -> r
                    | None ->
                        match Registry.tryFind spec.Tools name with
                        | None -> fail (sprintf "tool not found: %s" name)
                        | Some tool ->
                            try tool.Run input (fun line -> ui.EmitLine (Tui.grey ("  " + line)))
                            with ex -> fail (sprintf "%s: %s" name ex.Message)
                let summary = renderResultForTui result
                ui.EmitLine (
                    (if result.IsError then Tui.red "[err] " else Tui.green "[ok] ")
                    + Tui.grey (sprintf "%s → %d bytes" name result.OriginalBytes))
                if summary.Length > 0 then
                    ui.EmitLine (Tui.grey summary)
                writer.Append (Log.ToolResult(
                                Ulid.create(), Time.nowIso(),
                                callId, result.IsError, result.Content,
                                result.Truncated, result.OriginalBytes))

    ui.UpdateStatus (fun s -> { s with Activity = "idle" })
    return finalText, lastStop
}
