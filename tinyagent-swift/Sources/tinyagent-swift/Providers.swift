// Provider layer: agent → (provider, model) resolution, the provider-neutral
// conversation shape, and the two wire formats (OpenAI Chat Completions and
// Anthropic Messages) behind one `Provider` protocol that yields one
// `ProviderDelta` stream.
//
// The session log is always Anthropic-shaped (SPEC §JSONL stays
// provider-neutral). `ContentBlock` mirrors that shape in memory; each
// provider converts it to its own wire format only when building a request.

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// MARK: - Agents + resolution

enum AgentKind: String, CaseIterable, Sendable {
    case explorer, planner, coder
}

enum ProviderKind: String, CaseIterable, Sendable {
    case openai, anthropic

    var keyVariable: String {
        switch self {
        case .openai: "OPENAI_API_KEY"
        case .anthropic: "ANTHROPIC_API_KEY"
        }
    }

    var baseURLVariable: String {
        switch self {
        case .openai: "OPENAI_BASE_URL"
        case .anthropic: "ANTHROPIC_BASE_URL"
        }
    }

    var defaultBaseURL: String {
        switch self {
        case .openai: "https://api.openai.com/v1"
        case .anthropic: "https://api.anthropic.com"
        }
    }

    var path: String {
        switch self {
        case .openai: "/chat/completions"
        case .anthropic: "/v1/messages"
        }
    }

    func defaultModel(for agent: AgentKind) -> String {
        switch (self, agent) {
        case (.openai, _): "gpt-6-luna"
        case (.anthropic, .explorer): "claude-haiku-5-5"
        case (.anthropic, .planner), (.anthropic, .coder): "claude-opus-5-5"
        }
    }

    /// `{BASE_URL}{path}`, with one trailing `/` stripped from the base.
    func endpoint(env: [String: String]) -> String {
        var base = env[baseURLVariable].flatMap { $0.isEmpty ? nil : $0 } ?? defaultBaseURL
        if base.hasSuffix("/") { base.removeLast() }
        return base + path
    }
}

enum ConfigError: Error, CustomStringConvertible {
    case unknownProvider(variable: String, value: String)

    var description: String {
        switch self {
        case let .unknownProvider(variable, value):
            let known = ProviderKind.allCases.map(\.rawValue).joined(separator: " | ")
            return "\(variable)=\(value): unknown provider (expected \(known))"
        }
    }
}

struct ModelChoice: Sendable, Equatable {
    let provider: ProviderKind
    let model: String

    /// `TINYAGENT_<AGENT>_PROVIDER` → `TINYAGENT_PROVIDER` → `openai`;
    /// `TINYAGENT_<AGENT>_MODEL` → `TINYAGENT_MODEL` → provider default.
    static func resolve(
        _ agent: AgentKind,
        env: [String: String] = ProcessInfo.processInfo.environment
    ) throws(ConfigError) -> ModelChoice {
        func lookup(_ suffix: String) -> (variable: String, value: String)? {
            ["TINYAGENT_\(agent.rawValue.uppercased())_\(suffix)", "TINYAGENT_\(suffix)"]
                .lazy
                .compactMap { name in env[name].flatMap { $0.isEmpty ? nil : (name, $0) } }
                .first
        }
        let provider: ProviderKind
        if let (variable, value) = lookup("PROVIDER") {
            guard let kind = ProviderKind(rawValue: value) else {
                throw .unknownProvider(variable: variable, value: value)
            }
            provider = kind
        } else {
            provider = .openai
        }
        let model = lookup("MODEL")?.value ?? provider.defaultModel(for: agent)
        return ModelChoice(provider: provider, model: model)
    }

    /// Resolve every agent up front so an unknown provider fails at startup.
    static func resolveAll(
        env: [String: String] = ProcessInfo.processInfo.environment
    ) throws(ConfigError) -> [AgentKind: ModelChoice] {
        var out: [AgentKind: ModelChoice] = [:]
        for agent in AgentKind.allCases {
            out[agent] = try resolve(agent, env: env)
        }
        return out
    }
}

