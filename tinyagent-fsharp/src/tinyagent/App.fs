module Tinyagent.App

open System
open System.IO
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
    Resume: string option    // Some "last" | Some id | None
    DebugPrompt: string option
    NoTui: bool
    FirstPrompt: string option   // when --no-tui + prompt positional
    ContextWindow: int option    // override for smoke tests
}

let parseArgs (argv: string[]) : ParsedArgs =
    let mutable p = {
        Agent = Coder
        Resume = None
        DebugPrompt = None
        NoTui = false
        FirstPrompt = None
        ContextWindow = None
    }
    let mutable i = 0
    while i < argv.Length do
        let a = argv.[i]
        match a with
        | "--agent" ->
            i <- i + 1
            let k = kindOfStr argv.[i] |> Option.defaultValue Coder
            p <- { p with Agent = k }
        | "--resume" ->
            i <- i + 1
            p <- { p with Resume = Some argv.[i] }
        | "--debug-prompt" ->
            i <- i + 1
            p <- { p with DebugPrompt = Some argv.[i] }
        | "--no-tui" ->
            p <- { p with NoTui = true }
        | "--prompt" ->
            i <- i + 1
            p <- { p with FirstPrompt = Some argv.[i] }
        | "--context-window" ->
            i <- i + 1
            p <- { p with ContextWindow = Some (int argv.[i]) }
        | _ ->
            ()
        i <- i + 1
    p

// Run `--debug-prompt` path and exit.
let runDebugPrompt (prompt: string) : int =
    let model =
        Environment.GetEnvironmentVariable "TINYAGENT_DEBUG_MODEL"
        |> Option.ofObj
        |> Option.defaultValue "claude-opus-4-7"
    try
        let resp = Anthropic.debugPrompt model prompt |> Async.AwaitTask |> Async.RunSynchronously
        eprintfn "%s" resp
        0
    with ex ->
        eprintfn "debug-prompt failed: %s" ex.Message
        1

// Resolve a session id: new or resume.
let resolveSessionId (args: ParsedArgs) : string * bool =
    match args.Resume with
    | Some "last" ->
        match Log.findLastSessionId () with
        | Some id -> id, true
        | None -> Ulid.create(), false
    | Some id -> id, true
    | None -> Ulid.create(), false

let private defaultModelFor = function
    | Explorer -> defaultExplorerModel
    | Planner  -> defaultPlannerModel
    | Coder    -> defaultCoderModel

// Replay a session's entries into the TUI scrollback. Light formatting.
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
        | _ -> ()

// Simple "fake" Ui for headless mode. Writes plain text to stdout.
let private mkHeadlessUi () : Tui.Ui =
    let print (s: string) = Console.Out.Write s; Console.Out.Flush()
    let println (s: string) = print s; print "\n"
    {
        Rows = 0; Cols = 0
        Post = fun _ -> ()
        EmitLine = fun s -> println s
        EmitChunk = fun s -> print s
        UpdateStatus = fun _ -> ()
        ReadInput = fun _ -> Tui.Exit
        Shutdown = fun () -> ()
    }

let private buildOverride
        (runSubAgent: string -> string -> CancellationToken -> Async<string>) =
    fun (name: string) (input: System.Text.Json.JsonElement) (_out: ToolResult -> unit) ->
        if name <> "delegate" then None
        else
            match Delegate.parse input with
            | Error msg -> Some (fail msg)
            | Ok (subKind, brief) ->
                try
                    let summary = Async.RunSynchronously(runSubAgent subKind brief CancellationToken.None)
                    Some (ok summary)
                with ex ->
                    Some (fail (sprintf "delegate error: %s" ex.Message))

