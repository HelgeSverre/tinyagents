module Tinyagent.Providers.Wire

open System
open System.Net.Http
open System.Text.Json
open System.Threading
open System.Threading.Tasks
open Tinyagent.Providers.Json
open Tinyagent.Session

// The two wire formats tinyagent speaks. Everything else (Groq, OpenRouter,
// Ollama, a proxy) is reached by pointing a base URL at one of them.
type Format =
    | OpenAI
    | Anthropic

let formatStr = function
    | OpenAI    -> "openai"
    | Anthropic -> "anthropic"

let formatOfStr = function
    | "openai"    -> Some OpenAI
    | "anthropic" -> Some Anthropic
    | _           -> None

// What a stream pushes to the agent loop. Both wire formats map onto this.
type Delta =
    | TextDelta of string
    | ToolUseStart of callId: string * name: string
    | ToolUseDelta of callId: string * partialJson: string
    | ToolUseStop of callId: string
    | Thinking of string
    | MessageStop of stopReason: string * usage: Log.Usage
    | StreamError of string

type ToolSpec = {
    Name: string
    Description: string
    InputSchema: JsonElement
}

// Provider-neutral conversation, built from JSONL entries. Content blocks are
// Anthropic-shaped (`text`, `tool_use`); each format converts on the way out.
type Turn =
    | User of Log.ContentBlock[]
    | Assistant of Log.ContentBlock[]
    | ToolOutput of callId: string * content: string * isError: bool

type Request = {
    Model: string
    System: string
    Turns: Turn[]
    Tools: ToolSpec[]
    MaxTokens: int
}

// Output budgets: agent turns, and the non-streaming --debug-prompt request
// (Anthropic rejects large max_tokens without streaming).
let maxOutputTokens = 32000
let debugMaxOutputTokens = 1024

// Raised at the first request for a provider whose key is unset.
exception MissingKey of variable: string

let env (name: string) : string option =
    match Environment.GetEnvironmentVariable name with
    | null | "" -> None
    | v -> Some v

let keyVar = function
    | OpenAI    -> "OPENAI_API_KEY"
    | Anthropic -> "ANTHROPIC_API_KEY"

let apiKey (fmt: Format) : string =
    match env (keyVar fmt) with
    | Some k -> k
    | None -> raise (MissingKey (keyVar fmt))

// Up-front check before anything is written: the first unset key among the
// given formats, if any.
let missingKey (formats: Format seq) : string option =
    formats |> Seq.distinct |> Seq.map keyVar |> Seq.tryFind (env >> Option.isNone)

let endpoint (fmt: Format) : string =
    let var, fallback, path =
        match fmt with
        | OpenAI    -> "OPENAI_BASE_URL", "https://api.openai.com/v1", "/chat/completions"
        | Anthropic -> "ANTHROPIC_BASE_URL", "https://api.anthropic.com", "/v1/messages"
    let baseUrl = env var |> Option.defaultValue fallback
    let baseUrl = if baseUrl.EndsWith "/" then baseUrl.Substring(0, baseUrl.Length - 1) else baseUrl
    baseUrl + path

// Text and tool_use blocks pulled out of a neutral content array.
let textOf (blocks: Log.ContentBlock[]) (sep: string) : string =
    blocks
    |> Array.choose (fun b ->
        match getString b "type" with
        | Some "text" -> getString b "text"
        | _ -> None)
    |> String.concat sep

let toolUsesOf (blocks: Log.ContentBlock[]) : (string * string * JsonElement)[] =
    blocks
    |> Array.choose (fun b ->
        match getString b "type" with
        | Some "tool_use" ->
            let input = tryGet b "input" |> Option.defaultWith (fun () -> jsonString "{}")
            Some (getString b "id" |> Option.defaultValue "",
                  getString b "name" |> Option.defaultValue "",
                  input)
        | _ -> None)

let http =
    let h = new HttpClient()
    h.Timeout <- TimeSpan.FromMinutes 10.0
    h

// Pull `error.message` out of an error body when there is one.
let errorMessage (body: string) : string =
    try
        let r = (JsonDocument.Parse body).RootElement
        match tryGet r "error" with
        | Some e when e.ValueKind = JsonValueKind.Object ->
            getString e "message" |> Option.defaultValue body
        | Some e when e.ValueKind = JsonValueKind.String -> e.GetString()
        | _ -> body
    with _ -> body

let jsonPost (url: string) (headers: (string * string) list) (body: string) : HttpRequestMessage =
    let req = new HttpRequestMessage(HttpMethod.Post, url)
    for (k, v) in headers do req.Headers.TryAddWithoutValidation(k, v) |> ignore
    req.Content <- new StringContent(body, Text.Encoding.UTF8, "application/json")
    req

// Non-streaming POST: Ok body on 2xx, Error "HTTP n: body" otherwise.
let send (req: HttpRequestMessage) : Task<Result<string, string>> = task {
    use! resp = http.SendAsync req
    let! body = resp.Content.ReadAsStringAsync()
    return
        if resp.IsSuccessStatusCode then Ok body
        else Error (sprintf "HTTP %d: %s" (int resp.StatusCode) body)
}

// Streaming POST: feeds each SSE event to `onEvent` until it returns false or
// the stream ends. HTTP errors go to `onError` with the provider's message.
let streamSse
        (req: HttpRequestMessage)
        (onEvent: Sse.SseEvent -> bool)
        (onError: string -> unit)
        (ct: CancellationToken) : Task<unit> = task {
    req.Headers.Accept.ParseAdd "text/event-stream"
    use! resp = http.SendAsync(req, HttpCompletionOption.ResponseHeadersRead, ct)
    if not resp.IsSuccessStatusCode then
        let! body = resp.Content.ReadAsStringAsync ct
        onError (sprintf "HTTP %d: %s" (int resp.StatusCode) (errorMessage body))
    else
        use! stream = resp.Content.ReadAsStreamAsync ct
        let events = (Sse.readEvents stream ct).GetAsyncEnumerator ct
        try
            let mutable go = true
            while go do
                let! has = events.MoveNextAsync().AsTask()
                go <- has && onEvent events.Current
        finally
            events.DisposeAsync().AsTask().Wait()
}
