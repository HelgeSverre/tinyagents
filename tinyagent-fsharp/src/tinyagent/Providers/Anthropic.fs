module Tinyagent.Providers.Anthropic

open System
open System.IO
open System.Net.Http
open System.Net.Http.Headers
open System.Text
open System.Text.Json
open System.Threading
open System.Threading.Tasks
open Tinyagent.Providers.Json
open Tinyagent.Providers

// Provider delta — what a streaming iteration yields.
type Delta =
    | TextDelta of string
    | ToolUseStart of callId: string * name: string
    | ToolUseDelta of callId: string * partialJson: string
    | ToolUseStop of callId: string
    | Thinking of string
    | MessageStop of stopReason: string * inTok: int * outTok: int * cacheRead: int
    | StreamError of string

// Provider message (what we send). content is an array of JSON blocks.
type ProviderMessage = {
    Role: string          // "user" | "assistant"
    Content: JsonElement[] // each block as-is; provider-shaped
}

// Tool schema descriptor we send in each request.
type ToolSpec = {
    Name: string
    Description: string
    InputSchema: JsonElement
}

let private endpoint = "https://api.anthropic.com/v1/messages"
let private apiVersion = "2023-06-01"

let private http =
    let h = new HttpClient()
    h.Timeout <- TimeSpan.FromMinutes 10.0
    h

let private apiKey () =
    match Environment.GetEnvironmentVariable "ANTHROPIC_API_KEY" with
    | null | "" -> failwith "ANTHROPIC_API_KEY not set"
    | k -> k

let private writeTools (w: Utf8JsonWriter) (tools: ToolSpec[]) =
    w.WritePropertyName "tools"
    w.WriteStartArray()
    for t in tools do
        w.WriteStartObject()
        w.WriteString("name", t.Name)
        w.WriteString("description", t.Description)
        w.WritePropertyName "input_schema"
        t.InputSchema.WriteTo w
        w.WriteEndObject()
    w.WriteEndArray()

let private writeMessages (w: Utf8JsonWriter) (messages: ProviderMessage[]) =
    w.WritePropertyName "messages"
    w.WriteStartArray()
    for m in messages do
        w.WriteStartObject()
        w.WriteString("role", m.Role)
        w.WritePropertyName "content"
        w.WriteStartArray()
        for c in m.Content do c.WriteTo w
        w.WriteEndArray()
        w.WriteEndObject()
    w.WriteEndArray()

let private buildRequestBody
        (model: string) (maxTokens: int)
        (system: string) (messages: ProviderMessage[])
        (tools: ToolSpec[]) (stream: bool) : string =
    use ms = new MemoryStream()
    (
        use w = new Utf8JsonWriter(ms)
        w.WriteStartObject()
        w.WriteString("model", model)
        w.WriteNumber("max_tokens", maxTokens)
        w.WriteString("system", system)
        if stream then w.WriteBoolean("stream", true)
        writeMessages w messages
        if tools.Length > 0 then writeTools w tools
        w.WriteEndObject()
    )
    Encoding.UTF8.GetString(ms.ToArray())

// Non-streaming debug call: returns raw JSON response body.
let debugPrompt (model: string) (prompt: string) : Task<string> = task {
    let req = new HttpRequestMessage(HttpMethod.Post, endpoint)
    req.Headers.Add("x-api-key", apiKey())
    req.Headers.Add("anthropic-version", apiVersion)
    let bodyJson =
        buildRequestBody model 1024 "You are a terse assistant." [|
            {
                Role = "user"
                Content = [|
                    buildElement (fun w ->
                        w.WriteStartObject()
                        w.WriteString("type", "text")
                        w.WriteString("text", prompt)
                        w.WriteEndObject())
                |]
            }
        |] [||] false
    req.Content <- new StringContent(bodyJson, Encoding.UTF8, "application/json")
    let! resp = http.SendAsync(req)
    let! body = resp.Content.ReadAsStringAsync()
    if not resp.IsSuccessStatusCode then
        return sprintf "{\"error\":\"HTTP %d\",\"body\":%s}" (int resp.StatusCode) (JsonSerializer.Serialize body)
    else
        return body
}

// Streaming call. Returns an IAsyncEnumerable<Delta>.
// We parse SSE events and emit Deltas. We accumulate partial tool-use JSON internally
// so the caller can just react to deltas or finalized events.
type StreamRequest = {
    Model: string
    MaxTokens: int
    System: string
    Messages: ProviderMessage[]
    Tools: ToolSpec[]
}

