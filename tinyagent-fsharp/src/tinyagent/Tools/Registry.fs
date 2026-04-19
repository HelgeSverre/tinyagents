module Tinyagent.Tools.Registry

open Tinyagent.Tools.Types

// The registry maps a tool name to its Tool record for the currently active agent.
// We build a new registry per agent so we can swap the bash tool with the explorer's.

type Registry = Map<string, Tool>

let fromList (tools: Tool list) : Registry =
    tools |> List.map (fun t -> t.Name, t) |> Map.ofList

let tryFind (r: Registry) (name: string) =
    Map.tryFind name r

let values (r: Registry) : Tool[] =
    r |> Map.toArray |> Array.map snd

// Render tools as a markdown bullet list for {{tools}} substitution.
let renderForPrompt (r: Registry) : string =
    values r
    |> Array.map (fun t -> sprintf "- **%s** — %s" t.Name t.Description)
    |> String.concat "\n"
