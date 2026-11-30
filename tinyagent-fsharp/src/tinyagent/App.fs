module Tinyagent.App

open System
open System.Text.RegularExpressions
open System.Threading
open System.Threading.Tasks
open Tinyagent.Common
open Tinyagent.Providers
open Tinyagent.Providers.Json
open Tinyagent.Session
open Tinyagent.Tools
open Tinyagent.Tools.Types
open Tinyagent.Agents
open Tinyagent.Agents.Spec

type ParsedArgs = {
    Agent: AgentKind
    Resume: string option        // Some "last" | Some id | None
    DebugPrompt: string option
    Prompt: string option        // headless single turn
    NoTui: bool
    ContextWindow: int option    // overrides TINYAGENT_CONTEXT_WINDOW
}

let parseArgs (argv: string[]) : Result<ParsedArgs, string> =
    let rec go (p: ParsedArgs) args =
        match args with
        | [] -> Ok p
        | "--agent" :: k :: rest ->
            match kindOfStr k with
            | Some kind -> go { p with Agent = kind } rest
            | None -> Error (sprintf "--agent %s: expected explorer, planner or coder" k)
        | "--resume" :: id :: rest -> go { p with Resume = Some id } rest
        | "--debug-prompt" :: text :: rest -> go { p with DebugPrompt = Some text } rest
        | "--prompt" :: text :: rest -> go { p with Prompt = Some text } rest
        | "--no-tui" :: rest -> go { p with NoTui = true } rest
        | "--context-window" :: n :: rest ->
            match Int32.TryParse n with
            | true, v when v > 0 -> go { p with ContextWindow = Some v } rest
            | _ -> Error (sprintf "--context-window %s: expected a positive integer" n)
        | flag :: [] when flag.StartsWith "--" -> Error (sprintf "%s: missing value" flag)
        | _ :: rest -> go p rest
    go { Agent = Coder; Resume = None; DebugPrompt = None; Prompt = None; NoTui = false; ContextWindow = None }
       (List.ofArray argv)

// Provider + model for every agent, resolved once at startup. Keys are not
// read here; they are read at the first request to each provider.
type Resolved = AgentKind -> Wire.Format * string

let resolveAll () : Result<Resolved, string> =
    let pick kind = Spec.resolve kind |> Result.map (fun r -> kind, r)
    match pick Explorer, pick Planner, pick Coder with
    | Ok e, Ok p, Ok c ->
        let table = Map.ofList [ e; p; c ]
        Ok (fun kind -> table.[kind])
    | Error m, _, _ | _, Error m, _ | _, _, Error m -> Error m

// How a headless turn ended; maps 1:1 onto the exit code.
type TurnOutcome =
    | Finished of stopReason: string
    | Cancelled
    | Failed of string
    | KeyMissing of variable: string

let exitCode = function
    | Finished "end_turn" -> 0
    | Finished _ | Cancelled | Failed _ -> 1
    | KeyMissing _ -> 2

let private missingKeyMessage var = sprintf "%s is not set" var

// --debug-prompt: one non-streaming request to the coder's provider/model,
// with tools, raw JSON on stderr.
let runDebugPrompt (resolved: Resolved) (prompt: string) : int =
    let sessionId = Ulid.create ()
    let coder = buildCoder (resolved Coder) sessionId Delegate.tool
    let block =
        buildElement (fun w ->
            w.WriteStartObject()
            w.WriteString("type", "text")
            w.WriteString("text", prompt)
            w.WriteEndObject())
    let req : Wire.Request = {
        Model = coder.Model
        System = Loop.buildSystemPrompt coder sessionId Environment.CurrentDirectory ""
        Turns = [| Wire.User [| block |] |]
        Tools = Loop.toolsForProvider coder.Tools
    }
    try
        match (Provider.complete coder.Provider req).GetAwaiter().GetResult() with
        | Ok body ->
            eprintfn "%s" body
            0
        | Error body ->
            eprintfn "%s" body
            1
    with
    | Wire.MissingKey var ->
        eprintfn "debug-prompt: %s" (missingKeyMessage var)
        2
    | ex ->
        eprintfn "debug-prompt failed: %s" ex.Message
        1

let resolveSessionId (args: ParsedArgs) : string * bool =
    match args.Resume with
    | Some "last" ->
        match Log.findLastSessionId () with
        | Some id -> id, true
        | None -> Ulid.create(), false
    | Some id -> id, true
    | None -> Ulid.create(), false

