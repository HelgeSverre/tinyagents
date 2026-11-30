module Tinyagent.Program

open Tinyagent.App

[<EntryPoint>]
let main argv =
    match parseArgs argv, resolveAll () with
    | Error msg, _ | _, Error msg ->
        eprintfn "tinyagent: %s" msg
        2
    | Ok args, Ok resolved ->
        match args.DebugPrompt with
        | Some prompt -> runDebugPrompt resolved prompt
        | None -> run args resolved
