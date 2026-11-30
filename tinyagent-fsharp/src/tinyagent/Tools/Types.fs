module Tinyagent.Tools.Types

open System.Text.Json

type ToolResult = {
    Content: string
    IsError: bool
    Truncated: bool
    OriginalBytes: int
}

let ok (s: string) : ToolResult =
    let bytes = System.Text.Encoding.UTF8.GetByteCount s
    { Content = s; IsError = false; Truncated = false; OriginalBytes = bytes }

let fail (msg: string) : ToolResult =
    let bytes = System.Text.Encoding.UTF8.GetByteCount msg
    { Content = msg; IsError = true; Truncated = false; OriginalBytes = bytes }

let truncate (maxBytes: int) (maxLines: int) (s: string) : ToolResult =
    let origBytes = System.Text.Encoding.UTF8.GetByteCount s
    let lines = s.Split '\n'
    if origBytes <= maxBytes && lines.Length <= maxLines then
        ok s
    else
        let takeLines = min lines.Length maxLines
        let headCount = takeLines / 2
        let tailCount = takeLines - headCount
        let head = lines |> Array.take headCount
        let tail = lines |> Array.skip (lines.Length - tailCount)
        let body =
            (String.concat "\n" head)
            + (sprintf "\n... [%d lines and %d bytes truncated] ...\n"
                 (lines.Length - takeLines) (origBytes - System.Text.Encoding.UTF8.GetByteCount(String.concat "\n" head) - System.Text.Encoding.UTF8.GetByteCount(String.concat "\n" tail)))
            + (String.concat "\n" tail)
        { Content = body; IsError = false; Truncated = true; OriginalBytes = origBytes }

// What a running tool may use besides its input: a sink for streamed output
// lines (bash) and the turn's cancellation (SIGINT kills the bash process tree).
type ToolIo = {
    Emit: string -> unit
    Cancel: System.Threading.CancellationToken
}

// A Tool is: name + description + JSON schema + a run that returns a ToolResult.
type Tool = {
    Name: string
    Description: string
    InputSchema: JsonElement
    Run: JsonElement -> ToolIo -> ToolResult
}

// Helper: minimal JSON schema builder.
let schemaObj (properties: (string * string * string) list) (required: string list) =
    // each property triple: (name, jsonType, description)
    let json =
        let sb = System.Text.StringBuilder()
        sb.Append "{\"type\":\"object\",\"properties\":{" |> ignore
        let mutable first = true
        for (n, ty, d) in properties do
            if not first then sb.Append ',' |> ignore
            first <- false
            sb.Append(sprintf "\"%s\":{\"type\":\"%s\",\"description\":%s}" n ty (JsonSerializer.Serialize d)) |> ignore
        sb.Append "},\"required\":[" |> ignore
        sb.Append(String.concat "," (required |> List.map (fun r -> sprintf "\"%s\"" r))) |> ignore
        sb.Append "]}" |> ignore
        sb.ToString()
    (JsonDocument.Parse json).RootElement.Clone()

// Variant: supports typed properties with arbitrary json fragments for e.g. arrays
let schemaRaw (raw: string) =
    (JsonDocument.Parse raw).RootElement.Clone()
