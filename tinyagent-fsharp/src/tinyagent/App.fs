module Tinyagent.App

open System
open System.IO
open System.Runtime.InteropServices
open System.Threading
open Tinyagent.Common
open Tinyagent.Providers
open Tinyagent.Providers.Json
open Tinyagent.Session
open Tinyagent.Tools
open Tinyagent.Tools.Types
open Tinyagent.Agents
open Tinyagent.Agents.Spec

type Mode =
    | Interactive
    | Headless of prompt: string        // --prompt
    | DebugPrompt of text: string       // --debug-prompt
    | Help

type ParsedArgs = {
    Mode: Mode
    Agent: AgentKind option             // --agent; startup-only
    Resume: string option               // Some "last" | Some id
    ContextWindow: int option           // overrides TINYAGENT_CONTEXT_WINDOW
}

let usage = """usage: tinyagent-fsharp [--agent explorer|planner|coder] [--resume <id|last>]
                        [--prompt <text>] [--debug-prompt <text>] [--context-window <n>]

  (no flags)            interactive REPL in the coder agent
  --agent <kind>        the session's agent (fixed for the session's life)
  --prompt <text>       run one headless turn, print `session: <path>` to stderr
  --resume <id|last>    continue a session with its own agent (interactive, or with --prompt)
  --debug-prompt <text> one non-streaming request to the coder's model, raw JSON on stderr
  --context-window <n>  override TINYAGENT_CONTEXT_WINDOW (track extra)

REPL commands: /help; /exit, /quit (or Ctrl-D) quit.
Ctrl-C cancels a running request or tool; at the prompt it clears the line."""

let commandHelp = "/help\n/exit\n/quit"

let parseArgs (argv: string[]) : Result<ParsedArgs, string> =
    let rec go (p: ParsedArgs) args =
        match args with
        | [] -> Ok p
        | ("--help" | "-h") :: _ -> Ok { p with Mode = Help }
        | "--agent" :: k :: rest ->
            match kindOfStr k with
            | Some kind -> go { p with Agent = Some kind } rest
            | None -> Error (sprintf "--agent %s: expected explorer, planner or coder" k)
        | "--resume" :: id :: rest -> go { p with Resume = Some id } rest
        | "--prompt" :: text :: rest -> go { p with Mode = Headless text } rest
        | "--debug-prompt" :: text :: rest -> go { p with Mode = DebugPrompt text } rest
        | "--context-window" :: n :: rest ->
            match Int32.TryParse n with
            | true, v when v > 0 -> go { p with ContextWindow = Some v } rest
            | _ -> Error (sprintf "--context-window %s: expected a positive integer" n)
        | [ ("--agent" | "--resume" | "--prompt" | "--debug-prompt" | "--context-window") as flag ] ->
            Error (sprintf "%s: missing value" flag)
        | other :: _ -> Error (sprintf "unknown argument: %s (try --help)" other)
    go { Mode = Interactive; Agent = None; Resume = None; ContextWindow = None } (List.ofArray argv)

// Provider + model for every agent, resolved once at startup.
type Resolved = AgentKind -> Wire.Format * string

let resolveAll () : Result<Resolved, string> =
    let pick kind = Spec.resolve kind |> Result.map (fun r -> kind, r)
    match pick Explorer, pick Planner, pick Coder with
    | Ok e, Ok p, Ok c ->
        let table = Map.ofList [ e; p; c ]
        Ok (fun kind -> table.[kind])
    | Error m, _, _ | _, Error m, _ | _, _, Error m -> Error m

// Every provider any agent resolves to, so a missing explorer key fails the
// turn up front instead of mid-delegate.
let private missingKey (resolved: Resolved) =
    Wire.missingKey [ for k in [ Explorer; Planner; Coder ] -> fst (resolved k) ]

let private notSet var = sprintf "tinyagent: %s is not set" var

// ---------------------------------------------------------------------------
// --debug-prompt

let runDebugPrompt (resolved: Resolved) (prompt: string) : int =
    let fmt, _ = resolved Coder
    match Wire.missingKey [ fmt ] with
    | Some var ->
        Term.err (notSet var)
        2
    | None ->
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
            MaxTokens = Wire.debugMaxOutputTokens
        }
        try
            match (Provider.complete fmt req).GetAwaiter().GetResult() with
            | Ok body -> Term.err body; 0
            | Error body -> Term.err body; 1
        with ex ->
            Term.err (sprintf "debug-prompt failed: %s" ex.Message)
            1

// ---------------------------------------------------------------------------
// Sessions

type Session = { Id: string; Path: string; Cwd: string; Agent: AgentKind; IsResume: bool }

