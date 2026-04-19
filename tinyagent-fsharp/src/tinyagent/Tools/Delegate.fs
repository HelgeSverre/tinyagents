module Tinyagent.Tools.Delegate

open System.Text.Json
open Tinyagent.Tools.Types
open Tinyagent.Providers.Json
open Tinyagent.Common
open Tinyagent.Session

// The delegate "tool" is really a dispatcher that temporarily switches the
// running agent. It's implemented here as a Tool whose Run is never actually
// called — the agent loop intercepts the name "delegate" via the OverrideTool
// hook. We still publish the schema so the model knows how to call it.

let schema =
    schemaRaw """{
      "type": "object",
      "properties": {
        "agent": { "type": "string", "enum": ["explorer", "planner"], "description": "Sub-agent kind." },
        "brief": { "type": "string", "description": "One-paragraph task for the sub-agent." }
      },
      "required": ["agent", "brief"]
    }"""

let tool =
    {
        Name = "delegate"
        Description = "Run a sub-agent (explorer or planner) serially; returns its final text as the tool result."
        InputSchema = schema
        Run = fun _input _emit -> fail "delegate: must be intercepted by agent loop"
    }

// Helper used by the dispatch hook.
let parse (input: JsonElement) : Result<string * string, string> =
    match getString input "agent", getString input "brief" with
    | Some a, Some b -> Ok (a, b)
    | _ -> Error "delegate: missing 'agent' or 'brief'"
