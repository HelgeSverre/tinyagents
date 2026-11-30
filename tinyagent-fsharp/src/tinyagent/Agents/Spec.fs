module Tinyagent.Agents.Spec

open Tinyagent.Tools.Types
open Tinyagent.Tools
open Tinyagent.Providers
open Tinyagent.Resources

type AgentKind = Explorer | Planner | Coder

let kindStr = function
    | Explorer -> "explorer"
    | Planner  -> "planner"
    | Coder    -> "coder"

let kindOfStr = function
    | "explorer" -> Some Explorer
    | "planner"  -> Some Planner
    | "coder"    -> Some Coder
    | _          -> None

type AgentSpec = {
    Kind: AgentKind
    Provider: Wire.Format
    Model: string
    PromptTemplate: string
    Tools: Registry.Registry
}

// Provider's default model for each agent (SPEC → Providers → Resolution).
let defaultModel (fmt: Wire.Format) (kind: AgentKind) : string =
    match fmt, kind with
    | Wire.OpenAI, _ -> "gpt-6-luna"
    | Wire.Anthropic, Explorer -> "claude-haiku-5-5"
    | Wire.Anthropic, (Planner | Coder) -> "claude-opus-5-5"

// TINYAGENT_<AGENT>_PROVIDER → TINYAGENT_PROVIDER → openai;
// TINYAGENT_<AGENT>_MODEL → TINYAGENT_MODEL → provider default.
// An unknown provider value is an Error (a startup failure).
let resolve (kind: AgentKind) : Result<Wire.Format * string, string> =
    let prefix = "TINYAGENT_" + (kindStr kind).ToUpperInvariant() + "_"
    let lookup names = names |> List.tryPick (fun n -> Wire.env n |> Option.map (fun v -> n, v))
    let provider =
        match lookup [ prefix + "PROVIDER"; "TINYAGENT_PROVIDER" ] with
        | None -> Ok Wire.OpenAI
        | Some (var, value) ->
            match Wire.formatOfStr (value.Trim().ToLowerInvariant()) with
            | Some fmt -> Ok fmt
            | None -> Error (sprintf "%s=%s: unknown provider (expected openai or anthropic)" var value)
    provider
    |> Result.map (fun fmt ->
        let model =
            lookup [ prefix + "MODEL"; "TINYAGENT_MODEL" ]
            |> Option.map snd
            |> Option.defaultValue (defaultModel fmt kind)
        fmt, model)

// Build tool registries. `delegate` is attached later (when the loop knows how to
// run sub-agents); we pass it in from the outside.
let buildCoder (fmt, model) sessionId (delegateTool: Tool) : AgentSpec =
    let tools = Registry.fromList [
        Bash.tool
        Grep.tool
        Read.tool
        Write.tool
        ReadHistory.buildTool sessionId
        Task.createTool sessionId
        Task.updateTool sessionId
        Task.listTool sessionId
        Task.getActiveTool sessionId
        delegateTool
    ]
    { Kind = Coder; Provider = fmt; Model = model
      PromptTemplate = coderPrompt(); Tools = tools }

let buildPlanner (fmt, model) sessionId (delegateTool: Tool) : AgentSpec =
    let tools = Registry.fromList [
        Grep.tool
        Read.tool
        ReadHistory.buildTool sessionId
        Task.createTool sessionId
        Task.updateTool sessionId
        Task.listTool sessionId
        Task.getActiveTool sessionId
        delegateTool
    ]
    { Kind = Planner; Provider = fmt; Model = model
      PromptTemplate = plannerPrompt(); Tools = tools }

let buildExplorer (fmt, model) sessionId : AgentSpec =
    let tools = Registry.fromList [
        Bash.tool
        Grep.tool
        Read.tool
        ReadHistory.buildTool sessionId
    ]
    { Kind = Explorer; Provider = fmt; Model = model
      PromptTemplate = explorerPrompt(); Tools = tools }

// Prompt rendering: do {{placeholder}} substitution.
let renderSystemPrompt (spec: AgentSpec) (pwd: string) (gitBranch: string) (taskBlock: string) (historyManifest: string) : string =
    spec.PromptTemplate
        .Replace("{{tools}}", Registry.renderForPrompt spec.Tools)
        .Replace("{{pwd}}", pwd)
        .Replace("{{git_branch}}", gitBranch)
        .Replace("{{date}}", System.DateTime.UtcNow.ToString("yyyy-MM-dd"))
        .Replace("{{model}}", spec.Model)
        .Replace("{{task}}", taskBlock)
        .Replace("{{observations}}", "(reserved for v2)")
    + (if historyManifest <> "" then "\n\n# History manifest\n" + historyManifest else "")
