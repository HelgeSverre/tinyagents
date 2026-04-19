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
let defaultContextWindow = 1_000_000

type LoopCtx = {
    SessionId: string
    Cwd: string
    Ui: Tui.Ui
    Writer: Log.Writer
    ContextWindow: int
    // Callback invoked per tool_use with (name, input). Used by delegate handling.
    // Returns Some result to override, or None to use the registered tool.
    OverrideTool: string -> JsonElement -> (ToolResult -> unit) -> ToolResult option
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

// Convert our JSONL ContentBlock[] into a sequence of provider messages.
// For Anthropic we can pass content blocks near-as-is.
let private toAnthropicMessages (entries: Log.Entry[]) : Anthropic.ProviderMessage[] =
    let out = ResizeArray<Anthropic.ProviderMessage>()
    for e in entries do
        match e with
        | Log.Message (_, _, role, _, content, _, _) ->
            let roleStr = Log.roleStr role
            if roleStr = "user" || roleStr = "assistant" then
                out.Add { Role = roleStr; Content = content }
        | Log.ToolResult (_, _, callId, isError, content, _, _) ->
            let block =
                buildElement (fun w ->
                    w.WriteStartObject()
                    w.WriteString("type", "tool_result")
                    w.WriteString("tool_use_id", callId)
                    w.WriteString("content", content)
                    if isError then w.WriteBoolean("is_error", true)
                    w.WriteEndObject())
            out.Add { Role = "user"; Content = [| block |] }
        | _ -> ()
    out.ToArray()

// For Groq (OpenAI-compat): flatten content blocks to text; tool_use becomes tool_calls.
let private toGroqMessages (entries: Log.Entry[]) : Groq.GroqMsg[] =
    let out = ResizeArray<Groq.GroqMsg>()
    for e in entries do
        match e with
        | Log.Message (_, _, role, _, content, _, _) ->
            let roleS = Log.roleStr role
            if roleS = "user" then
                let text =
                    content
                    |> Array.choose (fun b ->
                        match getString b "type" with
                        | Some "text" -> getString b "text"
                        | Some "tool_result" -> getString b "content"
                        | _ -> None)
                    |> String.concat "\n"
                out.Add { Role = "user"; Content = Some text; ToolCalls = [||]; ToolCallId = None }
            elif roleS = "assistant" then
                let text =
                    content
                    |> Array.choose (fun b ->
                        match getString b "type" with
                        | Some "text" -> getString b "text"
                        | _ -> None)
                    |> String.concat ""
                let toolCalls =
                    content
                    |> Array.choose (fun b ->
                        match getString b "type" with
                        | Some "tool_use" ->
                            let id = getString b "id" |> Option.defaultValue ""
                            let name = getString b "name" |> Option.defaultValue ""
                            let input =
                                match tryGet b "input" with
                                | Some v -> elementToString v
                                | None -> "{}"
                            Some (id, name, input)
                        | _ -> None)
                out.Add { Role = "assistant"; Content = (if text = "" then None else Some text); ToolCalls = toolCalls; ToolCallId = None }
        | Log.ToolResult (_, _, callId, _isError, content, _, _) ->
            out.Add { Role = "tool"; Content = Some content; ToolCalls = [||]; ToolCallId = Some callId }
        | _ -> ()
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
let private toolsForProvider (reg: Registry.Registry) : Anthropic.ToolSpec[] =
    Registry.values reg
    |> Array.map (fun t ->
        { Anthropic.ToolSpec.Name = t.Name
          Description = t.Description
          InputSchema = t.InputSchema })

// Build the system prompt including tasks + manifest.
let buildSystemPrompt (spec: AgentSpec) (ctx: LoopCtx) (manifest: string) : string =
    let taskBlock = Task.renderActiveForPrompt ctx.SessionId
    let branch = Git.currentBranch ctx.Cwd
    renderSystemPrompt spec ctx.Cwd branch taskBlock manifest

// Run one streaming turn. Returns (accumulated assistant content blocks, stop_reason).
// Tool execution happens inline when blocks finalize; we also log tool_use + tool_result to JSONL.
let private runOneStream
        (spec: AgentSpec)
        (ctx: LoopCtx)
        (systemPrompt: string)
        (history: Log.Entry[])
        (cancel: CancellationToken)
        : Async<JsonElement[] * string> = async {
    let! ctok = Async.CancellationToken
    let linkedCts = CancellationTokenSource.CreateLinkedTokenSource(ctok, cancel)

    let ui = ctx.Ui

    // Accumulate content blocks as they finalize.
    let assistantBlocks = ResizeArray<JsonElement>()
    // Partial tool-use state by call_id.
    let toolInputBuf = System.Collections.Generic.Dictionary<string, StringBuilder>()
    let toolName = System.Collections.Generic.Dictionary<string, string>()
    let mutable currentText = StringBuilder()
    let mutable stopReason = "end_turn"

    let flushText () =
        if currentText.Length > 0 then
            let txt = currentText.ToString()
            let block =
                buildElement (fun w ->
                    w.WriteStartObject()
                    w.WriteString("type", "text")
                    w.WriteString("text", txt)
                    w.WriteEndObject())
            assistantBlocks.Add block
            currentText.Clear() |> ignore

    let processDelta (d: Anthropic.Delta) =
        match d with
        | Anthropic.TextDelta t ->
            currentText.Append t |> ignore
            ui.EmitChunk t
        | Anthropic.ToolUseStart (cid, name) ->
            toolInputBuf.[cid] <- StringBuilder()
            toolName.[cid] <- name
            ui.EmitChunk (Tui.grey (sprintf "\n[tool] %s(" name))
        | Anthropic.ToolUseDelta (cid, partial) ->
            match toolInputBuf.TryGetValue cid with
            | true, sb ->
                sb.Append partial |> ignore
                ui.EmitChunk (Tui.grey partial)
            | _ -> ()
        | Anthropic.ToolUseStop cid ->
            ui.EmitChunk (Tui.grey ")\n")
            flushText ()
            let raw = match toolInputBuf.TryGetValue cid with
                        | true, sb -> sb.ToString()
                        | _ -> "{}"
            let input =
                try jsonString (if raw = "" then "{}" else raw)
                with _ -> jsonString "{}"
            let name = toolName.[cid]
            // Assistant block (tool_use)
            let block =
                buildElement (fun w ->
                    w.WriteStartObject()
                    w.WriteString("type", "tool_use")
                    w.WriteString("id", cid)
                    w.WriteString("name", name)
                    w.WritePropertyName "input"
                    input.WriteTo w
                    w.WriteEndObject())
            assistantBlocks.Add block
        | Anthropic.Thinking t ->
            ui.EmitChunk (Tui.grey t)
        | Anthropic.MessageStop (r, _, _, _) ->
            flushText ()
            stopReason <- r
        | Anthropic.StreamError msg ->
            flushText ()
            ui.EmitLine (Tui.red (sprintf "[stream error] %s" msg))
            stopReason <- "error"

    // Start the stream.
    let messages = history
    let toolSpecs = toolsForProvider spec.Tools

    match spec.Provider with
    | Anthropic ->
        let req: Anthropic.StreamRequest = {
            Model = spec.Model
            MaxTokens = 4096
            System = systemPrompt
            Messages = toAnthropicMessages messages
            Tools = toolSpecs
        }
        let src = Anthropic.stream req linkedCts.Token
        let enum = src.GetAsyncEnumerator linkedCts.Token
        try
            let mutable continueLoop = true
            while continueLoop do
                let! has = enum.MoveNextAsync().AsTask() |> Async.AwaitTask
                if not has then continueLoop <- false
                else processDelta enum.Current
        finally
            enum.DisposeAsync().AsTask().Wait()
    | Groq ->
        let req: Groq.StreamRequest = {
            Model = spec.Model
            System = systemPrompt
            Messages = toGroqMessages messages
            Tools = toolSpecs
        }
        let src = Groq.stream req linkedCts.Token
        let enum = src.GetAsyncEnumerator linkedCts.Token
        try
            let mutable continueLoop = true
            while continueLoop do
                let! has = enum.MoveNextAsync().AsTask() |> Async.AwaitTask
                if not has then continueLoop <- false
                else processDelta enum.Current
        finally
            enum.DisposeAsync().AsTask().Wait()

    flushText ()
    return assistantBlocks.ToArray(), stopReason
}

// The top-level agent step: user submitted text, run until end_turn.
// Returns the final assistant text (useful for sub-agents).
let runAgent
        (spec: AgentSpec)
        (ctx: LoopCtx)
        (userText: string option)  // None if re-entering after delegate
        (cancel: CancellationToken)
        : Async<string> = async {

    let ui = ctx.Ui
    let writer = ctx.Writer

    // Append user message if provided.
    match userText with
    | Some txt when not (String.IsNullOrWhiteSpace txt) ->
        let block =
            buildElement (fun w ->
                w.WriteStartObject()
                w.WriteString("type", "text")
                w.WriteString("text", txt)
                w.WriteEndObject())
        writer.Append (Log.Message(Ulid.create(), Time.nowIso(), Log.UserRole, kindStr spec.Kind, [| block |], None, None))
    | _ -> ()

    let mutable finalText = ""
    let mutable keepLooping = true

    while keepLooping do
        // Reload history + safe buffer from disk.
        let rawEntries = Log.readAll (Paths.sessionJsonl ctx.SessionId)
        // Filter to this agent's conversation only. Sub-agent entries are tagged differently.
        let allEntries = filterForAgent (kindStr spec.Kind) rawEntries
        let startIdx, endIdx = sliceBufferByBudget allEntries ctx.ContextWindow
        let buffer = allEntries.[startIdx .. endIdx - 1]
        let manifest = ReadHistory.buildManifest allEntries startIdx
        let manifestText = ReadHistory.manifestText manifest
        let systemPrompt = buildSystemPrompt spec ctx manifestText

        ui.UpdateStatus (fun s -> { s with Agent = kindStr spec.Kind; Model = spec.Model; Activity = "streaming" })
        ui.EmitLine (Tui.cyan (sprintf "[%s]" (kindStr spec.Kind)))

        let! blocks, stopReason = runOneStream spec ctx systemPrompt buffer cancel

        // Persist assistant message entry.
        if blocks.Length > 0 then
            writer.Append (Log.Message(Ulid.create(), Time.nowIso(), Log.AssistantRole, kindStr spec.Kind, blocks, None, Some stopReason))

        // Gather text content for return value.
        finalText <-
            blocks
            |> Array.choose (fun b ->
                match getString b "type" with
                | Some "text" -> getString b "text"
                | _ -> None)
            |> String.concat ""

        // If any tool_use blocks, execute them and continue the loop.
        let toolUses =
            blocks
            |> Array.choose (fun b ->
                match getString b "type" with
                | Some "tool_use" ->
                    let id = getString b "id" |> Option.defaultValue ""
                    let name = getString b "name" |> Option.defaultValue ""
                    let input =
                        match tryGet b "input" with
                        | Some v -> v
                        | None -> jsonString "{}"
                    Some (id, name, input)
                | _ -> None)

        if toolUses.Length = 0 || stopReason = "end_turn" && toolUses.Length = 0 then
            keepLooping <- false
        else
            for (callId, name, input) in toolUses do
                // Log the tool_use entry.
                writer.Append (Log.ToolUse(Ulid.create(), Time.nowIso(), callId, name, input, kindStr spec.Kind))
                ui.UpdateStatus (fun s -> { s with Activity = sprintf "%s(...)" name })
                // Execute — either override (for delegate) or registered tool.
                let result =
                    let mutable overridden : ToolResult option = None
                    let res = ctx.OverrideTool name input (fun r -> overridden <- Some r)
                    match res with
                    | Some r -> r
                    | None ->
                        match Registry.tryFind spec.Tools name with
                        | None -> fail (sprintf "tool not found: %s" name)
                        | Some tool ->
                            try tool.Run input (fun line -> ui.EmitLine (Tui.grey ("  " + line)))
                            with ex -> fail (sprintf "%s: %s" name ex.Message)
                // Render summary.
                let summary = renderResultForTui result
                ui.EmitLine (
                    (if result.IsError then Tui.red "[err] " else Tui.green "[ok] ")
                    + Tui.grey (sprintf "%s → %d bytes" name result.OriginalBytes))
                if summary.Length > 0 then
                    ui.EmitLine (Tui.grey summary)
                // Persist tool_result entry.
                writer.Append (Log.ToolResult(
                                Ulid.create(), Time.nowIso(),
                                callId, result.IsError, result.Content,
                                result.Truncated, result.OriginalBytes))
            // loop continues — re-request with updated history.
            ()

    ui.UpdateStatus (fun s -> { s with Activity = "idle" })
    return finalText
}
