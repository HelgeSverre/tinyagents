module Tinyagent.Program

open Tinyagent.App

[<EntryPoint>]
let main argv =
    let args = parseArgs argv
    match args.DebugPrompt with
    | Some prompt -> runDebugPrompt prompt
    | None -> runInteractive args
