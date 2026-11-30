module Tinyagent.Tools.Read

open System
open System.IO
open System.Text
open Tinyagent.Tools.Types
open Tinyagent.Providers.Json

let private isBinary (bytes: byte[]) : bool =
    if bytes.Length = 0 then false
    else
        let sample = min 8192 bytes.Length
        let mutable nul = 0
        let mutable high = 0
        for i in 0 .. sample - 1 do
            let b = bytes.[i]
            if b = 0uy then nul <- nul + 1
            elif b >= 127uy && b < 32uy then high <- high + 1
        nul > 0 || (high * 2 > sample)

let schema =
    schemaRaw """{
      "type": "object",
      "properties": {
        "path":   { "type": "string", "description": "Absolute or relative file path." },
        "offset": { "type": "integer", "description": "Line offset (0-based)." },
        "limit":  { "type": "integer", "description": "Maximum lines to return (default 2000)." }
      },
      "required": ["path"]
    }"""

let run (input: System.Text.Json.JsonElement) (_io: ToolIo) : ToolResult =
    match getString input "path" with
    | None -> fail "read: missing 'path'"
    | Some path ->
        let offset = getInt input "offset" |> Option.defaultValue 0
        let limit = getInt input "limit" |> Option.defaultValue 2000
        try
            if not (File.Exists path) then fail (sprintf "read: file not found: %s" path)
            else
                let bytes = File.ReadAllBytes path
                if isBinary bytes then fail (sprintf "read: '%s' looks binary; refuse" path)
                else
                    let text = Encoding.UTF8.GetString bytes
                    // A final `\n` ends the last line; it does not start another.
                    let lines =
                        if text = "" then [||]
                        else (if text.EndsWith "\n" then text.Substring(0, text.Length - 1) else text).Split '\n'
                    let sliced =
                        lines
                        |> Array.skip (min offset lines.Length)
                        |> Array.truncate limit
                    let rendered =
                        sliced
                        |> Array.mapi (fun i l -> sprintf "%5d\t%s" (offset + i + 1) l)
                        |> String.concat "\n"
                    truncate 100_000 2000 rendered
        with ex -> fail (sprintf "read: %s" ex.Message)

let tool =
    {
        Name = "read"
        Description = "Read a UTF-8 text file. Returns numbered lines. Binary files are rejected."
        InputSchema = schema
        Run = run
    }