// A new session, or the one named by --resume. A resumed session keeps its
// own agent (from session_start; --agent naming another one is a usage
// error) and chdirs into its recorded cwd when that still exists.
let openSession (args: ParsedArgs) : Result<Session, string> =
    let resume id =
        let path = Paths.sessionJsonl id
        if not (File.Exists path) then Error (sprintf "--resume %s: no such session (%s)" id path)
        else
            let recordedCwd, agent =
                Log.readAll path
                |> Array.tryPick (function Log.SessionStart (_, _, cwd, _, agent, _) -> Some (cwd, agent) | _ -> None)
                |> Option.defaultValue ("", "coder")
            let agent = kindOfStr agent |> Option.defaultValue Coder
            match args.Agent with
            | Some requested when requested <> agent ->
                Error (sprintf "--agent %s: session %s runs the %s agent (agents are fixed per session)" (kindStr requested) id (kindStr agent))
            | _ ->
                let cwd =
                    if recordedCwd <> "" && Directory.Exists recordedCwd then
                        Directory.SetCurrentDirectory recordedCwd
                        recordedCwd
                    else
                        Term.err (sprintf "tinyagent: warning: session cwd %s no longer exists; staying in %s" recordedCwd Environment.CurrentDirectory)
                        Environment.CurrentDirectory
                Ok { Id = id; Path = path; Cwd = cwd; Agent = agent; IsResume = true }
    match args.Resume with
    | None ->
        let id = Ulid.create ()
        Ok { Id = id; Path = Paths.sessionJsonl id; Cwd = Environment.CurrentDirectory
             Agent = defaultArg args.Agent Coder; IsResume = false }
    | Some "last" ->
        match Log.findLastSessionId () with
        | Some id -> resume id
        | None -> Error "--resume last: no sessions yet"
    | Some id -> resume id

// ---------------------------------------------------------------------------
// Signals. SIGINT cancels the in-flight turn; with no turn running (piped
// stdin, or a kill(1) at the prompt — the editor reads Ctrl-C as a key) it
// exits like Ctrl-D. SIGTERM and SIGHUP restore the terminal, then exit.

let mutable private inFlight : CancellationTokenSource option = None

let private installSignals () : IDisposable =
    let sigint =
        PosixSignalRegistration.Create(PosixSignal.SIGINT, fun ctx ->
            ctx.Cancel <- true
            match Volatile.Read &inFlight with
            | Some cts -> (try cts.Cancel() with _ -> ())
            | None ->
                Term.restore ()
                Term.newline ()
                exit 0)
    let fatal (signal: PosixSignal) code =
        PosixSignalRegistration.Create(signal, fun ctx ->
            ctx.Cancel <- true
            Term.restore ()
            exit code)
    let regs = [ sigint; fatal PosixSignal.SIGTERM 143; fatal PosixSignal.SIGHUP 129 ]
    { new IDisposable with member _.Dispose() = for r in regs do r.Dispose() }

// How a turn ended; maps onto the --prompt exit code.
type TurnOutcome =
    | Finished of stopReason: string
    | Cancelled
    | Failed of string
    | Aborted                           // already reported in a delegate line

let exitCode = function
    | Finished "end_turn" -> 0
    | Finished _ | Cancelled | Failed _ | Aborted -> 1

// ---------------------------------------------------------------------------
// The session driver: interactive REPL or one headless turn.

