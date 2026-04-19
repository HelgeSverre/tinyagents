module Tinyagent.Providers.Groq

open System
open System.IO
open System.Net.Http
open System.Text
open System.Text.Json
open System.Threading
open System.Threading.Tasks
open Tinyagent.Providers.Json
open Tinyagent.Providers

// OpenAI-compatible streaming chat completions at
// https://api.groq.com/openai/v1/chat/completions
//
// Tool calls are reported as `tool_calls[i].function.{name,arguments}` where
// arguments is a JSON string built up across deltas.

let private endpoint = "https://api.groq.com/openai/v1/chat/completions"

let private http =
    let h = new HttpClient()
    h.Timeout <- TimeSpan.FromMinutes 10.0
    h

let private apiKey () =
    match Environment.GetEnvironmentVariable "GROQ_API_KEY" with
    | null | "" -> failwith "GROQ_API_KEY not set"
    | k -> k

type Delta = Anthropic.Delta

// OpenAI-style messages.
// role: "system" | "user" | "assistant" | "tool"
// content: string | null
// tool_calls?: [{id, type:"function", function:{name, arguments}}]
// tool_call_id: for role=tool
type GroqMsg = {
    Role: string
    Content: string option
    ToolCalls: (string * string * string)[]  // (call_id, name, arguments-as-json-string)
    ToolCallId: string option
}

type ToolSpec = Anthropic.ToolSpec

type StreamRequest = {
    Model: string
    System: string
    Messages: GroqMsg[]
    Tools: ToolSpec[]
}

let private buildBody (req: StreamRequest) (stream: bool) : string =
    use ms = new MemoryStream()
    (
        use w = new Utf8JsonWriter(ms)
        w.WriteStartObject()
        w.WriteString("model", req.Model)
        if stream then w.WriteBoolean("stream", true)

        w.WritePropertyName "messages"
        w.WriteStartArray()

        // system message first
        w.WriteStartObject()
        w.WriteString("role", "system")
        w.WriteString("content", req.System)
        w.WriteEndObject()

        for m in req.Messages do
            w.WriteStartObject()
            w.WriteString("role", m.Role)
            match m.Content with
            | Some s -> w.WriteString("content", s)
            | None -> w.WriteNull "content"
            match m.ToolCallId with
            | Some id -> w.WriteString("tool_call_id", id)
            | None -> ()
            if m.ToolCalls.Length > 0 then
                w.WritePropertyName "tool_calls"
                w.WriteStartArray()
                for (cid, name, args) in m.ToolCalls do
                    w.WriteStartObject()
                    w.WriteString("id", cid)
                    w.WriteString("type", "function")
                    w.WritePropertyName "function"
                    w.WriteStartObject()
                    w.WriteString("name", name)
                    w.WriteString("arguments", args)
                    w.WriteEndObject()
                    w.WriteEndObject()
                w.WriteEndArray()
            w.WriteEndObject()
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

        w.WriteEndObject()
    )
    Encoding.UTF8.GetString(ms.ToArray())