// MARK: - Errors

enum ProviderError: Error, CustomStringConvertible {
    case missingApiKey(variable: String)
    case badEndpoint(String)
    case http(status: Int, body: Data)
    case api(String)
    case transport(String)
    /// SPEC §Providers → Timeouts: no bytes for the idle timeout.
    case idleTimeout(provider: ProviderKind, seconds: Double)

    var description: String {
        switch self {
        case .missingApiKey(let variable):
            return "\(variable) not set"
        case .badEndpoint(let url):
            return "invalid endpoint URL: \(url)"
        case let .http(status, body):
            // The transcript shows the provider's `error.message` only.
            return Self.errorMessage(in: body) ?? "HTTP \(status): \(String(decoding: body, as: UTF8.self))"
        case .api(let msg):
            return msg
        case .transport(let msg):
            return "transport error: \(msg)"
        case let .idleTimeout(provider, seconds):
            let n = seconds == seconds.rounded() ? String(Int(seconds)) : String(seconds)
            return "no data from \(provider.rawValue) for \(n)s"
        }
    }

    /// `error.message` from a `{"error":{…}}` body (or a bare `{"error":"…"}`).
    static func errorMessage(in body: Data) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return nil }
        return errorMessage(in: obj)
    }

    static func errorMessage(in obj: [String: Any]) -> String? {
        switch obj["error"] {
        case let e as [String: Any]: (e["message"] as? String) ?? "\(e)"
        case let s as String: s
        default: nil
        }
    }
}

// MARK: - Neutral conversation shape

enum ContentBlock: Sendable {
    case text(String)
    /// `inputJson` is the raw JSON object text (never empty — `{}` at minimum).
    case toolUse(id: String, name: String, inputJson: String)
    case toolResult(toolUseId: String, content: String, isError: Bool)

    /// Anthropic content-block JSON — also the on-disk JSONL shape.
    var anthropicJSON: String {
        switch self {
        case .text(let t):
            return "{\"type\":\"text\",\"text\":\(jsonQuote(t))}"
        case let .toolUse(id, name, inputJson):
            let input = inputJson.isEmpty ? "{}" : inputJson
            return "{\"type\":\"tool_use\",\"id\":\(jsonQuote(id)),\"name\":\(jsonQuote(name)),\"input\":\(input)}"
        case let .toolResult(id, content, isError):
            return "{\"type\":\"tool_result\",\"tool_use_id\":\(jsonQuote(id)),\"content\":\(jsonQuote(content))"
                + (isError ? ",\"is_error\":true}" : "}")
        }
    }
}

func encodeBlocksAsJsonArray(_ blocks: [ContentBlock]) -> String {
    "[" + blocks.map(\.anthropicJSON).joined(separator: ",") + "]"
}

struct Message: Sendable {
    var role: Role
    var blocks: [ContentBlock]
}

struct ChatRequest: Sendable {
    var model: String
    var system: String?
    var messages: [Message]
    var tools: [ToolSchema]
    var maxTokens: Int = 32_000
}