let stream (req: StreamRequest) (ct: CancellationToken) : System.Collections.Generic.IAsyncEnumerable<Delta> =
    let bodyJson = buildRequestBody req.Model req.MaxTokens req.System req.Messages req.Tools true
    { new System.Collections.Generic.IAsyncEnumerable<Delta> with
        member _.GetAsyncEnumerator ct2 =
            let linkedCts = CancellationTokenSource.CreateLinkedTokenSource(ct, ct2)
            let mutable initialized = false
            let mutable sseEnum: System.Collections.Generic.IAsyncEnumerator<Sse.SseEvent> = Unchecked.defaultof<_>
            let mutable httpResp: HttpResponseMessage = null
            let mutable httpStream: Stream = null
            let mutable current = Unchecked.defaultof<Delta>

            // track partial tool_use blocks by index
            let toolCallIds = System.Collections.Generic.Dictionary<int, string>()
            let toolNames = System.Collections.Generic.Dictionary<int, string>()
            let mutable inTok = 0
            let mutable outTok = 0
            let mutable cacheRead = 0

            let initAsync () = task {
                let httpReq = new HttpRequestMessage(HttpMethod.Post, endpoint)
                httpReq.Headers.Add("x-api-key", apiKey())
                httpReq.Headers.Add("anthropic-version", apiVersion)
                httpReq.Headers.Accept.ParseAdd("text/event-stream")
                httpReq.Content <- new StringContent(bodyJson, Encoding.UTF8, "application/json")
                let! resp = http.SendAsync(httpReq, HttpCompletionOption.ResponseHeadersRead, linkedCts.Token)
                httpResp <- resp
                if not resp.IsSuccessStatusCode then
                    let! body = resp.Content.ReadAsStringAsync()
                    return Error (sprintf "HTTP %d: %s" (int resp.StatusCode) body)
                else
                    let! s = resp.Content.ReadAsStreamAsync(linkedCts.Token)
                    httpStream <- s
                    let src = Sse.readEvents s linkedCts.Token
                    sseEnum <- src.GetAsyncEnumerator(linkedCts.Token)
                    return Ok ()
            }

            { new System.Collections.Generic.IAsyncEnumerator<Delta> with
                member _.Current = current
                member _.MoveNextAsync() =
                    ValueTask<bool>(task {
                        let mutable earlyReturn = None
                        if not initialized then
                            initialized <- true
                            let! r = initAsync ()
                            match r with
                            | Error m ->
                                current <- StreamError m
                                earlyReturn <- Some true
                            | Ok () -> ()

                        let mutable emit = false
                        let mutable ended = earlyReturn.IsSome
                        while not emit && not ended do
                            let! has = sseEnum.MoveNextAsync()
                            if not has then ended <- true
                            else
                                let ev = sseEnum.Current
                                if String.IsNullOrEmpty ev.Data then ()
                                else
                                    try
                                        let doc = JsonDocument.Parse(ev.Data)
                                        let r = doc.RootElement
                                        let ty = getString r "type" |> Option.defaultValue ev.EventName
                                        match ty with
                                        | "content_block_start" ->
                                            let idx = getInt r "index" |> Option.defaultValue 0
                                            match tryGet r "content_block" with
                                            | Some cb ->
                                                let kind = getString cb "type" |> Option.defaultValue ""
                                                if kind = "tool_use" then
                                                    let callId = getString cb "id" |> Option.defaultValue ""
                                                    let name = getString cb "name" |> Option.defaultValue ""
                                                    toolCallIds.[idx] <- callId
                                                    toolNames.[idx] <- name
                                                    current <- ToolUseStart(callId, name)
                                                    emit <- true
                                            | None -> ()
                                        | "content_block_delta" ->
                                            let idx = getInt r "index" |> Option.defaultValue 0
                                            match tryGet r "delta" with
                                            | Some d ->
                                                let dkind = getString d "type" |> Option.defaultValue ""
                                                match dkind with
                                                | "text_delta" ->
                                                    let t = getString d "text" |> Option.defaultValue ""
                                                    current <- TextDelta t
                                                    emit <- true
                                                | "input_json_delta" ->
                                                    let partial = getString d "partial_json" |> Option.defaultValue ""
                                                    let cid =
                                                        match toolCallIds.TryGetValue idx with
                                                        | true, v -> v
                                                        | _ -> ""
                                                    current <- ToolUseDelta(cid, partial)
                                                    emit <- true
                                                | "thinking_delta" ->
                                                    let t = getString d "thinking" |> Option.defaultValue ""
                                                    current <- Thinking t
                                                    emit <- true
                                                | _ -> ()
                                            | None -> ()
                                        | "content_block_stop" ->
                                            let idx = getInt r "index" |> Option.defaultValue 0
                                            match toolCallIds.TryGetValue idx with
                                            | true, cid ->
                                                current <- ToolUseStop cid
                                                emit <- true
                                            | _ -> ()
                                        | "message_delta" ->
                                            match tryGet r "delta" with
                                            | Some d ->
                                                let sr = getString d "stop_reason"
                                                match tryGet r "usage" with
                                                | Some u ->
                                                    outTok <- outTok + (getInt u "output_tokens" |> Option.defaultValue 0)
                                                | None -> ()
                                                match sr with
                                                | Some r ->
                                                    current <- MessageStop(r, inTok, outTok, cacheRead)
                                                    emit <- true
                                                | None -> ()
                                            | None -> ()
                                        | "message_start" ->
                                            match tryGet r "message" with
                                            | Some msg ->
                                                match tryGet msg "usage" with
                                                | Some u ->
                                                    inTok <- getInt u "input_tokens" |> Option.defaultValue 0
                                                    cacheRead <- getInt u "cache_read_input_tokens" |> Option.defaultValue 0
                                                    outTok <- getInt u "output_tokens" |> Option.defaultValue 0
                                                | None -> ()
                                            | None -> ()
                                        | "message_stop" ->
                                            ()
                                        | "error" ->
                                            let msg =
                                                match tryGet r "error" with
                                                | Some e -> getString e "message" |> Option.defaultValue ev.Data
                                                | None -> ev.Data
                                            current <- StreamError msg
                                            emit <- true
                                        | _ -> ()
                                    with ex ->
                                        current <- StreamError (sprintf "parse error: %s (data=%s)" ex.Message ev.Data)
                                        emit <- true
                        match earlyReturn with
                        | Some v -> return v
                        | None -> return emit
                    })
                member _.DisposeAsync() =
                    ValueTask(task {
                        try
                            if not (isNull (box sseEnum)) then
                                let! _ = sseEnum.DisposeAsync()
                                ()
                        with _ -> ()
                        if not (isNull httpStream) then httpStream.Dispose()
                        if not (isNull httpResp) then httpResp.Dispose()
                        linkedCts.Dispose()
                    })
            }
    }
