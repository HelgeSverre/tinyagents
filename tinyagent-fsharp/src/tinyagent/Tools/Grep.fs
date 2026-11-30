module Tinyagent.Tools.Grep

open System
open System.Diagnostics
open System.Text
open Tinyagent.Tools.Types
open Tinyagent.Providers.Json

let schema =
    schemaRaw """{
      "type": "object",
      "properties": {
        "pattern":          { "type": "string", "description": "Regex pattern (ripgrep syntax)." },
        "path":             { "type": "string", "description": "Root path to search (default '.')." },
        "glob":             { "type": "string", "description": "Glob filter passed to rg -g." },
        "case_insensitive": { "type": "boolean", "description": "Match case-insensitively." }
      },
      "required": ["pattern"]
    }"""

let private hasRg =
    lazy (
        try
            let psi = ProcessStartInfo("which", [| "rg" |])
            psi.RedirectStandardOutput <- true
            psi.UseShellExecute <- false
            psi.CreateNoWindow <- true
            use p = Process.Start psi
            p.WaitForExit()
            p.ExitCode = 0
        with _ -> false
    )

let run (input: System.Text.Json.JsonElement) (_io: ToolIo) : ToolResult =
    match getString input "pattern" with
    | None -> fail "grep: missing 'pattern'"
    | Some pattern ->
        let path = getString input "path" |> Option.defaultValue "."
        let glob = getString input "glob"
        let ci = getBool input "case_insensitive" |> Option.defaultValue false
        let args = ResizeArray<string>()
        if hasRg.Value then
            args.Add "--line-number"
            args.Add "--no-heading"
            args.Add "--color=never"
            if ci then args.Add "-i"
            match glob with
            | Some g -> args.Add "-g"; args.Add g
            | None -> ()
            args.Add "-e"
            args.Add pattern
            args.Add path
            let psi = ProcessStartInfo("rg", args)
            psi.RedirectStandardInput <- true
            psi.RedirectStandardOutput <- true
            psi.RedirectStandardError <- true
            psi.UseShellExecute <- false
            psi.CreateNoWindow <- true
            try
                use p = Process.Start psi
                p.StandardInput.Close()
                // Drain both pipes concurrently; sequential reads deadlock on a full stderr.
                let errTask = p.StandardError.ReadToEndAsync()
                let stdout = p.StandardOutput.ReadToEnd()
                let stderr = errTask.Result
                p.WaitForExit()
                let body =
                    if p.ExitCode = 1 then "(no matches)"
                    else stdout + (if stderr.Length > 0 then "\n" + stderr else "")
                truncate 100_000 2000 body
            with ex -> fail (sprintf "grep: %s" ex.Message)
        else
            // fallback: grep -Rn
            args.Add "-Rn"
            if ci then args.Add "-i"
            args.Add "-e"
            args.Add pattern
            args.Add path
            let psi = ProcessStartInfo("grep", args)
            psi.RedirectStandardInput <- true
            psi.RedirectStandardOutput <- true
            psi.RedirectStandardError <- true
            psi.UseShellExecute <- false
            psi.CreateNoWindow <- true
            try
                use p = Process.Start psi
                p.StandardInput.Close()
                let errTask = p.StandardError.ReadToEndAsync()
                let stdout = p.StandardOutput.ReadToEnd()
                errTask.Wait()
                p.WaitForExit()
                let body = if p.ExitCode = 1 then "(no matches)" else stdout
                truncate 100_000 2000 body
            with ex -> fail (sprintf "grep: %s" ex.Message)

let tool =
    {
        Name = "grep"
        Description = "Search files with ripgrep (falls back to grep -R). Respects .gitignore when rg is used."
        InputSchema = schema
        Run = run
    }