let stream (req: StreamRequest) (ct: CancellationToken) : System.Collections.Generic.IAsyncEnumerable<Delta> =
    let bodyJson = buildBody req true
    { new System.Collections.Generic.IAsyncEnumerable<Delta> with
        member _.GetAsyncEnumerator ct2 =
            let linkedCts = CancellationTokenSource.CreateLinkedTokenSource(ct, ct2)
            let mutable initialized = false
            let mutable sseEnum: System.Collections.Generic.IAsyncEnumerator<Sse.SseEvent> = Unchecked.defaultof<_>
            let mutable httpResp: HttpResponseMessage = null
            let mutable httpStream: Stream = null
            let mutable current = Unchecked.defaultof<Delta>
            let mutable sawFinish = false

            // Queue of deltas to emit; we may produce several per SSE event.
            let pending = System.Collections.Generic.Queue<Delta>()

            // Tool call state per index.
            let toolIdByIdx = System.Collections.Generic.Dictionary<int, string>()
            let toolNameByIdx = System.Collections.Generic.Dictionary<int, string>()
            let toolStarted = System.Collections.Generic.HashSet<int>()
            let mutable inTok = 0
            let mutable outTok = 0

            let initAsync () = task {
                let httpReq = new HttpRequestMessage(HttpMethod.Post, endpoint)
                httpReq.Headers.Add("Authorization", "Bearer " + apiKey())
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

            let processChunk (data: string) =
                try
                    let doc = JsonDocument.Parse data
                    let r = doc.RootElement
                    match tryGet r "usage" with
                    | Some u ->
                        inTok <- getInt u "prompt_tokens" |> Option.defaultValue inTok
                        outTok <- getInt u "completion_tokens" |> Option.defaultValue outTok
                    | None -> ()
                    match tryGet r "choices" with
                    | Some choices when choices.ValueKind = JsonValueKind.Array ->
                        for ch in choices.EnumerateArray() do
                            let finish = getString ch "finish_reason"
                            match tryGet ch "delta" with
                            | Some d ->
                                match tryGet d "content" with
                                | Some c when c.ValueKind = JsonValueKind.String ->
                                    let txt = c.GetString()
                                    if not (String.IsNullOrEmpty txt) then
                                        pending.Enqueue(Anthropic.TextDelta txt)
                                | _ -> ()
                                match tryGet d "tool_calls" with
                                | Some tcs when tcs.ValueKind = JsonValueKind.Array ->
                                    for tc in tcs.EnumerateArray() do
                                        let idx = getInt tc "index" |> Option.defaultValue 0
                                        let cid = getString tc "id"
                                        cid |> Option.iter (fun v -> toolIdByIdx.[idx] <- v)
                                        match tryGet tc "function" with
                                        | Some fn ->
                                            let nm = getString fn "name"
                                            nm |> Option.iter (fun v -> toolNameByIdx.[idx] <- v)
                                            let args = getString fn "arguments" |> Option.defaultValue ""
                                            let hasId = toolIdByIdx.ContainsKey idx
                                            let hasName = toolNameByIdx.ContainsKey idx
                                            if hasId && hasName && not (toolStarted.Contains idx) then
                                                toolStarted.Add idx |> ignore
                                                pending.Enqueue(Anthropic.ToolUseStart(toolIdByIdx.[idx], toolNameByIdx.[idx]))
                                            if args <> "" && hasId then
                                                pending.Enqueue(Anthropic.ToolUseDelta(toolIdByIdx.[idx], args))
                                        | None -> ()
                                | _ -> ()
                            | None -> ()
                            match finish with
                            | Some fr when fr <> "" ->
                                // emit ToolUseStop for every started tool, then MessageStop.
                                for KeyValue(_, cid) in toolIdByIdx do
                                    pending.Enqueue(Anthropic.ToolUseStop cid)
                                pending.Enqueue(Anthropic.MessageStop(
                                    (if fr = "tool_calls" then "tool_use" else fr),
                                    inTok, outTok, 0))
                                sawFinish <- true
                            | _ -> ()
                    | _ -> ()
                with ex ->
                    pending.Enqueue(Anthropic.StreamError (sprintf "groq parse error: %s (data=%s)" ex.Message data))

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
                                pending.Enqueue(Anthropic.StreamError m)
                                sawFinish <- true
                            | Ok () -> ()
                        let mutable emit = false
                        let mutable ended = false
                        // drain queue first
                        if pending.Count > 0 then
                            current <- pending.Dequeue()
                            emit <- true
                        while not emit && not ended do
                            let! has = sseEnum.MoveNextAsync()
                            if not has then ended <- true
                            else
                                let ev = sseEnum.Current
                                let data = ev.Data
                                if data = "[DONE]" then ended <- true
                                elif String.IsNullOrEmpty data then ()
                                else
                                    processChunk data
                                    if pending.Count > 0 then
                                        current <- pending.Dequeue()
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