// Core session driver.
let runApp (args: ParsedArgs) (ui: Tui.Ui) : int =
    let cwd = Environment.CurrentDirectory
    let sessionId, isResume = resolveSessionId args

    Paths.ensureSessionsDir ()
    let logPath = Paths.sessionJsonl sessionId
    use writer = new Log.Writer(logPath)

    let coder    = buildCoder    sessionId Delegate.tool
    let planner  = buildPlanner  sessionId Delegate.tool
    let explorer = buildExplorer sessionId

    let ctxWindow = args.ContextWindow |> Option.defaultValue Loop.defaultContextWindow

    let makeCtx () : Loop.LoopCtx =
        {
            SessionId = sessionId
            Cwd = cwd
            Ui = ui
            Writer = writer
            ContextWindow = ctxWindow
            OverrideTool = fun _ _ _ -> None
        }

    ui.UpdateStatus (fun s ->
        { s with Cwd = cwd
                 Agent = kindStr args.Agent
                 Model = defaultModelFor args.Agent })
    ui.EmitLine (Tui.dim (sprintf "tinyagent-fsharp · session %s · %s" sessionId (if isResume then "resumed" else "new")))
    ui.EmitLine (Tui.dim (sprintf "log: %s" logPath))

    if not isResume then
        writer.Append (Log.SessionStart(
                        Ulid.create(), Time.nowIso(),
                        cwd, kindStr args.Agent, defaultModelFor args.Agent))
    else
        let entries = Log.readAll logPath
        replayInto ui entries

    let mutable activeAgent = args.Agent

    let rec runSub (subKindStr: string) (brief: string) (ct: CancellationToken) : Async<string> = async {
        match kindOfStr subKindStr with
        | None -> return "delegate: unknown agent " + subKindStr
        | Some subKind ->
            let parent = activeAgent
            activeAgent <- subKind
            writer.Append (Log.DelegateStart(Ulid.create(), Time.nowIso(), kindStr parent, kindStr subKind, brief))
            ui.EmitLine (Tui.yellow (sprintf "↳ delegate %s → %s" (kindStr parent) (kindStr subKind)))
            let spec =
                match subKind with
                | Explorer -> explorer
                | Planner  -> planner
                | Coder    -> coder
            let ctx = { makeCtx() with OverrideTool = buildOverride runSub }
            let! summary = Loop.runAgent spec ctx (Some brief) ct
            writer.Append (Log.DelegateEnd(Ulid.create(), Time.nowIso(), "", summary))
            ui.EmitLine (Tui.yellow (sprintf "↲ %s returned" (kindStr subKind)))
            activeAgent <- parent
            ui.UpdateStatus (fun s -> { s with Agent = kindStr parent })
            return summary
    }

    let specFor () =
        match activeAgent with
        | Explorer -> explorer
        | Planner  -> planner
        | Coder    -> coder

    let runTurn (text: string) =
        let ctx = { makeCtx() with OverrideTool = buildOverride runSub }
        use cts = new CancellationTokenSource()
        let cancelWatcher = task {
            while not cts.IsCancellationRequested do
                if Console.KeyAvailable then
                    let ki = Console.ReadKey true
                    if ki.Key = ConsoleKey.Escape then cts.Cancel()
                do! Task.Delay 40
        }
        try
            let _ = Async.RunSynchronously (Loop.runAgent (specFor()) ctx (Some text) cts.Token)
            ()
        with
        | :? OperationCanceledException -> ui.EmitLine (Tui.yellow "[cancelled]")
        | ex -> ui.EmitLine (Tui.red (sprintf "[error] %s" ex.Message))
        cts.Cancel()
        try cancelWatcher.Wait 100 |> ignore with _ -> ()

    match args.FirstPrompt with
    | Some prompt ->
        runTurn prompt
    | None ->
        let mutable loop = true
        while loop do
            match ui.ReadInput CancellationToken.None with
            | Tui.Submit text when text.StartsWith "/" ->
                match text.Trim() with
                | "/coder"    -> activeAgent <- Coder;    ui.UpdateStatus (fun s -> { s with Agent = "coder";    Model = defaultCoderModel })
                | "/planner"  -> activeAgent <- Planner;  ui.UpdateStatus (fun s -> { s with Agent = "planner";  Model = defaultPlannerModel })
                | "/explorer" -> activeAgent <- Explorer; ui.UpdateStatus (fun s -> { s with Agent = "explorer"; Model = defaultExplorerModel })
                | "/quit" | "/exit" -> loop <- false
                | other -> ui.EmitLine (Tui.yellow (sprintf "unknown command: %s" other))
            | Tui.Submit text ->
                ui.EmitLine (Tui.bold "> " + text)
                runTurn text
            | Tui.Cancel -> ()
            | Tui.Exit -> loop <- false
            | Tui.Resize -> ()

    // Save meta on exit.
    let metaInit =
        match Meta.load sessionId with
        | Some m -> m
        | None -> Meta.empty sessionId cwd (kindStr activeAgent) (defaultModelFor activeAgent)
    let entries = Log.readAll logPath
    let updated = { metaInit with
                      UpdatedAt = Time.nowIso()
                      LastAgent = kindStr activeAgent
                      EntryCount = entries.Length }
    Meta.save updated
    0

let runInteractive (args: ParsedArgs) : int =
    if args.NoTui then
        let ui = mkHeadlessUi ()
        runApp args ui
    else
        let cwd = Environment.CurrentDirectory
        let ui = Tui.start cwd
        let code =
            try runApp args ui
            with ex ->
                ui.EmitLine (Tui.red (sprintf "fatal: %s" ex.Message))
                1
        ui.Shutdown ()
        printfn ""
        code
