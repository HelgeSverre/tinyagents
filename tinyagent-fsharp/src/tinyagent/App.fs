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
    Agent: AgentKind
    Resume: string option               // Some "last" | Some id
    ContextWindow: int option           // overrides TINYAGENT_CONTEXT_WINDOW
}

let usage = """usage: tinyagent-fsharp [--agent explorer|planner|coder] [--resume <id|last>]
                        [--prompt <text>] [--debug-prompt <text>] [--context-window <n>]

  (no flags)            interactive REPL in the coder agent
  --prompt <text>       run one headless turn, print `session: <path>` to stderr
  --resume <id|last>    continue a session (interactive, or with --prompt)
  --debug-prompt <text> one non-streaming request to the coder's model, raw JSON on stderr
  --context-window <n>  override TINYAGENT_CONTEXT_WINDOW

REPL commands: /coder /planner /explorer switch agent; /exit (or Ctrl-D) quits.
Ctrl-C cancels a running request or tool; at the idle prompt it exits."""

let parseArgs (argv: string[]) : Result<ParsedArgs, string> =
    let rec go (p: ParsedArgs) args =
        match args with
        | [] -> Ok p
        | ("--help" | "-h") :: _ -> Ok { p with Mode = Help }
        | "--agent" :: k :: rest ->
            match kindOfStr k with
            | Some kind -> go { p with Agent = kind } rest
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
    go { Mode = Interactive; Agent = Coder; Resume = None; ContextWindow = None } (List.ofArray argv)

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

type Session = { Id: string; Path: string; Cwd: string; IsResume: bool }

// A new session, or the one named by --resume. `cwd` of a resumed session
// comes from its session_start line; the .jsonl is all there is.
let openSession (args: ParsedArgs) : Result<Session, string> =
    let resume id =
        let path = Paths.sessionJsonl id
        if not (File.Exists path) then Error (sprintf "--resume %s: no such session (%s)" id path)
        else
            let cwd =
                Log.readAll path
                |> Array.tryPick (function Log.SessionStart (_, _, cwd, _, _) -> Some cwd | _ -> None)
                |> Option.filter Directory.Exists
                |> Option.defaultValue Environment.CurrentDirectory
            Directory.SetCurrentDirectory cwd
            Ok { Id = id; Path = path; Cwd = cwd; IsResume = true }
    match args.Resume with
    | None ->
        let id = Ulid.create ()
        Ok { Id = id; Path = Paths.sessionJsonl id; Cwd = Environment.CurrentDirectory; IsResume = false }
    | Some "last" ->
        match Log.findLastSessionId () with
        | Some id -> resume id
        | None -> Error "--resume last: no sessions yet"
    | Some id -> resume id

let private replay (entries: Log.Entry[]) =
    let texts (content: Log.ContentBlock[]) = Wire.textOf content ""
    for e in entries do
        match e with
        | Log.SessionStart (_, ts, cwd, agent, model) ->
            Term.line (Term.dim (sprintf "[session %s · %s · %s · %s]" ts (Paths.homeShorten cwd) agent model))
        | Log.Message (_, _, Log.UserRole, agent, content, _, _) ->
            Term.line (Term.bold (sprintf "> [%s] " agent) + texts content)
        | Log.Message (_, _, Log.AssistantRole, agent, content, _, _) ->
            match texts content with
            | "" -> ()
            | t -> Term.line (Term.cyan (sprintf "[%s] " agent) + t)
        | Log.ToolUse (_, _, _, name, _, _) -> Term.line (Term.grey (sprintf "  ⊙ %s" name))
        | Log.DelegateStart (_, _, from, to', _, _) -> Term.line (Term.grey (sprintf "  ∘ %s → %s" from to'))
        | Log.Message (_, _, Log.SystemRole, _, _, _, _)
        | Log.ToolResult _ | Log.DelegateEnd _ -> ()

// ---------------------------------------------------------------------------
// SIGINT: cancels the in-flight turn; at the idle prompt it exits like Ctrl-D.

let mutable private inFlight : CancellationTokenSource option = None

let private installSigint () =
    PosixSignalRegistration.Create(PosixSignal.SIGINT, fun ctx ->
        ctx.Cancel <- true
        match Volatile.Read &inFlight with
        | Some cts -> (try cts.Cancel() with _ -> ())
        | None ->
            Term.newline ()
            exit 0)

// How a turn ended; maps onto the --prompt exit code.
type TurnOutcome =
    | Finished of stopReason: string
    | Cancelled
    | Failed of string

let exitCode = function
    | Finished "end_turn" -> 0
    | Finished _ | Cancelled | Failed _ -> 1

