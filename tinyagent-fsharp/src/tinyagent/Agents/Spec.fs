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

// Which provider ("anthropic" | "groq") handles each agent.
type ProviderKind = Anthropic | Groq

type AgentSpec = {
    Kind: AgentKind
    Provider: ProviderKind
    Model: string
    PromptTemplate: string
    Tools: Registry.Registry
}

// Default models
let defaultExplorerModel = "meta-llama/llama-4-scout-17b-16e-instruct"
let defaultCoderModel    = "claude-opus-4-7"   // caller maps to real API id
let defaultPlannerModel  = "claude-opus-4-7"

// Build tool registries. `delegate` is attached later (when the loop knows how to
// run sub-agents); we pass it in from the outside.
let buildCoder sessionId (delegateTool: Tool) : AgentSpec =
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
    { Kind = Coder; Provider = Anthropic; Model = defaultCoderModel
      PromptTemplate = coderPrompt(); Tools = tools }

let buildPlanner sessionId (delegateTool: Tool) : AgentSpec =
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
    { Kind = Planner; Provider = Anthropic; Model = defaultPlannerModel
      PromptTemplate = plannerPrompt(); Tools = tools }

let buildExplorer sessionId : AgentSpec =
    let tools = Registry.fromList [
        Bash.tool
        Grep.tool
        Read.tool
        ReadHistory.buildTool sessionId
    ]
    { Kind = Explorer; Provider = Groq; Model = defaultExplorerModel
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