// Replay a session's entries into the scrollback. Light formatting.
let private replayInto (ui: Tui.Ui) (entries: Log.Entry[]) =
    for e in entries do
        match e with
        | Log.SessionStart (_, _, cwd, agent, model) ->
            ui.EmitLine (Tui.dim (sprintf "[session resumed · %s · %s · %s]" (Paths.homeShorten cwd) agent model))
        | Log.Message (_, _, role, agent, content, _, _) ->
            let prefix =
                match role with
                | Log.UserRole -> Tui.bold "> "
                | Log.AssistantRole -> Tui.cyan (sprintf "[%s] " agent)
                | Log.SystemRole -> Tui.dim "[system] "
            let text =
                content
                |> Array.choose (fun b ->
                    match getString b "type" with
                    | Some "text" -> getString b "text"
                    | Some "tool_use" ->
                        let n = getString b "name" |> Option.defaultValue "?"
                        Some (Tui.grey (sprintf "\n  [tool_use %s]" n))
                    | _ -> None)
                |> String.concat ""
            if text <> "" then ui.EmitLine (prefix + text)
        | Log.ToolResult (_, _, callId, isError, content, _, _) ->
            let preview = if content.Length > 200 then content.Substring(0, 200) + "…" else content
            let tag = if isError then Tui.red "[err]" else Tui.green "[ok]"
            ui.EmitLine (Tui.grey (sprintf "  %s tool_result call=%s %s" tag callId preview))
        | Log.ToolUse _ | Log.DelegateStart _ | Log.DelegateEnd _ -> ()

// Headless Ui: plain text to stdout, ANSI colour stripped, no terminal changes.
let private mkHeadlessUi () : Tui.Ui =
    let ansi = Regex("\x1b\\[[0-9;]*m", RegexOptions.Compiled)
    let print (s: string) = Console.Out.Write (ansi.Replace(s, "")); Console.Out.Flush()
    {
        Rows = 0; Cols = 0
        Post = fun _ -> ()
        EmitLine = fun s -> print s; print "\n"
        EmitChunk = print
        UpdateStatus = fun _ -> ()
        ReadInput = fun _ -> Tui.Exit
        Shutdown = fun () -> ()
    }

// `delegate` interception: run the sub-agent, hand its final text back.
// A missing key is not a tool error; it aborts the whole turn.
let private buildOverride
        (runSubAgent: string -> string -> string -> CancellationToken -> Async<string>) =
    fun (callId: string) (name: string) (input: System.Text.Json.JsonElement) ->
        if name <> "delegate" then None
        else
            match Delegate.parse input with
            | Error msg -> Some (fail msg)
            | Ok (subKind, brief) ->
                try
                    Some (ok (Async.RunSynchronously(runSubAgent callId subKind brief CancellationToken.None)))
                with
                | Wire.MissingKey _ -> reraise ()
                | ex -> Some (fail (sprintf "delegate error: %s" ex.Message))

