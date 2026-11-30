module Tinyagent.Providers.Anthropic

open System
open System.Collections.Generic
open System.Text.Json
open System.Threading
open System.Threading.Tasks
open Tinyagent.Providers.Json
open Tinyagent.Providers.Wire
open Tinyagent.Session

// Messages API: POST {ANTHROPIC_BASE_URL}/v1/messages, SSE with named events.

let private apiVersion = "2023-06-01"

let private toolResultBlock (callId: string) (content: string) (isError: bool) =
    buildElement (fun w ->
        w.WriteStartObject()
        w.WriteString("type", "tool_result")
        w.WriteString("tool_use_id", callId)
        w.WriteString("content", content)
        if isError then w.WriteBoolean("is_error", true)
        w.WriteEndObject())

// Neutral turns → (role, blocks), merging consecutive same-role turns so
// several tool results land in one user message, ahead of any text.
let private toMessages (turns: Turn[]) : (string * JsonElement[]) list =
    let roleAndBlocks = function
        | User blocks -> "user", blocks
        | Assistant blocks -> "assistant", blocks
        | ToolOutput (cid, content, isError) -> "user", [| toolResultBlock cid content isError |]
    turns
    |> Array.map roleAndBlocks
    |> Array.fold (fun acc (role, blocks) ->
        match acc with
        | (r, prev) :: rest when r = role -> (r, Array.append prev blocks) :: rest
        | _ -> (role, blocks) :: acc) []
    |> List.rev
    |> List.map (fun (role, blocks) ->
        let results, rest = blocks |> Array.partition (fun b -> getString b "type" = Some "tool_result")
        role, Array.append results rest)

let buildBody (req: Request) (stream: bool) : string =
    buildString (fun w ->
        w.WriteStartObject()
        w.WriteString("model", req.Model)
        w.WriteNumber("max_tokens", req.MaxTokens)
        w.WriteString("system", req.System)
        if stream then w.WriteBoolean("stream", true)
        w.WritePropertyName "messages"
        w.WriteStartArray()
        for (role, blocks) in toMessages req.Turns do
            w.WriteStartObject()
            w.WriteString("role", role)
            w.WritePropertyName "content"
            w.WriteStartArray()
            for b in blocks do b.WriteTo w
            w.WriteEndArray()
            w.WriteEndObject()
        w.WriteEndArray()
        if req.Tools.Length > 0 then
            w.WritePropertyName "tools"
            w.WriteStartArray()
            for t in req.Tools do
                w.WriteStartObject()
                w.WriteString("name", t.Name)
                w.WriteString("description", t.Description)
                w.WritePropertyName "input_schema"
                t.InputSchema.WriteTo w
                w.WriteEndObject()
            w.WriteEndArray()
        w.WriteEndObject())

let private httpRequest (req: Request) (stream: bool) =
    jsonPost (endpoint Anthropic)
        [ "x-api-key", apiKey Anthropic
          "anthropic-version", apiVersion ]
        (buildBody req stream)

// One non-streaming request; raw response body.
let complete (req: Request) : Task<Result<string, string>> =
    send (httpRequest req false)

let stream (req: Request) (onDelta: Delta -> unit) (ct: CancellationToken) : Task<unit> =
    let httpReq = httpRequest req true   // raises MissingKey before any I/O
    let toolIds = Dictionary<int, string>()
    let mutable usage : Log.Usage = { InTok = 0; OutTok = 0; CacheRead = 0 }
    let mutable stopReason = "end_turn"
    let mutable stopped = false
    let mutable failed = false
    let fail msg =
        failed <- true
        onDelta (StreamError msg)

    let onEvent (ev: Sse.SseEvent) : bool =
        if String.IsNullOrEmpty ev.Data then true
        else
            try
                let r = (JsonDocument.Parse ev.Data).RootElement
                let idx () = getInt r "index" |> Option.defaultValue 0
                match getString r "type" |> Option.defaultValue ev.EventName with
                | "message_start" ->
                    tryGet r "message" |> Option.bind (fun m -> tryGet m "usage") |> Option.iter (fun u ->
                        usage <- { InTok = getInt u "input_tokens" |> Option.defaultValue 0
                                   OutTok = getInt u "output_tokens" |> Option.defaultValue 0
                                   CacheRead = getInt u "cache_read_input_tokens" |> Option.defaultValue 0 })
                    true
                | "content_block_start" ->
                    match tryGet r "content_block" with
                    | Some cb when getString cb "type" = Some "tool_use" ->
                        let cid = getString cb "id" |> Option.defaultValue ""
                        toolIds.[idx ()] <- cid
                        onDelta (ToolUseStart(cid, getString cb "name" |> Option.defaultValue ""))
                    | _ -> ()
                    true
                | "content_block_delta" ->
                    match tryGet r "delta" with
                    | Some d ->
                        match getString d "type" with
                        | Some "text_delta" -> onDelta (TextDelta (getString d "text" |> Option.defaultValue ""))
                        | Some "input_json_delta" ->
                            match toolIds.TryGetValue (idx ()) with
                            | true, cid -> onDelta (ToolUseDelta(cid, getString d "partial_json" |> Option.defaultValue ""))
                            | _ -> ()
                        | Some "thinking_delta" -> onDelta (Thinking (getString d "thinking" |> Option.defaultValue ""))
                        | _ -> ()
                    | None -> ()
                    true
                | "content_block_stop" ->
                    match toolIds.TryGetValue (idx ()) with
                    | true, cid -> onDelta (ToolUseStop cid)
                    | _ -> ()
                    true
                | "message_delta" ->
                    // message_delta usage is cumulative, not incremental.
                    tryGet r "usage" |> Option.iter (fun u ->
                        usage <- { usage with
                                    OutTok = getInt u "output_tokens" |> Option.defaultValue usage.OutTok
                                    InTok = getInt u "input_tokens" |> Option.defaultValue usage.InTok })
                    tryGet r "delta"
                    |> Option.bind (fun d -> getString d "stop_reason")
                    |> Option.iter (fun sr -> stopReason <- sr)
                    true
                | "message_stop" ->
                    // The final Stop goes out here, after message_delta's usage.
                    stopped <- true
                    onDelta (MessageStop(stopReason, usage))
                    false
                | "error" ->
                    fail (errorMessage ev.Data)
                    false
                | _ -> true
            with ex ->
                fail (sprintf "anthropic parse error: %s (data=%s)" ex.Message ev.Data)
                false

    task {
        do! streamSse httpReq onEvent fail ct
        // A stream that ends without message_stop (proxy, truncated body) still stops.
        if not stopped && not failed then onDelta (MessageStop(stopReason, usage))
    }
