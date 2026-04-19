module Tinyagent.Tools.Bash

open System
open System.Diagnostics
open System.Text
open System.Threading
open System.Threading.Tasks
open Tinyagent.Tools.Types
open Tinyagent.Providers.Json

let schema =
    schemaRaw """{
      "type": "object",
      "properties": {
        "command":   { "type": "string",  "description": "Shell command (bash -lc)." },
        "timeout_s": { "type": "integer", "description": "Timeout seconds (default 120)." }
      },
      "required": ["command"]
    }"""

let run (input: System.Text.Json.JsonElement) (emit: string -> unit) : ToolResult =
    match getString input "command" with
    | None -> fail "bash: missing 'command'"
    | Some cmd ->
        let timeoutMs = (getInt input "timeout_s" |> Option.defaultValue 120) * 1000
        try
            let psi = ProcessStartInfo("bash", [| "-lc"; cmd |])
            psi.RedirectStandardOutput <- true
            psi.RedirectStandardError <- true
            psi.RedirectStandardInput <- false
            psi.UseShellExecute <- false
            psi.CreateNoWindow <- true

            use p = new Process()
            p.StartInfo <- psi

            let buf = StringBuilder()
            let lockObj = obj()
            let mutable bytesSoFar = 0
            let mutable linesSoFar = 0
            let maxBytes = 100_000
            let maxLines = 2000
            let mutable truncated = false
            let mutable origBytes = 0

            let onLine (line: string) =
                if not (isNull line) then
                    lock lockObj (fun () ->
                        origBytes <- origBytes + line.Length + 1
                        if not truncated then
                            let newBytes = bytesSoFar + line.Length + 1
                            let newLines = linesSoFar + 1
                            if newBytes > maxBytes || newLines > maxLines then
                                truncated <- true
                                buf.Append("\n... [output truncated at 100KB / 2000 lines] ...\n") |> ignore
                            else
                                buf.Append(line).Append('\n') |> ignore
                                bytesSoFar <- newBytes
                                linesSoFar <- newLines
                                emit line)

            p.OutputDataReceived.Add(fun e -> onLine e.Data)
            p.ErrorDataReceived.Add(fun e -> onLine e.Data)

            p.Start() |> ignore
            p.BeginOutputReadLine()
            p.BeginErrorReadLine()
            let killed = not (p.WaitForExit timeoutMs)
            if killed then
                try p.Kill(entireProcessTree = true) with _ -> ()
                // Also drain any remaining output
                try p.WaitForExit 2000 |> ignore with _ -> ()
            else
                try p.WaitForExit() with _ -> ()
            let exitCode = if killed then -1 else p.ExitCode
            let body = buf.ToString()
            let content =
                if killed then
                    sprintf "[timed out after %ds]\n%s" (timeoutMs / 1000) body
                else
                    sprintf "[exit %d]\n%s" exitCode body
            let out = truncate 100_000 2000 content
            { out with OriginalBytes = origBytes; IsError = exitCode <> 0 || killed }
        with ex ->
            fail (sprintf "bash: %s" ex.Message)

let tool =
    {
        Name = "bash"
        Description = "Run a shell command via `bash -lc`. Streams stdout+stderr. Truncates at 100KB / 2000 lines."
        InputSchema = schema
        Run = run
    }