/// Rebuild the conversation for `agent` from parsed JSONL entries, applying
/// the SPEC's request repairs (the log itself is never rewritten). Rule 0
/// (start at a user turn) is applied by `SafeBuffer.window` before this.
///
/// - only `message` / `tool_result` entries tagged with `agent` are kept, and
///   everything between a `delegate_start` and its `delegate_end` issued by
///   `agent` is dropped (sub-agent turns must not split a caller's pair);
/// - standalone `tool_use` entries are skipped: calls come from the assistant
///   message's `content`, so they are never sent twice;
/// - a duplicate tool_use `call_id` keeps the first occurrence;
/// - a `tool_result` attaches only to an open call of the last assistant
///   message; one with no open call is dropped;
/// - a call left without a result gets a synthetic error result;
/// - empty text blocks are dropped; consecutive same-role messages merge, so
///   one assistant turn's results land in one user message, before its text.
func conversation(from entries: [[String: Any]], agent: String) -> [Message] {
    var out: [Message] = []
    var pending: [String] = []
    var seenCalls: Set<String> = []
    var skippingDelegate: String?

    func push(_ role: Role, _ blocks: [ContentBlock]) {
        guard !blocks.isEmpty else { return }
        if out.last?.role == role {
            out[out.count - 1].blocks += blocks
        } else {
            out.append(Message(role: role, blocks: blocks))
        }
    }
    func closePending() {
        push(.user, pending.map {
            .toolResult(toolUseId: $0, content: "[tool call interrupted: no result recorded]", isError: true)
        })
        pending.removeAll()
    }
    func taggedForAgent(_ obj: [String: Any]) -> Bool {
        (obj["agent"] as? String).map { $0 == agent } ?? true
    }

    for obj in entries {
        let type = obj["type"] as? String
        if let parent = skippingDelegate {
            if type == "delegate_end", obj["parent_call_id"] as? String == parent { skippingDelegate = nil }
            continue
        }
        switch type {
        case "delegate_start":
            if obj["from"] as? String == agent { skippingDelegate = obj["parent_call_id"] as? String ?? "" }
        case "message":
            guard taggedForAgent(obj),
                  let role = (obj["role"] as? String).flatMap(Role.init(rawValue:)),
                  role != .system else { continue }
            let blocks = (obj["content"] as? [[String: Any]] ?? [])
                .compactMap(contentBlock(from:))
                .filter { block in
                    guard case let .toolUse(id, _, _) = block else { return true }
                    return seenCalls.insert(id).inserted
                }
            guard !blocks.isEmpty else { continue }
            closePending()
            push(role, blocks)
            if role == .assistant {
                pending = blocks.compactMap { if case let .toolUse(id, _, _) = $0 { id } else { nil } }
            }
        case "tool_result":
            guard taggedForAgent(obj),
                  let callId = obj["call_id"] as? String,
                  let i = pending.firstIndex(of: callId) else { continue }
            pending.remove(at: i)
            push(.user, [.toolResult(
                toolUseId: callId,
                content: obj["content"] as? String ?? "",
                isError: obj["is_error"] as? Bool ?? false)])
        default:
            continue
        }
    }
    closePending()
    return out
}

private func contentBlock(from block: [String: Any]) -> ContentBlock? {
    switch block["type"] as? String {
    case "text":
        guard let t = block["text"] as? String, !t.isEmpty else { return nil }
        return .text(t)
    case "tool_use":
        guard let id = block["id"] as? String, let name = block["name"] as? String else { return nil }
        let input = block["input"] ?? [String: Any]()
        let data = (try? JSONSerialization.data(withJSONObject: input, options: [.withoutEscapingSlashes])) ?? Data("{}".utf8)
        return .toolUse(id: id, name: name, inputJson: String(decoding: data, as: UTF8.self))
    case "tool_result":
        guard let id = block["tool_use_id"] as? String else { return nil }
        return .toolResult(toolUseId: id, content: block["content"] as? String ?? "",
                           isError: block["is_error"] as? Bool ?? false)
    default:
        return nil
    }
}

// MARK: - Stream deltas

struct TokenUsage: Sendable {
    var input = 0
    var output = 0
    var cacheRead = 0
}

enum ProviderDelta: Sendable {
    case text(String)
    case thinking(String)
    /// Non-zero fields overwrite; zero means "not reported in this event".
    case usage(TokenUsage)
    /// Normalised: `end_turn` | `tool_use` | `max_tokens` (Anthropic passes others through).
    case stop(reason: String)
    case toolUseStart(id: String, name: String)
    case toolUseDelta(id: String, partialJson: String)
    case toolUseStop(id: String)
}