let run (args: ParsedArgs) (resolved: Resolved) : int =
    match openSession args with
    | Error msg ->
        Term.err ("tinyagent: " + msg)
        2
    | Ok session ->
    let headless = match args.Mode with Headless _ -> true | _ -> false
    match (if headless then missingKey resolved else None) with
    | Some var ->
        Term.err (notSet var)   // before the session file exists
        2
    | None ->

    use _signals = installSignals ()
    let specs =
        Map.ofList [
            Coder,    buildCoder    (resolved Coder)    session.Id Delegate.tool
            Planner,  buildPlanner  (resolved Planner)  session.Id Delegate.tool
            Explorer, buildExplorer (resolved Explorer) session.Id
        ]
    let ctxWindow = args.ContextWindow |> Option.defaultWith Loop.contextWindowFromEnv
    let active = session.Agent
    let mutable used = 0

    // The file is created on the first turn, after the key check.
    let writer =
        lazy (
            let w = new Log.Writer(session.Path)
            if not session.IsResume then
                w.Append (Log.SessionStart(Ulid.create(), Time.nowIso(), session.Cwd, Git.currentBranch session.Cwd, kindStr active, specs.[active].Model))
            w)

    // Context usage of `kind`'s latest reply, from the log.
    let lastUsage (kind: AgentKind) =
        Log.readAll session.Path
        |> Array.choose (function
            | Log.Message (_, _, Log.AssistantRole, a, _, Some u, _) when a = kindStr kind -> Some (u.InTok + u.OutTok)
            | _ -> None)
        |> Array.tryLast
        |> Option.defaultValue 0

    let rec runDelegate (caller: AgentKind) (callId: string) (input: Text.Json.JsonElement) (ct: CancellationToken) : ToolResult * bool =
        match Delegate.parse input with
        | Error msg -> fail msg, false
        | Ok (target, brief) ->
            match kindOfStr target with
            | Some sub when sub = caller -> fail (sprintf "delegate: %s cannot delegate to itself" target), false
            | Some ((Explorer | Planner) as sub) ->
                let w = writer.Force()
                w.Append (Log.DelegateStart(Ulid.create(), Time.nowIso(), kindStr caller, target, callId, brief))
                // runAgent logs the brief as the sub-agent's user message, right after delegate_start.
                let outcome = try Ok (Loop.runAgent specs.[sub] (makeCtx sub) brief ct) with ex -> Error ex
                let summary =
                    match outcome with
                    | Ok (text, _) -> text
                    | Error ex when Loop.isCancel ex -> "(cancelled)"
                    | Error (Loop.ProviderError msg | Loop.TurnAborted msg) -> sprintf "(failed: %s)" msg
                    | Error ex -> sprintf "(failed: %s)" ex.Message
                w.Append (Log.DelegateEnd(Ulid.create(), Time.nowIso(), kindStr caller, target, callId, summary))
                match outcome with
                | Ok (text, "end_turn") -> ok text, true
                | Ok (text, stop) -> fail (sprintf "%s ended with stop_reason %s: %s" target stop text), true
                | Error ex when Loop.isCancel ex -> raise ex
                // A sub-agent's provider error ends the caller's turn too.
                | Error (Loop.ProviderError msg | Loop.TurnAborted msg) -> raise (Loop.DelegateFailed msg)
                | Error ex -> fail (sprintf "delegate error: %s" ex.Message), true
            | _ -> fail (sprintf "delegate: unknown agent %s (expected explorer or planner)" target), false
    and makeCtx (kind: AgentKind) : Loop.LoopCtx =
        { SessionId = session.Id
          Cwd = session.Cwd
          Writer = writer.Force()
          ContextWindow = ctxWindow
          OnUsage = (fun u -> if kind = active then used <- u.InTok + u.OutTok)
          Delegate = runDelegate }

    let runTurn (text: string) : TurnOutcome =
        use cts = new CancellationTokenSource()
        Volatile.Write(&inFlight, Some cts)
        let outcome =
            try
                let _, stop = Loop.runAgent specs.[active] (makeCtx active) text cts.Token
                Finished stop
            with
            | _ when cts.IsCancellationRequested -> Cancelled
            | ex when Loop.isCancel ex -> Cancelled
            | Loop.ProviderError msg -> Failed msg
            | Loop.TurnAborted _ -> Aborted
            | ex -> Failed ex.Message
        Volatile.Write(&inFlight, None)
        match outcome with
        | Finished _ | Aborted -> ()
        | Cancelled -> Term.line (Term.yellow "[cancelled]")
        | Failed msg -> Term.line (Term.red ("error: " + msg))
        Term.newline ()
        outcome

    let code =
        match args.Mode with
        | Headless prompt ->
            writer.Force() |> ignore
            Term.err (sprintf "session: %s" session.Path)
            exitCode (runTurn prompt)
        | Interactive | Help | DebugPrompt _ ->
            // The status line is the first thing printed (no banner); a resumed
            // session then shows its earlier turns.
            if session.IsResume then used <- lastUsage active
            let status () = Term.statusLine (Paths.homeShorten session.Cwd) (kindStr active) specs.[active].Model used ctxWindow
            let editor = if Term.interactive then Some (LineEditor.Editor()) else None
            let readInput () =
                match editor with
                | Some ed -> ed.Read status
                | None ->
                    Term.write (Term.bold "> ")
                    Term.readLine () |> Option.map (fun l -> l.Trim())
            Term.line (status ())
            if session.IsResume then Loop.replay (Log.readAll session.Path)
            // The status line follows every turn that reached a provider;
            // commands and empty lines only bring back the prompt.
            let rec loop () =
                match readInput () with
                | None ->
                    Term.newline ()
                    0
                | Some "" -> loop ()
                | Some ("/exit" | "/quit") -> 0
                | Some "/help" ->
                    Term.line commandHelp
                    loop ()
                | Some cmd when cmd.StartsWith "/" ->
                    Term.line (sprintf "unknown command: %s  (try /help)" cmd)
                    loop ()
                | Some text ->
                    match missingKey resolved with
                    | Some var ->
                        Term.err (notSet var)   // before the user message is appended
                        2
                    | None ->
                        runTurn text |> ignore
                        Term.line (status ())
                        loop ()
            try loop () finally Term.restore ()

    if writer.IsValueCreated then (writer.Value :> IDisposable).Dispose()
    code
