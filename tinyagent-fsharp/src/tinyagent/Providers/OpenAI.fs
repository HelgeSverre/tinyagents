module Tinyagent.Providers.OpenAI

open System
open System.Collections.Generic
open System.Text.Json
open System.Threading
open System.Threading.Tasks
open Tinyagent.Providers.Json
open Tinyagent.Providers.Wire
open Tinyagent.Session

// Chat Completions: POST {OPENAI_BASE_URL}/chat/completions, `data:` lines only,
// `data: [DONE]` ends the stream. Tool calls arrive as fragments keyed by index.

// OPENAI_REASONING_EFFORT: unset → "none" (required for function tools on
// reasoning models), set but empty → omit the field.
let private reasoningEffort () : string option =
    match Environment.GetEnvironmentVariable "OPENAI_REASONING_EFFORT" with
    | null -> Some "none"
    | "" -> None
    | v -> Some v

let private writeMessage (w: Utf8JsonWriter) (turn: Turn) =
    w.WriteStartObject()
    match turn with
    | User blocks ->
        w.WriteString("role", "user")
        w.WriteString("content", textOf blocks "\n")
    | Assistant blocks ->
        w.WriteString("role", "assistant")
        match textOf blocks "" with
        | "" -> w.WriteNull "content"
        | text -> w.WriteString("content", text)
        match toolUsesOf blocks with
        | [||] -> ()
        | calls ->
            w.WritePropertyName "tool_calls"
            w.WriteStartArray()
            for (cid, name, input) in calls do
                w.WriteStartObject()
                w.WriteString("id", cid)
                w.WriteString("type", "function")
                w.WritePropertyName "function"
                w.WriteStartObject()
                w.WriteString("name", name)
                w.WriteString("arguments", elementToString input)
                w.WriteEndObject()
                w.WriteEndObject()
            w.WriteEndArray()
    | ToolOutput (cid, content, isError) ->
        // Chat Completions has no error flag on tool results.
        w.WriteString("role", "tool")
        w.WriteString("tool_call_id", cid)
        w.WriteString("content", if isError then "Error: " + content else content)
    w.WriteEndObject()

let buildBody (req: Request) (stream: bool) : string =
    buildString (fun w ->
        w.WriteStartObject()
        w.WriteString("model", req.Model)
        if stream then
            w.WriteBoolean("stream", true)
            w.WritePropertyName "stream_options"
            w.WriteStartObject()
            w.WriteBoolean("include_usage", true)
            w.WriteEndObject()
        w.WriteNumber("max_completion_tokens", req.MaxTokens)
        reasoningEffort () |> Option.iter (fun e -> w.WriteString("reasoning_effort", e))
        w.WritePropertyName "messages"
        w.WriteStartArray()
        w.WriteStartObject()
        w.WriteString("role", "system")
        w.WriteString("content", req.System)
        w.WriteEndObject()
        for t in req.Turns do writeMessage w t
        w.WriteEndArray()
        if req.Tools.Length > 0 then
            w.WritePropertyName "tools"
            w.WriteStartArray()
            for t in req.Tools do
                w.WriteStartObject()
                w.WriteString("type", "function")
                w.WritePropertyName "function"
                w.WriteStartObject()
                w.WriteString("name", t.Name)
                w.WriteString("description", t.Description)
                w.WritePropertyName "parameters"
                t.InputSchema.WriteTo w
                w.WriteEndObject()
                w.WriteEndObject()
            w.WriteEndArray()
        w.WriteEndObject())

let private httpRequest (req: Request) (stream: bool) =
    jsonPost (endpoint OpenAI)
        [ "Authorization", "Bearer " + apiKey OpenAI ]
        (buildBody req stream)

let complete (req: Request) : Task<Result<string, string>> =
    send (httpRequest req false)

let private stopReasonOf = function
    | Some "tool_calls" -> "tool_use"
    | Some "length" -> "max_tokens"
    | _ -> "end_turn"

let stream (req: Request) (onDelta: Delta -> unit) (ct: CancellationToken) : Task<unit> =
    let httpReq = httpRequest req true   // raises MissingKey before any I/O
    let callIds = Dictionary<int, string>()
    let started = ResizeArray<string>()
    let mutable finish : string option = None
    let mutable usage : Log.Usage = { InTok = 0; OutTok = 0; CacheRead = 0 }
    let mutable failed = false

    let fail msg =
        failed <- true
        onDelta (StreamError msg)

    let onToolCall (tc: JsonElement) =
        let idx = getInt tc "index" |> Option.defaultValue 0
        let fn = tryGet tc "function"
        if not (callIds.ContainsKey idx) then
            match getString tc "id" with
            | Some cid ->
                callIds.[idx] <- cid
                started.Add cid
                let name = fn |> Option.bind (fun f -> getString f "name") |> Option.defaultValue ""
                onDelta (ToolUseStart(cid, name))
            | None -> ()
        match callIds.TryGetValue idx, fn |> Option.bind (fun f -> getString f "arguments") with
        | (true, cid), Some args when args <> "" -> onDelta (ToolUseDelta(cid, args))
        | _ -> ()

    let onEvent (ev: Sse.SseEvent) : bool =
        match ev.Data with
        | "[DONE]" -> false
        | "" -> true
        | data ->
            try
                let r = (JsonDocument.Parse data).RootElement
                match tryGet r "error" with
                | Some _ ->
                    fail (errorMessage data)
                    false
                | None ->
                    match tryGet r "usage" with
                    | Some u when u.ValueKind = JsonValueKind.Object ->
                        let cached =
                            tryGet u "prompt_tokens_details"
                            |> Option.bind (fun d -> if d.ValueKind = JsonValueKind.Object then getInt d "cached_tokens" else None)
                        usage <- { InTok = getInt u "prompt_tokens" |> Option.defaultValue 0
                                   OutTok = getInt u "completion_tokens" |> Option.defaultValue 0
                                   CacheRead = cached |> Option.defaultValue 0 }
                    | _ -> ()
                    match getArray r "choices" with
                    | [||] -> ()
                    | choices ->
                        let ch = choices.[0]
                        match tryGet ch "delta" with
                        | Some d when d.ValueKind = JsonValueKind.Object ->
                            match getString d "content" with
                            | Some text when text <> "" -> onDelta (TextDelta text)
                            | _ -> ()
                            getArray d "tool_calls" |> Array.iter onToolCall
                        | _ -> ()
                        match getString ch "finish_reason" with
                        | Some fr -> finish <- Some fr
                        | None -> ()
                    true
            with ex ->
                fail (sprintf "openai parse error: %s (data=%s)" ex.Message data)
                false

    task {
        do! streamSse httpReq onEvent fail ct
        // Usage arrives in the chunk after finish_reason, so stop at stream end.
        if not failed then
            for cid in started do onDelta (ToolUseStop cid)
            onDelta (MessageStop(stopReasonOf finish, usage))
    }