let rec private isCancel (ex: exn) =
    match ex with
    | :? OperationCanceledException -> true
    | :? AggregateException as a -> a.InnerExceptions |> Seq.exists isCancel
    | _ -> false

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

    use _sigint = installSigint ()
    let specs =
        Map.ofList [
            Coder,    buildCoder    (resolved Coder)    session.Id Delegate.tool
            Planner,  buildPlanner  (resolved Planner)  session.Id Delegate.tool
            Explorer, buildExplorer (resolved Explorer) session.Id
        ]
    let ctxWindow = args.ContextWindow |> Option.defaultWith Loop.contextWindowFromEnv
    let mutable active = args.Agent
    let mutable used = 0

    // The file is created on the first turn, after the key check.
    let writer =
        lazy (
            let w = new Log.Writer(session.Path)
            if not session.IsResume then
                w.Append (Log.SessionStart(Ulid.create(), Time.nowIso(), session.Cwd, kindStr active, specs.[active].Model))
            w)

    // Context usage of `kind`'s latest reply, from the log.
    let lastUsage (kind: AgentKind) =
        Log.readAll session.Path
        |> Array.choose (function
            | Log.Message (_, _, Log.AssistantRole, a, _, Some u, _) when a = kindStr kind -> Some (u.InTok + u.OutTok)
            | _ -> None)
        |> Array.tryLast
        |> Option.defaultValue 0

    let switchTo kind =
        active <- kind
        used <- lastUsage kind

    let rec runDelegate (caller: AgentKind) (callId: string) (input: Text.Json.JsonElement) (ct: CancellationToken) : ToolResult =
        match Delegate.parse input with
        | Error msg -> fail msg
        | Ok (target, brief) ->
            match kindOfStr target with
            | Some ((Explorer | Planner) as sub) when sub <> caller ->
                let w = writer.Force()
                w.Append (Log.DelegateStart(Ulid.create(), Time.nowIso(), kindStr caller, target, callId, brief))
                let outcome = try Ok (Loop.runAgent specs.[sub] (makeCtx sub) brief ct) with ex -> Error ex
                let summary =
                    match outcome with
                    | Ok (text, _) -> text
                    | Error ex when isCancel ex -> "(cancelled)"
                    | Error ex -> sprintf "(failed: %s)" ex.Message
                w.Append (Log.DelegateEnd(Ulid.create(), Time.nowIso(), kindStr caller, target, callId, summary))
                match outcome with
                | Ok (text, "end_turn") -> ok text
                | Ok (text, stop) -> fail (sprintf "%s ended with stop_reason %s: %s" target stop text)
                | Error ex when isCancel ex -> raise ex
                | Error ex -> fail (sprintf "delegate error: %s" ex.Message)
            | _ -> fail (sprintf "delegate: agent must be explorer or planner, and not the caller (%s)" (kindStr caller))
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
            | ex when isCancel ex -> Cancelled
            | ex -> Failed ex.Message
        Volatile.Write(&inFlight, None)
        match outcome with
        | Finished _ -> ()
        | Cancelled -> Term.line (Term.yellow "[cancelled]")
        | Failed msg -> Term.line (Term.red (sprintf "[error] %s" msg))
        outcome

    let code =
        match args.Mode with
        | Headless prompt ->
            writer.Force() |> ignore
            Term.err (sprintf "session: %s" session.Path)
            exitCode (runTurn prompt)
        | Interactive | Help | DebugPrompt _ ->
            Term.line (Term.dim (sprintf "tinyagent-fsharp · session %s (%s)" session.Id (if session.IsResume then "resumed" else "new")))
            if session.IsResume then
                let entries = Log.readAll session.Path
                replay entries
                used <- lastUsage active
            let rec loop () =
                Term.line (Term.dim (Term.statusLine (Paths.homeShorten session.Cwd) (kindStr active) specs.[active].Model used ctxWindow))
                Term.write (Term.bold "> ")
                match Term.readLine () with
                | None ->
                    Term.newline ()
                    0
                | Some line ->
                    match line.Trim() with
                    | "" -> loop ()
                    | "/exit" | "/quit" -> 0
                    | "/coder" -> switchTo Coder; loop ()
                    | "/planner" -> switchTo Planner; loop ()
                    | "/explorer" -> switchTo Explorer; loop ()
                    | cmd when cmd.StartsWith "/" ->
                        Term.line (Term.yellow (sprintf "unknown command: %s" cmd))
                        loop ()
                    | text ->
                        match missingKey resolved with
                        | Some var ->
                            Term.err (notSet var)   // before the user message is appended
                            2
                        | None ->
                            runTurn text |> ignore
                            loop ()
            loop ()

    if writer.IsValueCreated then (writer.Value :> IDisposable).Dispose()
    code