extension TokenUsage {
    mutating func merge(_ u: TokenUsage) {
        if u.input > 0 { input = u.input }
        if u.output > 0 { output = u.output }
        if u.cacheRead > 0 { cacheRead = u.cacheRead }
    }
}

// MARK: - Provider protocol

// MARK: - HTTP session (SPEC §Providers → Timeouts)
//
// URLSession has no separate connect timeout: `timeoutIntervalForRequest`
// is the longest gap between bytes (connect included), so it carries the
// idle timeout. `timeoutIntervalForResource` is the overall cap; the spec
// has none, so it is a week.

/// `TINYAGENT_IDLE_TIMEOUT` seconds, default 120.
let idleTimeoutSeconds: Double = {
    if let raw = env("TINYAGENT_IDLE_TIMEOUT"), let v = Double(raw), v > 0 { return v }
    return 120
}()

let httpSession: URLSession = {
    let config = URLSessionConfiguration.default
    config.timeoutIntervalForRequest = idleTimeoutSeconds
    config.timeoutIntervalForResource = 7 * 24 * 3600
    return URLSession(configuration: config)
}()

extension Provider {
    /// Map transport failures to `ProviderError` (idle timeout → its spec line).
    func providerError(_ error: Error) -> Error {
        if let urlError = error as? URLError {
            if urlError.code == .timedOut { return ProviderError.idleTimeout(provider: kind, seconds: idleTimeoutSeconds) }
            return ProviderError.transport(urlError.localizedDescription)
        }
        return error
    }
}

protocol Provider: Sendable {
    var kind: ProviderKind { get }
    func urlRequest(for request: ChatRequest, stream: Bool) throws -> URLRequest
    func decodeStream(
        _ lines: AsyncThrowingStream<String, Error>,
        into out: AsyncThrowingStream<ProviderDelta, Error>.Continuation
    ) async throws
}

/// Reads the key, so callers construct providers only at the first request
/// (see `providersOrExit`) — `--help` and `--resume` replay need no keys.
func makeProvider(
    _ kind: ProviderKind,
    env: [String: String] = ProcessInfo.processInfo.environment
) throws(ProviderError) -> any Provider {
    guard let key = env[kind.keyVariable], !key.isEmpty else {
        throw .missingApiKey(variable: kind.keyVariable)
    }
    let endpoint = kind.endpoint(env: env)
    guard let url = URL(string: endpoint) else { throw .badEndpoint(endpoint) }
    switch kind {
    case .openai:
        // Unset → "none" (required for function tools on reasoning models);
        // set-but-empty → omit the field for servers that don't know it.
        let effort = env["OPENAI_REASONING_EFFORT"] ?? "none"
        return OpenAIProvider(apiKey: key, endpoint: url, reasoningEffort: effort.isEmpty ? nil : effort)
    case .anthropic:
        return AnthropicProvider(apiKey: key, endpoint: url)
    }
}

extension Provider {
    /// One non-streaming request; returns the raw response body.
    func complete(_ request: ChatRequest) async throws -> Data {
        let req = try urlRequest(for: request, stream: false)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await httpSession.data(for: req)
        } catch {
            throw providerError(error)
        }
        guard let http = response as? HTTPURLResponse else {
            throw ProviderError.transport("non-HTTP response")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw ProviderError.http(status: http.statusCode, body: data)
        }
        return data
    }

    /// Streaming request. Ends at the provider's end-of-stream marker, when
    /// the body closes, or when the consuming task is cancelled.
    func stream(_ request: ChatRequest) -> AsyncThrowingStream<ProviderDelta, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let req = try urlRequest(for: request, stream: true)
                    let (bytes, response) = try await httpSession.bytes(for: req)
                    guard let http = response as? HTTPURLResponse else {
                        throw ProviderError.transport("non-HTTP response")
                    }
                    guard (200..<300).contains(http.statusCode) else {
                        var errBuf: [UInt8] = []
                        for try await b in bytes {
                            errBuf.append(b)
                            if errBuf.count > 65536 { break }
                        }
                        throw ProviderError.http(status: http.statusCode, body: Data(errBuf))
                    }
                    try await decodeStream(sseDataLinesFrom(bytes), into: continuation)
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: providerError(error))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

