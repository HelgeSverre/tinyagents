module Tinyagent.Tools.Bash

open System
open System.Diagnostics
open System.Text
open System.Threading
open Tinyagent.Tools.Types
open Tinyagent.Providers.Json

let schema =
    schemaRaw """{
      "type": "object",
      "properties": {
        "command":   { "type": "string",  "description": "Shell command (bash -c)." },
        "timeout_s": { "type": "integer", "description": "Timeout seconds (default 120)." }
      },
      "required": ["command"]
    }"""

let private maxBytes = 100_000
let private maxLines = 2000

type private Ending =
    | Exited of code: int
    | TimedOut of seconds: int
    | Cancelled

// `bash -c`, stdin closed at once (EOF, like /dev/null), stdout and stderr
// drained concurrently through the async line events. On timeout or cancel the
// whole process tree is killed (.NET has no setpgid; Kill(entireProcessTree)
// walks the descendants instead).
let run (input: System.Text.Json.JsonElement) (io: ToolIo) : ToolResult =
    match getString input "command" with
    | None -> fail "bash: missing 'command'"
    | Some cmd ->
        let timeoutS = getInt input "timeout_s" |> Option.filter (fun t -> t > 0) |> Option.defaultValue 120
        try
            let psi = ProcessStartInfo("bash", [| "-c"; cmd |])
            psi.RedirectStandardInput <- true
            psi.RedirectStandardOutput <- true
            psi.RedirectStandardError <- true
            psi.UseShellExecute <- false
            psi.CreateNoWindow <- true

            use p = new Process()
            p.StartInfo <- psi

            let buf = StringBuilder()
            let gate = obj ()
            let mutable keptBytes = 0
            let mutable keptLines = 0
            let mutable origBytes = 0
            let mutable truncated = false

            let onLine (line: string) =
                if not (isNull line) then
                    lock gate (fun () ->
                        let n = Encoding.UTF8.GetByteCount line + 1
                        origBytes <- origBytes + n
                        if not truncated then
                            if keptBytes + n > maxBytes || keptLines + 1 > maxLines then
                                truncated <- true
                                buf.Append "... [output truncated at 100KB / 2000 lines]\n" |> ignore
                            else
                                buf.Append(line).Append('\n') |> ignore
                                keptBytes <- keptBytes + n
                                keptLines <- keptLines + 1
                                io.Emit line)

            p.OutputDataReceived.Add(fun e -> onLine e.Data)
            p.ErrorDataReceived.Add(fun e -> onLine e.Data)

            p.Start() |> ignore
            p.StandardInput.Close()
            p.BeginOutputReadLine()
            p.BeginErrorReadLine()

            use timeout = new CancellationTokenSource(TimeSpan.FromSeconds(float timeoutS))
            use linked = CancellationTokenSource.CreateLinkedTokenSource(timeout.Token, io.Cancel)
            let ending =
                try
                    p.WaitForExitAsync(linked.Token).Wait()
                    p.WaitForExit()   // flush the remaining output events
                    Exited p.ExitCode
                with _ ->
                    try p.Kill(entireProcessTree = true) with _ -> ()
                    p.WaitForExit 2000 |> ignore
                    if io.Cancel.IsCancellationRequested then Cancelled else TimedOut timeoutS

            let body = lock gate (fun () -> buf.ToString())
            // A non-zero exit is not an error; the status line goes last.
            let status, isError =
                match ending with
                | Exited code -> sprintf "exit=%d" code, false
                | TimedOut s -> sprintf "killed after %ds timeout" s, true
                | Cancelled -> "[cancelled by user]", true
            { Content = body + status
              IsError = isError
              Truncated = truncated
              OriginalBytes = origBytes }
        with ex ->
            fail (sprintf "bash: %s" ex.Message)

let tool =
    {
        Name = "bash"
        Description = "Run a shell command via `bash -c` (stdin is closed). Streams stdout+stderr. Truncates at 100KB / 2000 lines. timeout_s defaults to 120."
        InputSchema = schema
        Run = run
    }
