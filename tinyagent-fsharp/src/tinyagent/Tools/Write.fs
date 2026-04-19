module Tinyagent.Tools.Write

open System
open System.IO
open System.Text
open Tinyagent.Tools.Types
open Tinyagent.Providers.Json

let schema =
    schemaRaw """{
      "type": "object",
      "properties": {
        "path":    { "type": "string", "description": "Target file path. Parent dirs are created." },
        "content": { "type": "string", "description": "File contents (UTF-8)." }
      },
      "required": ["path", "content"]
    }"""

let run (input: System.Text.Json.JsonElement) (_emit: string -> unit) : ToolResult =
    match getString input "path", getString input "content" with
    | Some path, Some content ->
        try
            let dir = Path.GetDirectoryName path
            if not (String.IsNullOrEmpty dir) && not (Directory.Exists dir) then
                Directory.CreateDirectory dir |> ignore
            File.WriteAllText(path, content, UTF8Encoding(false))
            let bytes = Encoding.UTF8.GetByteCount content
            ok (sprintf "{\"bytes_written\":%d,\"path\":%s}" bytes (System.Text.Json.JsonSerializer.Serialize path))
        with ex -> fail (sprintf "write: %s" ex.Message)
    | _ -> fail "write: missing 'path' or 'content'"

let tool =
    {
        Name = "write"
        Description = "Write a UTF-8 text file. Creates parent dirs. Overwrites freely."
        InputSchema = schema
        Run = run
    }