private func jsonPOST(_ url: URL, body: String, stream: Bool) -> URLRequest {
    var req = URLRequest(url: url)
    req.httpMethod = "POST"
    req.timeoutInterval = idleTimeoutSeconds
    req.setValue("application/json", forHTTPHeaderField: "content-type")
    if stream { req.setValue("text/event-stream", forHTTPHeaderField: "accept") }
    req.httpBody = Data(body.utf8)
    return req
}

private func encodeJSON<T: Encodable>(_ value: T) throws -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.withoutEscapingSlashes]
    return String(decoding: try encoder.encode(value), as: UTF8.self)
}

private func jsonObject(_ line: String) -> [String: Any]? {
    try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
}

// MARK: - SSE line reader
//
// Yields the payload of each `data:` line. Blank lines (frame boundaries),
// `event:` lines and `:` comments are skipped: both wire formats put a whole
// JSON object on one data line, and Anthropic repeats the event name in the
// JSON `type`.

func sseDataLinesFrom(_ bytes: URLSession.AsyncBytes) -> AsyncThrowingStream<String, Error> {
    AsyncThrowingStream { continuation in
        let task = Task {
            var buf: [UInt8] = []
            buf.reserveCapacity(4096)
            do {
                for try await byte in bytes {
                    switch byte {
                    case 0x0A:
                        let line = String(decoding: buf, as: UTF8.self)
                        buf.removeAll(keepingCapacity: true)
                        if line.hasPrefix("data:") {
                            var payload = Substring(line.dropFirst(5))
                            if payload.first == " " { payload = payload.dropFirst() }
                            continuation.yield(String(payload))
                        }
                    case 0x0D:
                        continue
                    default:
                        buf.append(byte)
                    }
                    if Task.isCancelled { break }
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in task.cancel() }
    }
}

// MARK: - anthropic — Messages

struct AnthropicProvider: Provider {
    static let apiVersion = "2023-06-01"

    let apiKey: String
    let endpoint: URL
    var kind: ProviderKind { .anthropic }

    func urlRequest(for request: ChatRequest, stream: Bool) throws -> URLRequest {
        var body = "{\"model\":\(jsonQuote(request.model)),\"max_tokens\":\(request.maxTokens)"
        if stream { body += ",\"stream\":true" }
        if let sys = request.system, !sys.isEmpty {
            body += ",\"system\":\(jsonQuote(sys))"
        }
        if !request.tools.isEmpty {
            body += ",\"tools\":\(try encodeJSON(request.tools))"
        }
        body += ",\"messages\":["
        body += request.messages.map {
            "{\"role\":\(jsonQuote($0.role.rawValue)),\"content\":\(encodeBlocksAsJsonArray($0.blocks))}"
        }.joined(separator: ",")
        body += "]}"

        var req = jsonPOST(endpoint, body: body, stream: stream)
        req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue(Self.apiVersion, forHTTPHeaderField: "anthropic-version")
        return req
    }

    func decodeStream(
        _ lines: AsyncThrowingStream<String, Error>,
        into out: AsyncThrowingStream<ProviderDelta, Error>.Continuation
    ) async throws {
        // input_json_delta and content_block_stop are keyed by block index.
        var indexToToolId: [Int: String] = [:]

        func usage(_ u: [String: Any]?) -> TokenUsage? {
            guard let u else { return nil }
            return TokenUsage(input: u["input_tokens"] as? Int ?? 0,
                              output: u["output_tokens"] as? Int ?? 0,
                              cacheRead: u["cache_read_input_tokens"] as? Int ?? 0)
        }

        for try await line in lines {
            try Task.checkCancellation()
            guard let obj = jsonObject(line), let kind = obj["type"] as? String else { continue }
            let idx = obj["index"] as? Int ?? -1
            switch kind {
            case "message_start":
                if let u = usage((obj["message"] as? [String: Any])?["usage"] as? [String: Any]) {
                    out.yield(.usage(u))
                }
            case "content_block_start":
                if let block = obj["content_block"] as? [String: Any],
                   block["type"] as? String == "tool_use",
                   let id = block["id"] as? String,
                   let name = block["name"] as? String {
                    indexToToolId[idx] = id
                    out.yield(.toolUseStart(id: id, name: name))
                }
            case "content_block_delta":
                guard let delta = obj["delta"] as? [String: Any] else { continue }
                switch delta["type"] as? String {
                case "text_delta":
                    if let t = delta["text"] as? String { out.yield(.text(t)) }
                case "thinking_delta":
                    if let t = delta["thinking"] as? String { out.yield(.thinking(t)) }
                case "input_json_delta":
                    if let partial = delta["partial_json"] as? String, let id = indexToToolId[idx] {
                        out.yield(.toolUseDelta(id: id, partialJson: partial))
                    }
                default:
                    break
                }
            case "content_block_stop":
                if let id = indexToToolId.removeValue(forKey: idx) {
                    out.yield(.toolUseStop(id: id))
                }
            case "message_delta":
                if let u = usage(obj["usage"] as? [String: Any]) { out.yield(.usage(u)) }
                if let reason = (obj["delta"] as? [String: Any])?["stop_reason"] as? String {
                    out.yield(.stop(reason: reason))
                }
            case "message_stop":
                return
            case "error":
                throw ProviderError.api(ProviderError.errorMessage(in: obj) ?? line)
            default:
                break  // ping
            }
        }
    }
}

// MARK: - openai — Chat Completions

/// Tool schema in Chat Completions shape: `{type:"function", function:{name, description, parameters}}`.
private struct OpenAITool: Encodable {
    struct Function: Encodable {
        let name: String
        let description: String
        let parameters: ToolInputSchema
    }
    let type = "function"
    let function: Function

    init(_ schema: ToolSchema) {
        function = Function(name: schema.name, description: schema.description, parameters: schema.input_schema)
    }
}

struct OpenAIProvider: Provider {
    let apiKey: String
    let endpoint: URL
    let reasoningEffort: String?
    var kind: ProviderKind { .openai }

    func urlRequest(for request: ChatRequest, stream: Bool) throws -> URLRequest {
        var body = "{\"model\":\(jsonQuote(request.model))"
        if stream { body += ",\"stream\":true,\"stream_options\":{\"include_usage\":true}" }
        body += ",\"max_completion_tokens\":\(request.maxTokens)"
        if let effort = reasoningEffort {
            body += ",\"reasoning_effort\":\(jsonQuote(effort))"
        }
        body += ",\"messages\":[" + Self.wireMessages(system: request.system, request.messages).joined(separator: ",") + "]"
        if !request.tools.isEmpty {
            body += ",\"tools\":\(try encodeJSON(request.tools.map(OpenAITool.init)))"
        }
        body += "}"

        var req = jsonPOST(endpoint, body: body, stream: stream)
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "authorization")
        return req
    }

    /// Neutral messages → Chat Completions messages. A user message's
    /// tool_result blocks become one `role:"tool"` message each, emitted
    /// before any text in the same user turn; an assistant message's tool_use
    /// blocks become `tool_calls` with `arguments` as a JSON *string*.
    static func wireMessages(system: String?, _ messages: [Message]) -> [String] {
        var out: [String] = []
        if let system, !system.isEmpty {
            out.append("{\"role\":\"system\",\"content\":\(jsonQuote(system))}")
        }
        for m in messages {
            var text = ""
            var calls: [String] = []
            var results: [String] = []
            for b in m.blocks {
                switch b {
                case .text(let t):
                    text += text.isEmpty ? t : "\n\n" + t
                case let .toolUse(id, name, inputJson):
                    calls.append("{\"id\":\(jsonQuote(id)),\"type\":\"function\",\"function\":{\"name\":\(jsonQuote(name)),\"arguments\":\(jsonQuote(inputJson.isEmpty ? "{}" : inputJson))}}")
                case let .toolResult(id, content, isError):
                    // No error flag on the wire: mark it in the text.
                    let wire = isError ? "Error: " + content : content
                    results.append("{\"role\":\"tool\",\"tool_call_id\":\(jsonQuote(id)),\"content\":\(jsonQuote(wire))}")
                }
            }
            out += results
            switch m.role {
            case .assistant:
                guard !text.isEmpty || !calls.isEmpty else { continue }
                var s = "{\"role\":\"assistant\",\"content\":\(text.isEmpty ? "null" : jsonQuote(text))"
                if !calls.isEmpty { s += ",\"tool_calls\":[" + calls.joined(separator: ",") + "]" }
                out.append(s + "}")
            case .user, .system:
                if !text.isEmpty {
                    out.append("{\"role\":\(jsonQuote(m.role.rawValue)),\"content\":\(jsonQuote(text))}")
                }
            }
        }
        return out
    }

    static func stopReason(_ finish: String?) -> String {
        switch finish {
        case "tool_calls": "tool_use"
        case "length": "max_tokens"
        default: "end_turn"
        }
    }

    func decodeStream(
        _ lines: AsyncThrowingStream<String, Error>,
        into out: AsyncThrowingStream<ProviderDelta, Error>.Continuation
    ) async throws {
        // tool_calls are keyed by `index`; only the first chunk carries the id.
        var callIds: [Int: String] = [:]
        var callOrder: [Int] = []
        var finish: String?

        for try await line in lines {
            try Task.checkCancellation()
            if line == "[DONE]" { break }
            guard let obj = jsonObject(line) else { continue }
            if let message = ProviderError.errorMessage(in: obj) {
                throw ProviderError.api(message)
            }
            if let u = obj["usage"] as? [String: Any] {
                let details = u["prompt_tokens_details"] as? [String: Any]
                out.yield(.usage(TokenUsage(input: u["prompt_tokens"] as? Int ?? 0,
                                            output: u["completion_tokens"] as? Int ?? 0,
                                            cacheRead: details?["cached_tokens"] as? Int ?? 0)))
            }
            guard let choice = (obj["choices"] as? [[String: Any]])?.first else { continue }
            if let delta = choice["delta"] as? [String: Any] {
                if let t = delta["content"] as? String, !t.isEmpty {
                    out.yield(.text(t))
                }
                // Not OpenAI itself, but common on compatible servers (vLLM, Groq, DeepSeek).
                if let t = (delta["reasoning_content"] ?? delta["reasoning"]) as? String, !t.isEmpty {
                    out.yield(.thinking(t))
                }
                for call in delta["tool_calls"] as? [[String: Any]] ?? [] {
                    let index = call["index"] as? Int ?? 0
                    let function = call["function"] as? [String: Any]
                    if callIds[index] == nil {
                        let id = call["id"] as? String ?? "call_\(index)"
                        callIds[index] = id
                        callOrder.append(index)
                        out.yield(.toolUseStart(id: id, name: function?["name"] as? String ?? ""))
                    }
                    if let fragment = function?["arguments"] as? String, !fragment.isEmpty, let id = callIds[index] {
                        out.yield(.toolUseDelta(id: id, partialJson: fragment))
                    }
                }
            }
            if let f = choice["finish_reason"] as? String { finish = f }
        }
        for index in callOrder {
            if let id = callIds[index] { out.yield(.toolUseStop(id: id)) }
        }
        out.yield(.stop(reason: Self.stopReason(finish)))
    }
}
