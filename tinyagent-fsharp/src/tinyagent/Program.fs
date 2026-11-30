module Tinyagent.Program

open Tinyagent.App

[<EntryPoint>]
let main argv =
    match parseArgs argv with
    | Error msg ->
        Term.err ("tinyagent: " + msg)
        2
    | Ok { Mode = Help } ->
        Term.write (usage + "\n")
        0
    | Ok args ->
        match resolveAll () with
        | Error msg ->
            Term.err ("tinyagent: " + msg)
            2
        | Ok resolved ->
            match args.Mode with
            | DebugPrompt text -> runDebugPrompt resolved text
            | Interactive | Headless _ | Help -> run args resolved