// Core session driver. `headless` = the --prompt entrypoint: one turn, exit.
let runApp (args: ParsedArgs) (resolved: Resolved) (ui: Tui.Ui) : int =
    let cwd = Environment.CurrentDirectory
    let sessionId, isResume = resolveSessionId args
    let headless = args.Prompt.IsSome

    Paths.ensureSessionsDir ()
    let logPath = Paths.sessionJsonl sessionId
    use writer = new Log.Writer(logPath)

    let specs =
        Map.ofList [
            Coder,    buildCoder    (resolved Coder)    sessionId Delegate.tool
            Planner,  buildPlanner  (resolved Planner)  sessionId Delegate.tool
            Explorer, buildExplorer (resolved Explorer) sessionId
        ]
    let modelOf kind = specs.[kind].Model

    let ctxWindow = args.ContextWindow |> Option.defaultWith Loop.contextWindowFromEnv

    ui.UpdateStatus (fun s ->
        { s with Cwd = cwd; Agent = kindStr args.Agent; Model = modelOf args.Agent; TokensBudget = ctxWindow })
    if headless then
        eprintfn "session: %s" logPath
    else
        ui.EmitLine (Tui.dim (sprintf "tinyagent-fsharp · session %s · %s" sessionId (if isResume then "resumed" else "new")))
        ui.EmitLine (Tui.dim (sprintf "log: %s" logPath))

    if not isResume then
        writer.Append (Log.SessionStart(Ulid.create(), Time.nowIso(), cwd, kindStr args.Agent, modelOf args.Agent))
    elif not headless then
        replayInto ui (Log.readAll logPath)

    let mutable activeAgent = args.Agent

    let rec runSub (callId: string) (subKindStr: string) (brief: string) (ct: CancellationToken) : Async<string> = async {
        match kindOfStr subKindStr with
        | None -> return "delegate: unknown agent " + subKindStr
        | Some subKind ->
            let parent = activeAgent
            activeAgent <- subKind
            writer.Append (Log.DelegateStart(Ulid.create(), Time.nowIso(), kindStr parent, kindStr subKind, brief))
            ui.EmitLine (Tui.yellow (sprintf "↳ delegate %s → %s" (kindStr parent) (kindStr subKind)))
            let ctx = { makeCtx () with OverrideTool = buildOverride runSub }
            try
                let! summary, _ = Loop.runAgent specs.[subKind] ctx (Some brief) ct
                writer.Append (Log.DelegateEnd(Ulid.create(), Time.nowIso(), callId, summary))
                ui.EmitLine (Tui.yellow (sprintf "↲ %s returned" (kindStr subKind)))
                return summary
            finally
                activeAgent <- parent
                ui.UpdateStatus (fun s -> { s with Agent = kindStr parent; Model = modelOf parent })
        }
    and makeCtx () : Loop.LoopCtx =
        { SessionId = sessionId
          Cwd = cwd
          Ui = ui
          Writer = writer
          ContextWindow = ctxWindow
          OverrideTool = fun _ _ _ -> None }

    let runTurn (text: string) : TurnOutcome =
        let ctx = { makeCtx () with OverrideTool = buildOverride runSub }
        use cts = new CancellationTokenSource()
        // Esc cancels the in-flight stream. Only when a real console is attached.
        let cancelWatcher =
            if headless || Console.IsInputRedirected then Task.CompletedTask
            else
                task {
                    while not cts.IsCancellationRequested do
                        if Console.KeyAvailable && (Console.ReadKey true).Key = ConsoleKey.Escape then cts.Cancel()
                        do! Task.Delay 40
                } :> Task
        let outcome =
            try
                let _, stop = Async.RunSynchronously (Loop.runAgent specs.[activeAgent] ctx (Some text) cts.Token)
                Finished stop
            with
            | Wire.MissingKey var -> KeyMissing var
            | :? OperationCanceledException -> Cancelled
            | ex -> Failed ex.Message
        cts.Cancel()
        try cancelWatcher.Wait 100 |> ignore with _ -> ()
        match outcome with
        | Finished _ -> ()
        | Cancelled -> ui.EmitLine (Tui.yellow "[cancelled]")
        | Failed msg -> ui.EmitLine (Tui.red (sprintf "[error] %s" msg))
        | KeyMissing var -> ui.EmitLine (Tui.red (sprintf "[error] %s" (missingKeyMessage var)))
        outcome

    let switchTo kind =
        activeAgent <- kind
        ui.UpdateStatus (fun s -> { s with Agent = kindStr kind; Model = modelOf kind })

    let code =
        match args.Prompt with
        | Some prompt ->
            match runTurn prompt with
            | KeyMissing var as o ->
                eprintfn "tinyagent: %s" (missingKeyMessage var)
                exitCode o
            | o -> exitCode o
        | None ->
            let mutable loop = true
            while loop do
                match ui.ReadInput CancellationToken.None with
                | Tui.Submit text when text.StartsWith "/" ->
                    match text.Trim() with
                    | "/coder"    -> switchTo Coder
                    | "/planner"  -> switchTo Planner
                    | "/explorer" -> switchTo Explorer
                    | "/quit" | "/exit" -> loop <- false
                    | other -> ui.EmitLine (Tui.yellow (sprintf "unknown command: %s" other))
                | Tui.Submit text ->
                    ui.EmitLine (Tui.bold "> " + text)
                    runTurn text |> ignore
                | Tui.Cancel | Tui.Resize -> ()
                | Tui.Exit -> loop <- false
            0

    // Refresh the derived .meta.json cache (reconstructable from the log).
    let meta =
        Meta.load sessionId
        |> Option.defaultWith (fun () -> Meta.empty sessionId cwd (kindStr activeAgent) (modelOf activeAgent))
    Meta.save { meta with
                  UpdatedAt = Time.nowIso()
                  LastAgent = kindStr activeAgent
                  LastModel = modelOf activeAgent
                  EntryCount = (Log.readAll logPath).Length }
    code

let run (args: ParsedArgs) (resolved: Resolved) : int =
    if args.NoTui || args.Prompt.IsSome then
        runApp args resolved (mkHeadlessUi ())
    else
        let ui = Tui.start Environment.CurrentDirectory
        let code =
            try runApp args resolved ui
            with ex ->
                ui.EmitLine (Tui.red (sprintf "fatal: %s" ex.Message))
                1
        ui.Shutdown ()
        printfn ""
        code
