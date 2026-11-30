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

// Connect timeout 30 s; no overall timeout (long turns are legitimate). A
// stalled stream is caught by the idle timeout in `streamSse` instead.
let http =
    let handler = new SocketsHttpHandler(ConnectTimeout = TimeSpan.FromSeconds 30.0)
    let h = new HttpClient(handler)
    h.Timeout <- Timeout.InfiniteTimeSpan
    h

// Seconds without a byte before a streaming request is abandoned:
// TINYAGENT_IDLE_TIMEOUT, default 120.
let idleTimeoutSeconds () : float =
    match env "TINYAGENT_IDLE_TIMEOUT" |> Option.map (fun v ->
            Double.TryParse(v, Globalization.NumberStyles.Float, Globalization.CultureInfo.InvariantCulture)) with
    | Some (true, s) when s > 0.0 -> s
    | _ -> 120.0

// Raised when a streaming request receives nothing for `seconds`.
exception IdleTimeout of seconds: float

// A response stream whose every read gets a fresh idle deadline: the timer
// restarts on each chunk, so only a silent connection trips it.
type private IdleStream(inner: IO.Stream, idle: TimeSpan, outer: CancellationToken) =
    inherit IO.Stream()
    let guard (read: CancellationToken -> Task<int>) (ct: CancellationToken) : Task<int> = task {
        use cts = CancellationTokenSource.CreateLinkedTokenSource(outer, ct)
        cts.CancelAfter idle
        try
            return! read cts.Token
        with :? OperationCanceledException when not outer.IsCancellationRequested && not ct.IsCancellationRequested ->
            return raise (IdleTimeout idle.TotalSeconds)
    }
    override _.CanRead = true
    override _.CanSeek = false
    override _.CanWrite = false
    override _.Length = raise (NotSupportedException())
    override _.Position with get () = raise (NotSupportedException()) and set _ = raise (NotSupportedException())
    override _.Flush() = ()
    override _.Seek(_, _) = raise (NotSupportedException())
    override _.SetLength _ = raise (NotSupportedException())
    override _.Write(_, _, _) = raise (NotSupportedException())
    override this.Read(buffer: byte[], offset: int, count: int) =
        this.ReadAsync(buffer, offset, count, CancellationToken.None).GetAwaiter().GetResult()
    override _.ReadAsync(buffer: byte[], offset: int, count: int, ct: CancellationToken) =
        guard (fun t -> inner.ReadAsync(buffer, offset, count, t)) ct
    override _.ReadAsync(buffer: Memory<byte>, ct: CancellationToken) =
        ValueTask<int>(guard (fun t -> inner.ReadAsync(buffer, t).AsTask()) ct)
    override _.Dispose(disposing: bool) =
        if disposing then inner.Dispose()
        base.Dispose disposing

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
    let idle = TimeSpan.FromSeconds(idleTimeoutSeconds ())
    // Waiting for the response headers counts as idle too.
    use headersCts = CancellationTokenSource.CreateLinkedTokenSource ct
    headersCts.CancelAfter idle
    let! resp =
        task {
            try
                return! http.SendAsync(req, HttpCompletionOption.ResponseHeadersRead, headersCts.Token)
            with :? OperationCanceledException when not ct.IsCancellationRequested ->
                return raise (IdleTimeout idle.TotalSeconds)
        }
    use resp = resp
    headersCts.CancelAfter Timeout.InfiniteTimeSpan
    if not resp.IsSuccessStatusCode then
        let! body = resp.Content.ReadAsStringAsync ct
        // The provider's `error.message` only (SPEC → Transcript format).
        match (errorMessage body).Trim() with
        | "" -> onError (sprintf "HTTP %d" (int resp.StatusCode))
        | msg -> onError msg
    else
        let! raw = resp.Content.ReadAsStreamAsync ct
        use stream = new IdleStream(raw, idle, ct)
        let events = (Sse.readEvents stream ct).GetAsyncEnumerator ct
        try
            let mutable go = true
            while go do
                let! has = events.MoveNextAsync().AsTask()
                go <- has && onEvent events.Current
        finally
            events.DisposeAsync().AsTask().Wait()
}
