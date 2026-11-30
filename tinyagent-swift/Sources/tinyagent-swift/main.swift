// tinyagent-swift — Steps 1 (Hello TUI) + 2 (Provider client) + 3 (SSE streaming)
//                   + 4 (JSONL session log + --resume).
//
// Single-file executable on purpose: SwiftPM + SourceKit in this workspace
// can't see cross-file declarations in the same module, and splitting out
// main from an @main struct triggered a persistent analyzer bug. One file
// keeps things honest; the target is tiny enough that it reads fine.

import Darwin
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// MARK: - ANSI

enum Ansi {
    static let esc = "\u{1B}"
    static let saveCursor    = esc + "7"
    static let restoreCursor = esc + "8"
    static let clearLine     = esc + "[2K"
    static let hideCursor    = esc + "[?25l"
    static let showCursor    = esc + "[?25h"
    static func goto(_ row: Int, _ col: Int) -> String { "\(esc)[\(row);\(col)H" }
    static func dim(_ s: String) -> String  { "\(esc)[2m\(s)\(esc)[0m" }
    static func bold(_ s: String) -> String { "\(esc)[1m\(s)\(esc)[0m" }
    static func cyan(_ s: String) -> String { "\(esc)[36m\(s)\(esc)[0m" }
}

// MARK: - Events

enum Event: Sendable {
    case submit(String)
    case cancel
    case exit(Int32)
    case resize
}

// MARK: - Status

struct Status: Sendable {
    var agent: String = "coder"
    var model: String = "claude-opus-4-5"
    var tokensUsed: Int = 0
    var tokensBudget: Int = 1_000_000
    var activity: String = "idle"

    var line: String {
        let used = String(format: "%.0f", Double(tokensUsed) / 1000.0)
        let budget = String(format: "%.0fM", Double(tokensBudget) / 1_000_000.0)
        return "\(agent) · \(model) · \(used)/\(budget) · \(activity)"
    }
}

// MARK: - Terminal actor

actor Terminal {
    static let footerHeight = 4

    private var originalTermios: termios?
    private var rawActive = false
    private var status = Status()
    private var buffer = ""
    /// Column offset within the current scrollback line being written by the
    /// stream. Reset on newline or when an explicit scrollback line is emitted.
    private var streamCol = 0
    /// True while a streaming response is being rendered inline into
    /// scrollback. Affects where newly appended chunks land and whether the
    /// footer redraw needs to move the cursor back up.
    private var streaming = false
    private let welcome = "[coder] tinyagent-swift · claude-opus-4-5 · step 4 session log"
    private let hint = "Esc cancel · Ctrl-D exit · / commands"

    func start() {
        print(welcome)
        for _ in 0..<Self.footerHeight { print("") }
        redrawFooter()
    }

    func stop() {
        let (rows, _) = termSize()
        write(Ansi.goto(rows, 1) + "\n" + Ansi.showCursor)
        restoreRawMode()
    }

    func ingest(_ byte: UInt8) -> Event? {
        switch byte {
        case 0x04: return .exit(0)
        case 0x03: return .exit(130)
        case 0x1B:
            // Esc: meaningful only while something is cancellable. The main
            // loop decides whether there's an in-flight task to kill.
            return .cancel
        case 0x0D, 0x0A:
            let line = buffer
            buffer = ""
            if line.isEmpty {
                redrawFooter()
                return nil
            }
            emitToScrollback("> \(line)")
            redrawFooter()
            return .submit(line)
        case 0x7F, 0x08:
            if !buffer.isEmpty { buffer.removeLast() }
            redrawFooter()
            return nil
        case 0x20...0x7E:
            buffer.append(Character(UnicodeScalar(byte)))
            redrawFooter()
            return nil
        default:
            return nil
        }
    }

    func handleResize() { redrawFooter() }

    // MARK: Streaming-render API (called from the streaming task via `await`)

    /// Called when a streaming response is about to begin. Prints an assistant
    /// prefix to scrollback and flips the status to `streaming`.
    func beginStream() {
        streaming = true
        streamCol = 0
        status.activity = "streaming"
        emitToScrollback("[coder] ")
        // Position cursor right after the prefix on the same scrollback line
        // so subsequent appendChunk writes flow inline.
        let (rows, _) = termSize()
        let target = max(1, rows - Self.footerHeight)
        // Prefix "[coder] " is 8 cells wide (ASCII).
        streamCol = 8
        write(Ansi.saveCursor + Ansi.goto(target, 1 + streamCol))
        // Do NOT restore cursor — the next write continues inline.
        // The following redrawFooter restores to the input line.
        redrawFooter()
    }

    /// Append a raw chunk from the stream into the scrollback. Handles
    /// newlines so the footer isn't overwritten. Thread-safety via the actor.
    func appendChunk(_ text: String) {
        let (rows, _) = termSize()
        let target = max(1, rows - Self.footerHeight)
        var out = ""
        out += Ansi.saveCursor
        // Write at the current streaming position.
        out += Ansi.goto(target, 1 + streamCol)
        // Walk the chunk; on each newline, emit a literal scrollback newline
        // by moving to the target row and using "\n" (terminal will scroll if
        // the footer is in raw mode, but we're in cooked output here — so we
        // simulate by printing the line and using a fresh scrollback row).
        // To keep things simple and visually correct, we write the full text
        // at once and track column.
        for ch in text {
            if ch == "\n" {
                // Move to the next line above the footer. We can't actually
                // advance the visible scrollback from inside a save/restore
                // block without disturbing the footer. Cheap fix: end this
                // write, force a plain newline at (rows - footerHeight), then
                // resume.
                out += "\n"
                streamCol = 0
                // Reposition to (still) target row; subsequent chunks will
                // land on the new row as the old one scrolled up.
            } else {
                out.append(ch)
                streamCol += 1
            }
        }
        out += Ansi.restoreCursor
        write(out)
    }

    /// Called when streaming finishes (success or cancel). Emits a newline
    /// and returns the status line to idle.
    func endStream(usageIn: Int = 0, usageOut: Int = 0, cancelled: Bool = false) {
        if streaming {
            emitToScrollback("")  // force a blank line below assistant output
            if cancelled {
                emitToScrollback("[cancelled]")
            }
        }
        streaming = false
        streamCol = 0
        status.activity = "idle"
        status.tokensUsed += usageIn + usageOut
        redrawFooter()
    }

    func isStreaming() -> Bool { streaming }

    /// Flip just the status-line activity slot. Used by the agent loop so the
    /// footer shows e.g. `tool: write` while a tool is running mid-stream.
    func setActivity(_ a: String) {
        status.activity = a
        redrawFooter()
    }

    /// Emit a dimmed tool-marker line into scrollback. Breaks out of the
    /// current inline-stream position so the next text chunk re-prefixes
    /// with `[coder]`.
    func emitToolLine(_ text: String) {
        if streaming {
            emitToScrollback("")  // terminate current inline text row
        }
        emitToScrollback(Ansi.dim("  \(text)"))
        streamCol = 0
        // Re-emit the `[coder] ` prefix so a subsequent chunk renders under it.
        if streaming {
            emitToScrollback("[coder] ")
            let (rows, _) = termSize()
            let target = max(1, rows - Self.footerHeight)
            streamCol = 8
            write(Ansi.saveCursor + Ansi.goto(target, 1 + streamCol))
            redrawFooter()
        }
    }

    private func emitToScrollback(_ line: String) {
        let (rows, _) = termSize()
        let target = max(1, rows - Self.footerHeight)
        var out = ""
        out += Ansi.saveCursor
        out += Ansi.goto(target, 1)
        out += Ansi.clearLine
        out += line + "\n"
        out += Ansi.restoreCursor
        write(out)
    }

    private func redrawFooter() {
        let (rows, cols) = termSize()
        let top = max(1, rows - Self.footerHeight + 1)
        let statusLine = truncate(status.line, to: cols)
        let inputLine = "> \(buffer)"

        var out = ""
        out += Ansi.saveCursor
        out += Ansi.goto(top, 1)     + Ansi.clearLine + Ansi.cyan(statusLine) + "\n"
        out += Ansi.goto(top + 1, 1) + Ansi.clearLine + Ansi.bold("> ") + buffer + "\n"
        out += Ansi.goto(top + 2, 1) + Ansi.clearLine + Ansi.dim(hint) + "\n"
        out += Ansi.goto(top + 3, 1) + Ansi.clearLine
        out += Ansi.restoreCursor
        out += Ansi.goto(top + 1, 3 + inputLine.utf8.count - 2)
        write(out)
    }

    private func truncate(_ s: String, to width: Int) -> String {
        guard width > 0, s.count > width else { return s }
        let half = (width - 1) / 2
        return "\(s.prefix(half))…\(s.suffix(width - half - 1))"
    }

    func enterRawMode() throws {
        var orig = termios()
        if tcgetattr(STDIN_FILENO, &orig) != 0 { throw TTYError.tcgetattr(errno) }
        originalTermios = orig
        var raw = orig
        raw.c_lflag &= ~(UInt(ECHO | ICANON | ISIG | IEXTEN))
        raw.c_iflag &= ~(UInt(IXON | ICRNL | BRKINT | INPCK | ISTRIP))
        raw.c_oflag &= ~(UInt(OPOST))
        withUnsafeMutablePointer(to: &raw.c_cc) { ptr in
            ptr.withMemoryRebound(to: cc_t.self, capacity: Int(NCCS)) { p in
                p[Int(VMIN)] = 1
                p[Int(VTIME)] = 0
            }
        }
        if tcsetattr(STDIN_FILENO, TCSAFLUSH, &raw) != 0 { throw TTYError.tcsetattr(errno) }
        rawActive = true
        write(Ansi.hideCursor)
    }

    func restoreRawMode() {
        guard rawActive, var orig = originalTermios else { return }
        _ = tcsetattr(STDIN_FILENO, TCSAFLUSH, &orig)
        rawActive = false
        write(Ansi.showCursor)
        fflush(stdout)
    }

    /// Emit a pre-rendered line (from session replay) above the footer. Used
    /// by `--resume` to reconstruct prior turns in the scrollback before the
    /// live loop begins.
    func replayLine(_ line: String) {
        emitToScrollback(line)
    }

    func smoke(input: String) {
        print(welcome)
        for _ in 0..<Self.footerHeight { print("") }
        redrawFooter()
        for byte in input.utf8 {
            _ = ingest(byte)
        }
        let (rows, _) = termSize()
        write(Ansi.goto(rows, 1) + "\n")
    }
}

enum TTYError: Error {
    case tcgetattr(Int32)
    case tcsetattr(Int32)
}

// MARK: - Helpers

func termSize() -> (rows: Int, cols: Int) {
    var ws = winsize()
    if ioctl(STDOUT_FILENO, UInt(TIOCGWINSZ), &ws) == 0, ws.ws_row > 0, ws.ws_col > 0 {
        return (Int(ws.ws_row), Int(ws.ws_col))
    }
    return (24, 80)
}

func write(_ s: String) {
    fputs(s, stdout)
    fflush(stdout)
}

func readByte() -> UInt8? {
    var byte: UInt8 = 0
    let n = read(STDIN_FILENO, &byte, 1)
    if n == 1 { return byte }
    return nil
}

// MARK: - Signal handling

nonisolated(unsafe) var winchPipe: (read: Int32, write: Int32) = (-1, -1)

func installSigwinch() {
    var fds: [Int32] = [0, 0]
    _ = fds.withUnsafeMutableBufferPointer { buf in
        pipe(buf.baseAddress!)
    }
    winchPipe = (fds[0], fds[1])
    signal(SIGWINCH) { _ in
        var b: UInt8 = 1
        _ = Darwin.write(winchPipe.write, &b, 1)
    }
}

// MARK: - Provider errors

enum ProviderError: Error, CustomStringConvertible {
    case missingApiKey
    case http(status: Int, body: Data)
    case transport(String)
    case parse(String)

    var description: String {
        switch self {
        case .missingApiKey:
            return "ANTHROPIC_API_KEY not set"
        case .http(let status, let body):
            let text = String(data: body, encoding: .utf8) ?? "<non-utf8 body>"
            return "HTTP \(status): \(text)"
        case .transport(let msg):
            return "transport error: \(msg)"
        case .parse(let msg):
            return "parse error: \(msg)"
        }
    }
}

// MARK: - Provider delta type (streaming)

enum ProviderDelta: Sendable {
    case text(String)
    case thinking(String)
    case usage(input: Int, output: Int)
    case stop(reason: String)
    // Step 6: tool_use content blocks stream as start → N * delta → stop.
    // `start` carries the immutable id+name; deltas accumulate a partial JSON
    // string that becomes the `input` object on `stop`.
    case toolUseStart(id: String, name: String)
    case toolUseDelta(id: String, partialJson: String)
    case toolUseStop(id: String)
}

// MARK: - Conversation messages (for multi-turn + tool_result)
//
// Each `Msg` is `role` + an array of content-block objects. The block array is
// carried as raw `Data` (already-encoded JSON) so we can mix provider-shaped
// tool_use / tool_result blocks with plain text blocks without modeling the
// full content-block sum type. The agent loop builds blocks as encoded JSON
// strings and hands them to `streamPromptMessages` for re-POST.
struct Msg: Sendable {
    let role: String        // "user" or "assistant"
    /// JSON array body of content blocks (e.g. `[{"type":"text","text":"hi"}]`).
    let contentJson: String
}

// MARK: - Anthropic SSE parsing
//
// Anthropic's stream is plain text/event-stream. We only need:
//   `data: <json>` lines — parse the JSON, switch on its `type` field.
//   Empty lines → event boundary (we don't need to buffer, each event's data
//   is a single line for Anthropic).
//   `event: <name>` lines — informational; the JSON `type` is authoritative.
//
// We read bytes off `URLSession.AsyncBytes`, accumulate until `\n`, then
// classify. CR is stripped. Comment lines (leading ':') ignored.

/// Minimal SSE decode result: the JSON payload extracted from a `data:` line.
/// Empty payload ("") is returned after blank-line-as-boundary; callers skip.
func sseDataLinesFrom(
    _ bytes: URLSession.AsyncBytes
) -> AsyncThrowingStream<String, Error> {
    AsyncThrowingStream { continuation in
        let task = Task {
            var buf: [UInt8] = []
            buf.reserveCapacity(4096)
            do {
                for try await byte in bytes {
                    if byte == 0x0A { // LF
                        // strip optional trailing CR (already stripped on collect)
                        let line = String(decoding: buf, as: UTF8.self)
                        buf.removeAll(keepingCapacity: true)
                        if line.isEmpty {
                            continue  // event boundary; we don't multi-line buffer
                        }
                        if line.hasPrefix(":") {
                            continue  // SSE comment
                        }
                        if line.hasPrefix("data:") {
                            var payload = Substring(line.dropFirst(5))
                            if payload.first == " " { payload = payload.dropFirst() }
                            continuation.yield(String(payload))
                        }
                        // `event:` lines ignored — JSON `type` is authoritative.
                    } else if byte == 0x0D { // CR — drop
                        continue
                    } else {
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

// MARK: - Anthropic client

struct AnthropicClient {
    static let endpoint = URL(string: "https://api.anthropic.com/v1/messages")!
    static let apiVersion = "2023-06-01"

    let apiKey: String

    init() throws {
        guard let key = ProcessInfo.processInfo.environment["ANTHROPIC_API_KEY"], !key.isEmpty else {
            throw ProviderError.missingApiKey
        }
        self.apiKey = key
    }

    // Step 2: non-streaming debug.
    func debugPrompt(_ prompt: String, model: String = "claude-opus-4-5", maxTokens: Int = 256) async throws -> Data {
        struct Body: Encodable {
            let model: String
            let max_tokens: Int
            let messages: [Msg]
        }
        struct Msg: Encodable {
            let role: String
            let content: String
        }
        let body = Body(model: model, max_tokens: maxTokens, messages: [Msg(role: "user", content: prompt)])
        let payload = try JSONEncoder().encode(body)

        var req = URLRequest(url: Self.endpoint)
        req.httpMethod = "POST"
        req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue(Self.apiVersion, forHTTPHeaderField: "anthropic-version")
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.httpBody = payload

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: req)
        } catch {
            throw ProviderError.transport(error.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse else {
            throw ProviderError.transport("non-HTTP response")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw ProviderError.http(status: http.statusCode, body: data)
        }
        return data
    }

    // Step 3: streaming (string prompt — convenience for --stream-prompt).
    // Returns an AsyncThrowingStream of provider deltas. The stream ends when
    // `message_stop` arrives, the HTTP body closes, or the surrounding task
    // is cancelled (URLSession.AsyncBytes cooperates with cancellation).
    func streamPrompt(
        _ prompt: String,
        model: String = "claude-opus-4-5",
        maxTokens: Int = 1024
    ) -> AsyncThrowingStream<ProviderDelta, Error> {
        let textMsg = Msg(role: "user",
                          contentJson: "[{\"type\":\"text\",\"text\":\(jsonQuote(prompt))}]")
        return streamPromptMessages(
            messages: [textMsg], tools: [], system: nil,
            model: model, maxTokens: maxTokens)
    }

    // Step 6: streaming with full message history + tools + optional system prompt.
    //
    // Request body is assembled by hand so we can inline pre-encoded content-block
    // arrays (kept as `String` in `Msg.contentJson`) without round-tripping through
    // JSONEncoder (which has no clean way to embed raw JSON). Tools are encoded
    // via JSONEncoder since they are a stable Encodable shape (ToolSchema).
    func streamPromptMessages(
        messages: [Msg],
        tools: [ToolSchema],
        system: String? = nil,
        model: String = "claude-opus-4-5",
        maxTokens: Int = 4096
    ) -> AsyncThrowingStream<ProviderDelta, Error> {
        let apiKey = self.apiKey  // capture before entering closure

        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    // Build the request body manually — we need to splice in
                    // pre-encoded content-block JSON per message.
                    var body = "{"
                    body += "\"model\":\(jsonQuote(model)),"
                    body += "\"max_tokens\":\(maxTokens),"
                    body += "\"stream\":true"
                    if let sys = system, !sys.isEmpty {
                        body += ",\"system\":\(jsonQuote(sys))"
                    }
                    if !tools.isEmpty {
                        let toolsData = try JSONEncoder().encode(tools)
                        let toolsJson = String(decoding: toolsData, as: UTF8.self)
                        body += ",\"tools\":\(toolsJson)"
                    }
                    body += ",\"messages\":["
                    for (i, m) in messages.enumerated() {
                        if i > 0 { body += "," }
                        body += "{\"role\":\(jsonQuote(m.role)),\"content\":\(m.contentJson)}"
                    }
                    body += "]}"
                    let payload = Data(body.utf8)

                    var req = URLRequest(url: Self.endpoint)
                    req.httpMethod = "POST"
                    req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
                    req.setValue(Self.apiVersion, forHTTPHeaderField: "anthropic-version")
                    req.setValue("application/json", forHTTPHeaderField: "content-type")
                    req.setValue("text/event-stream", forHTTPHeaderField: "accept")
                    req.httpBody = payload

                    let (bytes, response) = try await URLSession.shared.bytes(for: req)
                    guard let http = response as? HTTPURLResponse else {
                        throw ProviderError.transport("non-HTTP response")
                    }
                    guard (200..<300).contains(http.statusCode) else {
                        // Drain body for the error message.
                        var errBuf: [UInt8] = []
                        for try await b in bytes { errBuf.append(b); if errBuf.count > 65536 { break } }
                        throw ProviderError.http(status: http.statusCode, body: Data(errBuf))
                    }

                    // Parse SSE. Track per-content-block-index → tool_use id so
                    // `input_json_delta` and `content_block_stop` (both keyed
                    // by `index`, not id) can route to the right tool.
                    var indexToToolId: [Int: String] = [:]
                    for try await data in sseDataLinesFrom(bytes) {
                        try Task.checkCancellation()
                        guard let jsonData = data.data(using: .utf8) else { continue }
                        // Extract top-level `type`.
                        guard let obj = try JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
                              let kind = obj["type"] as? String else {
                            continue
                        }
                        switch kind {
                        case "message_start":
                            if let msg = obj["message"] as? [String: Any],
                               let usage = msg["usage"] as? [String: Any] {
                                let inTok = (usage["input_tokens"] as? Int) ?? 0
                                let outTok = (usage["output_tokens"] as? Int) ?? 0
                                continuation.yield(.usage(input: inTok, output: outTok))
                            }
                        case "content_block_start":
                            // A new content block (text | tool_use | thinking)
                            // is beginning. Only tool_use needs out-of-band
                            // tracking; text deltas arrive self-describing.
                            let idx = (obj["index"] as? Int) ?? -1
                            if let block = obj["content_block"] as? [String: Any],
                               let btype = block["type"] as? String, btype == "tool_use",
                               let id = block["id"] as? String,
                               let name = block["name"] as? String {
                                indexToToolId[idx] = id
                                continuation.yield(.toolUseStart(id: id, name: name))
                            }
                        case "content_block_delta":
                            let idx = (obj["index"] as? Int) ?? -1
                            if let delta = obj["delta"] as? [String: Any],
                               let dtype = delta["type"] as? String {
                                switch dtype {
                                case "text_delta":
                                    if let t = delta["text"] as? String {
                                        continuation.yield(.text(t))
                                    }
                                case "thinking_delta":
                                    if let t = delta["thinking"] as? String {
                                        continuation.yield(.thinking(t))
                                    }
                                case "input_json_delta":
                                    if let partial = delta["partial_json"] as? String,
                                       let id = indexToToolId[idx] {
                                        continuation.yield(.toolUseDelta(id: id, partialJson: partial))
                                    }
                                default:
                                    break
                                }
                            }
                        case "content_block_stop":
                            let idx = (obj["index"] as? Int) ?? -1
                            if let id = indexToToolId[idx] {
                                continuation.yield(.toolUseStop(id: id))
                                indexToToolId.removeValue(forKey: idx)
                            }
                        case "message_delta":
                            if let usage = obj["usage"] as? [String: Any] {
                                let inTok = (usage["input_tokens"] as? Int) ?? 0
                                let outTok = (usage["output_tokens"] as? Int) ?? 0
                                continuation.yield(.usage(input: inTok, output: outTok))
                            }
                            if let delta = obj["delta"] as? [String: Any],
                               let reason = delta["stop_reason"] as? String {
                                continuation.yield(.stop(reason: reason))
                            }
                        case "message_stop":
                            continuation.finish()
                            return
                        case "error":
                            let msg: String
                            if let e = obj["error"] as? [String: Any], let m = e["message"] as? String {
                                msg = m
                            } else {
                                msg = data
                            }
                            throw ProviderError.transport(msg)
                        default:
                            // ping — nothing to do.
                            break
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

// MARK: - ULID
//
// Crockford base32, 48-bit millisecond timestamp + 80 random bits = 128-bit
// value rendered as 26 chars. Lexicographically sortable by timestamp. We
// only need generation; no parsing.

enum ULID {
    static let alphabet: [Character] = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")

    static func generate(date: Date = Date()) -> String {
        var chars: [Character] = []
        chars.reserveCapacity(26)

        // 48-bit ms timestamp → first 10 chars (big-endian).
        var ms = UInt64(date.timeIntervalSince1970 * 1000.0)
        var tsChars: [Character] = []
        for _ in 0..<10 {
            tsChars.append(alphabet[Int(ms & 0x1F)])
            ms >>= 5
        }
        chars.append(contentsOf: tsChars.reversed())

        // 80 random bits → 16 chars.
        for _ in 0..<16 {
            let r = Int.random(in: 0..<32)
            chars.append(alphabet[r])
        }
        return String(chars)
    }
}

// MARK: - ISO-8601 timestamp with fractional seconds

enum ISOTime {
    nonisolated(unsafe) static let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    static func now() -> String { formatter.string(from: Date()) }
}

// MARK: - Session entry types
//
// One JSONL line per `Entry`. Each case knows how to render its own JSON
// object. We bypass `JSONEncoder` and emit the object property-by-property so
// the key order matches the SPEC example (makes diffs friendlier and keeps the
// on-disk shape predictable across platforms).

enum Role: String {
    case user
    case assistant
    case system
}

struct EntryUsage {
    var input: Int
    var output: Int
    var cacheRead: Int
}

/// A single tool_use content block (captured from an assistant streaming turn).
/// `inputJson` is the raw JSON string we accumulated from `input_json_delta`
/// chunks — it's embedded verbatim into the `input` field on disk, so we avoid
/// a decode/re-encode round-trip that might re-order keys.
struct ToolUseBlock {
    let id: String      // Anthropic `toolu_...`
    let name: String
    let inputJson: String
}

enum Entry {
    case sessionStart(id: String, ts: String, cwd: String, agent: String, model: String)
    case message(id: String, ts: String, role: Role, agent: String, text: String,
                 usage: EntryUsage?, stopReason: String?)
    /// Assistant message with a mixed content array (text blocks + tool_use
    /// blocks, in order). Used by the step-6 agent loop so the JSONL preserves
    /// the exact block shape the provider emitted.
    case assistantMessage(id: String, ts: String, agent: String,
                          blocks: [AssistantBlock],
                          usage: EntryUsage?, stopReason: String?)
    /// Tool-result session entry (SPEC §Data model). Distinct from the
    /// `tool_result` content block that goes back into the next user message.
    case toolResult(id: String, ts: String, callId: String, isError: Bool,
                    content: String, truncated: Bool, originalBytes: Int)
    // delegate_* land in step 7.
}

/// A single content block from an assistant message. We model the two shapes
/// that matter for step 6: text and tool_use.
enum AssistantBlock {
    case text(String)
    case toolUse(id: String, name: String, inputJson: String)
}

/// Encode a String as a JSON string literal — handles the minimum set of
/// escapes required by RFC 8259.
func jsonQuote(_ s: String) -> String {
    var out = "\""
    out.reserveCapacity(s.count + 2)
    for ch in s.unicodeScalars {
        switch ch {
        case "\"":   out += "\\\""
        case "\\":   out += "\\\\"
        case "\u{08}": out += "\\b"
        case "\u{09}": out += "\\t"
        case "\u{0A}": out += "\\n"
        case "\u{0C}": out += "\\f"
        case "\u{0D}": out += "\\r"
        default:
            if ch.value < 0x20 {
                out += String(format: "\\u%04x", ch.value)
            } else {
                out.unicodeScalars.append(ch)
            }
        }
    }
    out += "\""
    return out
}

extension Entry {
    /// Emit one JSONL line (no trailing newline — the writer appends it).
    func jsonLine() -> String {
        switch self {
        case let .sessionStart(id, ts, cwd, agent, model):
            return "{"
                + "\"type\":\"session_start\","
                + "\"id\":\(jsonQuote(id)),"
                + "\"ts\":\(jsonQuote(ts)),"
                + "\"cwd\":\(jsonQuote(cwd)),"
                + "\"agent\":\(jsonQuote(agent)),"
                + "\"model\":\(jsonQuote(model))"
                + "}"
        case let .message(id, ts, role, agent, text, usage, stopReason):
            var s = "{"
            s += "\"type\":\"message\","
            s += "\"id\":\(jsonQuote(id)),"
            s += "\"ts\":\(jsonQuote(ts)),"
            s += "\"role\":\(jsonQuote(role.rawValue)),"
            s += "\"agent\":\(jsonQuote(agent)),"
            s += "\"content\":[{\"type\":\"text\",\"text\":\(jsonQuote(text))}]"
            if let u = usage {
                s += ",\"usage\":{\"in\":\(u.input),\"out\":\(u.output),\"cache_read\":\(u.cacheRead)}"
            }
            if let r = stopReason {
                s += ",\"stop_reason\":\(jsonQuote(r))"
            }
            s += "}"
            return s
        case let .assistantMessage(id, ts, agent, blocks, usage, stopReason):
            var s = "{"
            s += "\"type\":\"message\","
            s += "\"id\":\(jsonQuote(id)),"
            s += "\"ts\":\(jsonQuote(ts)),"
            s += "\"role\":\"assistant\","
            s += "\"agent\":\(jsonQuote(agent)),"
            s += "\"content\":["
            for (i, b) in blocks.enumerated() {
                if i > 0 { s += "," }
                switch b {
                case .text(let t):
                    s += "{\"type\":\"text\",\"text\":\(jsonQuote(t))}"
                case .toolUse(let tid, let name, let inputJson):
                    // `inputJson` is the verbatim JSON object (or "{}" if empty);
                    // inline as-is so on-disk shape matches provider output.
                    let inputRendered = inputJson.isEmpty ? "{}" : inputJson
                    s += "{\"type\":\"tool_use\""
                    s += ",\"id\":\(jsonQuote(tid))"
                    s += ",\"name\":\(jsonQuote(name))"
                    s += ",\"input\":\(inputRendered)"
                    s += "}"
                }
            }
            s += "]"
            if let u = usage {
                s += ",\"usage\":{\"in\":\(u.input),\"out\":\(u.output),\"cache_read\":\(u.cacheRead)}"
            }
            if let r = stopReason {
                s += ",\"stop_reason\":\(jsonQuote(r))"
            }
            s += "}"
            return s
        case let .toolResult(id, ts, callId, isError, content, truncated, originalBytes):
            var s = "{"
            s += "\"type\":\"tool_result\","
            s += "\"id\":\(jsonQuote(id)),"
            s += "\"ts\":\(jsonQuote(ts)),"
            s += "\"call_id\":\(jsonQuote(callId)),"
            s += "\"is_error\":\(isError ? "true" : "false"),"
            s += "\"content\":\(jsonQuote(content)),"
            s += "\"truncated\":\(truncated ? "true" : "false"),"
            s += "\"original_bytes\":\(originalBytes)"
            s += "}"
            return s
        }
    }
}

// MARK: - Session metadata (in-memory, written on close)

struct SessionMeta {
    var id: String
    var createdAt: String
    var updatedAt: String
    var pwd: String
    var gitBranch: String?
    var lastAgent: String
    var lastModel: String
    var entryCount: Int
    var tokensIn: Int
    var tokensOut: Int
    var cacheRead: Int

    func jsonString() -> String {
        // Pretty-ish: one key per line, stable order matching the SPEC.
        var s = "{\n"
        s += "  \"id\": \(jsonQuote(id)),\n"
        s += "  \"created_at\": \(jsonQuote(createdAt)),\n"
        s += "  \"updated_at\": \(jsonQuote(updatedAt)),\n"
        s += "  \"pwd\": \(jsonQuote(pwd)),\n"
        if let b = gitBranch {
            s += "  \"git_branch\": \(jsonQuote(b)),\n"
        } else {
            s += "  \"git_branch\": null,\n"
        }
        s += "  \"last_agent\": \(jsonQuote(lastAgent)),\n"
        s += "  \"last_model\": \(jsonQuote(lastModel)),\n"
        s += "  \"entry_count\": \(entryCount),\n"
        s += "  \"tokens\": { \"in\": \(tokensIn), \"out\": \(tokensOut), \"cache_read\": \(cacheRead) }\n"
        s += "}\n"
        return s
    }
}

// MARK: - Session paths + git helpers

enum SessionPaths {
    static func homeDir() -> String {
        if let h = ProcessInfo.processInfo.environment["HOME"], !h.isEmpty { return h }
        return NSHomeDirectory()
    }

    static func sessionsDir() -> String {
        return homeDir() + "/.tinyagent/sessions"
    }

    static func ensureSessionsDir() throws {
        let dir = sessionsDir()
        try FileManager.default.createDirectory(
            atPath: dir, withIntermediateDirectories: true, attributes: nil)
    }

    static func jsonlPath(_ id: String) -> String { sessionsDir() + "/\(id).jsonl" }
    static func metaPath(_ id: String) -> String  { sessionsDir() + "/\(id).meta.json" }

    /// Find the most-recently modified `<id>.jsonl` in the sessions dir.
    static func findLastSessionId() -> String? {
        let dir = sessionsDir()
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: dir) else {
            return nil
        }
        var best: (id: String, mtime: Date)?
        for name in entries where name.hasSuffix(".jsonl") {
            let full = dir + "/" + name
            if let attrs = try? FileManager.default.attributesOfItem(atPath: full),
               let mtime = attrs[.modificationDate] as? Date {
                if best == nil || mtime > best!.mtime {
                    let id = String(name.dropLast(".jsonl".count))
                    best = (id, mtime)
                }
            }
        }
        return best?.id
    }
}

/// Run `git branch --show-current` in `pwd`. Returns nil if the command fails
/// (not a repo, git not installed, empty output — all silently collapse to nil).
func gitCurrentBranch(pwd: String) -> String? {
    let task = Process()
    task.launchPath = "/usr/bin/env"
    task.arguments = ["git", "-C", pwd, "branch", "--show-current"]
    let pipe = Pipe()
    task.standardOutput = pipe
    task.standardError = Pipe()  // swallow "not a git repo" noise
    do {
        try task.run()
    } catch {
        return nil
    }
    task.waitUntilExit()
    guard task.terminationStatus == 0 else { return nil }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    let s = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return s.isEmpty ? nil : s
}

// MARK: - Session log actor
//
// Owns the append-only JSONL file handle and the in-memory SessionMeta.
// All writes go through `append(_:)`; meta is flushed on `close()` and every
// 20 entries as a safety net (see JOURNAL for the cadence rationale).

actor SessionLog {
    private let id: String
    private let path: String
    private var handle: FileHandle
    private var meta: SessionMeta
    private var flushEvery: Int = 20
    private var sinceLastFlush: Int = 0

    init(id: String, path: String, meta: SessionMeta, handle: FileHandle) {
        self.id = id
        self.path = path
        self.meta = meta
        self.handle = handle
    }

    /// Open (or create) the JSONL file for append, returning a SessionLog
    /// bound to it. Does NOT emit the session_start entry — callers decide
    /// whether to (fresh session yes; resume no).
    static func open(id: String, meta: SessionMeta) throws -> SessionLog {
        try SessionPaths.ensureSessionsDir()
        let path = SessionPaths.jsonlPath(id)
        let fm = FileManager.default
        if !fm.fileExists(atPath: path) {
            fm.createFile(atPath: path, contents: nil, attributes: nil)
        }
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        try handle.seekToEnd()
        return SessionLog(id: id, path: path, meta: meta, handle: handle)
    }

    func sessionId() -> String { id }
    func currentMeta() -> SessionMeta { meta }
    func setLastAgent(_ a: String) { meta.lastAgent = a }
    func setLastModel(_ m: String) { meta.lastModel = m }

    func append(_ entry: Entry) {
        let line = entry.jsonLine() + "\n"
        if let data = line.data(using: .utf8) {
            do {
                try handle.write(contentsOf: data)
            } catch {
                // We can't reasonably recover from a write failure mid-session.
                // Log to stderr; the TUI stays alive.
                FileHandle.standardError.write(Data("session log write failed: \(error)\n".utf8))
            }
        }
        meta.entryCount += 1
        meta.updatedAt = ISOTime.now()

        // Accumulate usage from assistant messages into the meta counters.
        switch entry {
        case let .message(_, _, _, _, _, usage, _):
            if let u = usage {
                meta.tokensIn += u.input
                meta.tokensOut += u.output
                meta.cacheRead += u.cacheRead
            }
        case let .assistantMessage(_, _, _, _, usage, _):
            if let u = usage {
                meta.tokensIn += u.input
                meta.tokensOut += u.output
                meta.cacheRead += u.cacheRead
            }
        default:
            break
        }

        sinceLastFlush += 1
        if sinceLastFlush >= flushEvery {
            sinceLastFlush = 0
            writeMetaUnchecked()
        }
    }

    /// Flush the meta file and close the JSONL handle. Safe to call multiple
    /// times; the handle close is idempotent after the first.
    func close() {
        writeMetaUnchecked()
        try? handle.close()
    }

    private func writeMetaUnchecked() {
        meta.updatedAt = ISOTime.now()
        let text = meta.jsonString()
        let tmp = SessionPaths.metaPath(id) + ".tmp"
        let final = SessionPaths.metaPath(id)
        do {
            try text.write(toFile: tmp, atomically: true, encoding: .utf8)
            // Atomic replace.
            _ = try? FileManager.default.removeItem(atPath: final)
            try FileManager.default.moveItem(atPath: tmp, toPath: final)
        } catch {
            FileHandle.standardError.write(Data("session meta write failed: \(error)\n".utf8))
        }
    }
}

/// Read a JSONL session file, parse each line as a top-level JSON object, and
/// return a flat array of (type, object) pairs. We only interpret `message`
/// entries during resume; other types are ignored for step 4 but still
/// surface in this parse result so future steps can use it.
func readSessionEntries(path: String) -> [[String: Any]] {
    guard let contents = try? String(contentsOfFile: path, encoding: .utf8) else {
        return []
    }
    var out: [[String: Any]] = []
    for rawLine in contents.split(separator: "\n", omittingEmptySubsequences: true) {
        let line = String(rawLine)
        guard let data = line.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            continue
        }
        out.append(obj)
    }
    return out
}

/// Extract the flat text from a message entry's `content` array (concatenate
/// all text blocks). Empty string if no text content.
func messageText(from obj: [String: Any]) -> String {
    guard let content = obj["content"] as? [[String: Any]] else { return "" }
    var s = ""
    for block in content {
        if let t = block["type"] as? String, t == "text",
           let text = block["text"] as? String {
            s += text
        }
    }
    return s
}

// MARK: - Tools (step 5)
//
// Four tools: read / write / bash / grep. Each is a plain Swift function that
// takes decoded input and returns a `ToolResult`. The agent loop (step 6) will
// wire these into the streaming path; for step 5 we only expose them via the
// `--tool-test` verification harness.
//
// Tools are stateless transforms. No actor per tool — a function is enough.

/// The language-agnostic result shape from SPEC §Architectural contracts.
struct ToolResult {
    var content: String
    var isError: Bool
    var truncated: Bool
    var originalBytes: Int

    /// JSON object emitted by `--tool-test`. Hand-rolled so key order is
    /// stable (`content`, `is_error`, `truncated`, `original_bytes`) — matches
    /// the SPEC example and diffs cleanly against other implementations.
    func jsonLine() -> String {
        var s = "{"
        s += "\"content\":\(jsonQuote(content)),"
        s += "\"is_error\":\(isError ? "true" : "false"),"
        s += "\"truncated\":\(truncated ? "true" : "false"),"
        s += "\"original_bytes\":\(originalBytes)"
        s += "}"
        return s
    }
}

// MARK: Tool schemas (Anthropic `tools` request field)
//
// Each schema is `{name, description, input_schema: {type, properties, required}}`.
// Encodable through `JSONEncoder` — we DO use the encoder here (unlike JSONL
// entries) because the provider accepts any valid JSON; key order doesn't
// matter and Codable keeps the schema definitions readable.

struct ToolProperty: Encodable {
    let type: String
    let description: String?
    let `default`: PropertyDefault?

    enum PropertyDefault: Encodable {
        case int(Int)
        case bool(Bool)
        func encode(to encoder: Encoder) throws {
            var c = encoder.singleValueContainer()
            switch self {
            case .int(let i): try c.encode(i)
            case .bool(let b): try c.encode(b)
            }
        }
    }

    init(type: String, description: String? = nil, default defaultValue: PropertyDefault? = nil) {
        self.type = type
        self.description = description
        self.default = defaultValue
    }
}

struct ToolInputSchema: Encodable {
    let type: String
    let properties: [String: ToolProperty]
    let required: [String]
}

struct ToolSchema: Encodable {
    let name: String
    let description: String
    let input_schema: ToolInputSchema
}

enum ToolCatalog {
    static let all: [ToolSchema] = [readSchema, writeSchema, bashSchema, grepSchema]

    static let readSchema = ToolSchema(
        name: "read",
        description: "Read a UTF-8 text file from disk. Optional line-based offset/limit. Binary files are rejected with a clear error.",
        input_schema: ToolInputSchema(
            type: "object",
            properties: [
                "path": ToolProperty(type: "string", description: "Path to the file to read."),
                "offset": ToolProperty(type: "integer", description: "0-indexed line offset into the file."),
                "limit": ToolProperty(type: "integer", description: "Maximum lines to return.", default: .int(2000)),
            ],
            required: ["path"]))

    static let writeSchema = ToolSchema(
        name: "write",
        description: "Write a UTF-8 string to a file. Creates parent directories. Overwrites freely. Returns bytes_written.",
        input_schema: ToolInputSchema(
            type: "object",
            properties: [
                "path": ToolProperty(type: "string", description: "Path to the file to write."),
                "content": ToolProperty(type: "string", description: "UTF-8 content to write."),
            ],
            required: ["path", "content"]))

    static let bashSchema = ToolSchema(
        name: "bash",
        description: "Run a shell command via /bin/bash -c. Streams stdout+stderr into a single buffer. Output truncated at 100KB / 2000 lines. Kills the process tree on timeout.",
        input_schema: ToolInputSchema(
            type: "object",
            properties: [
                "command": ToolProperty(type: "string", description: "Shell command to execute."),
                "timeout_s": ToolProperty(type: "integer", description: "Timeout in seconds.", default: .int(120)),
            ],
            required: ["command"]))

    static let grepSchema = ToolSchema(
        name: "grep",
        description: "Search files for a pattern. Prefers ripgrep (respects .gitignore); falls back to grep -rn if rg is missing.",
        input_schema: ToolInputSchema(
            type: "object",
            properties: [
                "pattern": ToolProperty(type: "string", description: "Regex pattern to search for."),
                "path": ToolProperty(type: "string", description: "File or directory to search. Defaults to current directory."),
                "glob": ToolProperty(type: "string", description: "Glob filter (rg only)."),
                "case_insensitive": ToolProperty(type: "boolean", description: "Case-insensitive match.", default: .bool(false)),
            ],
            required: ["pattern"]))
}

// MARK: Truncation helpers

/// Apply the bash-style truncation caps: 100KB AND 2000 lines, whichever hits
/// first. Returns the possibly-truncated string and a flag.
func truncateBashOutput(_ s: String) -> (String, Bool) {
    let maxBytes = 100 * 1024
    let maxLines = 2000
    var truncated = false

    // Byte cap first — cheaper to measure on a Swift `String` via utf8.count.
    var working = s
    if working.utf8.count > maxBytes {
        // Walk utf8 and find a safe cut point at the byte limit.
        let utf8 = Array(working.utf8)
        let head = Array(utf8.prefix(maxBytes))
        working = String(decoding: head, as: UTF8.self)
        truncated = true
    }

    // Line cap.
    let lines = working.split(separator: "\n", omittingEmptySubsequences: false)
    if lines.count > maxLines {
        working = lines.prefix(maxLines).joined(separator: "\n")
        truncated = true
    }

    return (working, truncated)
}

// MARK: read

func runReadTool(path: String, offset: Int = 0, limit: Int = 2000) -> ToolResult {
    let fm = FileManager.default
    let originalBytes: Int
    if let attrs = try? fm.attributesOfItem(atPath: path),
       let size = attrs[.size] as? NSNumber {
        originalBytes = size.intValue
    } else {
        originalBytes = 0
    }

    guard fm.fileExists(atPath: path) else {
        return ToolResult(
            content: "read: file not found: \(path)",
            isError: true, truncated: false, originalBytes: 0)
    }

    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
        return ToolResult(
            content: "read: failed to open: \(path)",
            isError: true, truncated: false, originalBytes: originalBytes)
    }

    guard let text = String(data: data, encoding: .utf8) else {
        return ToolResult(
            content: "binary file: \(path) (\(data.count) bytes, failed UTF-8 decode)",
            isError: true, truncated: false, originalBytes: originalBytes)
    }

    // Line-based slicing. Preserve trailing newline semantics by splitting on
    // "\n" without dropping empties, then re-joining.
    let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
    let totalLines = lines.count
    let start = max(0, offset)
    let end = min(totalLines, start + max(0, limit))
    let slice: [String]
    if start >= totalLines {
        slice = []
    } else {
        slice = lines[start..<end].map(String.init)
    }
    let out = slice.joined(separator: "\n")
    let truncated = (end < totalLines) || (start > 0 && start < totalLines && end == totalLines && false)
        || (offset > 0)
        || (totalLines > slice.count)
    // Simpler: truncated iff the returned line count is less than the full file.
    let actuallyTruncated = slice.count < totalLines
    _ = truncated  // silence unused

    return ToolResult(
        content: out,
        isError: false,
        truncated: actuallyTruncated,
        originalBytes: originalBytes)
}

// MARK: write

func runWriteTool(path: String, content: String) -> ToolResult {
    let fm = FileManager.default
    let url = URL(fileURLWithPath: path)
    let parent = url.deletingLastPathComponent()
    do {
        try fm.createDirectory(at: parent, withIntermediateDirectories: true, attributes: nil)
    } catch {
        return ToolResult(
            content: "write: failed to create parent dir: \(error.localizedDescription)",
            isError: true, truncated: false, originalBytes: 0)
    }

    let data = Data(content.utf8)
    do {
        try data.write(to: url, options: .atomic)
    } catch {
        return ToolResult(
            content: "write: failed to write file: \(error.localizedDescription)",
            isError: true, truncated: false, originalBytes: 0)
    }

    let bytesWritten = data.count
    // Return `{bytes_written: N}` as the content payload.
    let payload = "{\"bytes_written\":\(bytesWritten)}"
    return ToolResult(
        content: payload,
        isError: false,
        truncated: false,
        originalBytes: bytesWritten)
}

// MARK: bash
//
// /bin/bash -c "<command>". Interleave stdout+stderr via a single Pipe shared
// between both fds (Process allows this). On timeout: kill -TERM on the
// process group, wait 500ms, then kill -KILL if still alive.
//
// Process-group kill requires the child to be its own pgid leader; we set
// that via a setpgid wrapper in the shell command so a plain `Process.kill`
// on the pgid takes out subprocesses too. On macOS, `Process` spawns under the
// same pgid as the parent by default; to split, we exec `/bin/bash -c` through
// `setsid`-like behavior by using `setpgid` via a shell prefix.

func runBashTool(command: String, timeoutSec: Int = 120) -> ToolResult {
    let process = Process()
    process.launchPath = "/bin/bash"
    // The shell prefix makes the child the pgid leader so we can kill the
    // whole tree. `exec` avoids a bash-in-the-middle.
    process.arguments = ["-c", command]

    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe

    // Ask the kernel to give the child its own process group so we can signal
    // the whole tree. On Darwin, Process doesn't expose setpgid directly; we
    // use the `processGroupIdentifier` shim via `qualityOfService` — or rather
    // we wrap the command with an inline shell that calls `exec`. For now the
    // simpler approach: after launch, call `setpgid(pid, pid)` via Darwin.
    do {
        try process.run()
    } catch {
        return ToolResult(
            content: "bash: failed to launch: \(error.localizedDescription)",
            isError: true, truncated: false, originalBytes: 0)
    }

    // Put the child in its own process group so we can kill the tree.
    // setpgid may race with the child's own exec; we retry once on EACCES.
    let childPid = process.processIdentifier
    var sp = setpgid(childPid, childPid)
    if sp != 0 && errno == EACCES {
        // Child already called execve; fall back to signalling the child pid.
        sp = 0
    }
    _ = sp

    // Drain output on a background queue so the pipe buffer never fills.
    // Use a reference-typed box so the closure capture is Sendable-clean.
    final class DataBox: @unchecked Sendable {
        var data = Data()
        let lock = NSLock()
        func append(_ d: Data) { lock.lock(); data.append(d); lock.unlock() }
        func snapshot() -> Data { lock.lock(); let s = data; lock.unlock(); return s }
    }
    let readHandle = pipe.fileHandleForReading
    let collected = DataBox()
    let drainQueue = DispatchQueue(label: "tinyagent.bash.drain")
    let drainDone = DispatchSemaphore(value: 0)
    drainQueue.async {
        while true {
            let chunk = readHandle.availableData
            if chunk.isEmpty { break }
            collected.append(chunk)
        }
        drainDone.signal()
    }

    // Timer thread: after `timeoutSec`, TERM then KILL the process group.
    let timedOutFlag = DispatchQueue(label: "tinyagent.bash.flag")
    var didTimeOut = false
    let timeoutQueue = DispatchQueue(label: "tinyagent.bash.timeout")
    let deadline = DispatchTime.now() + .seconds(timeoutSec)
    let timeoutItem = DispatchWorkItem {
        // Still running?
        guard process.isRunning else { return }
        timedOutFlag.sync { didTimeOut = true }
        // Negative pid = target process group.
        _ = kill(-childPid, SIGTERM)
        _ = kill(childPid, SIGTERM)  // belt-and-braces
        Thread.sleep(forTimeInterval: 0.5)
        if process.isRunning {
            _ = kill(-childPid, SIGKILL)
            _ = kill(childPid, SIGKILL)
        }
    }
    timeoutQueue.asyncAfter(deadline: deadline, execute: timeoutItem)

    process.waitUntilExit()
    timeoutItem.cancel()

    // Flush the drain — close the write end so readHandle returns EOF.
    try? pipe.fileHandleForWriting.close()
    drainDone.wait()

    let exitCode = Int(process.terminationStatus)
    let reason = process.terminationReason
    let ranOutOfTime = timedOutFlag.sync { didTimeOut }

    let collectedData = collected.snapshot()
    let raw = String(decoding: collectedData, as: UTF8.self)
    let originalBytes = collectedData.count
    let (capped, cappedTruncated) = truncateBashOutput(raw)

    var body = capped
    if !body.isEmpty && !body.hasSuffix("\n") { body += "\n" }
    if ranOutOfTime {
        body += "[bash: timed out after \(timeoutSec)s; process tree killed]\n"
    }
    body += "exit=\(exitCode)"

    // is_error iff exit ≠ 0 (a timeout produces a non-zero exit, so this
    // automatically flags timeouts too). Signal-termination (reason == .uncaughtSignal)
    // also typically yields a non-zero exit code.
    let isErr = (exitCode != 0) || ranOutOfTime || reason == .uncaughtSignal

    return ToolResult(
        content: body,
        isError: isErr,
        truncated: cappedTruncated,
        originalBytes: originalBytes)
}

// MARK: grep

/// Locate the first match of `cmd` on PATH. Returns nil if not found.
func whichBinary(_ cmd: String) -> String? {
    let pathEnv = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin"
    for dir in pathEnv.split(separator: ":") {
        let full = "\(dir)/\(cmd)"
        if FileManager.default.isExecutableFile(atPath: full) {
            return full
        }
    }
    return nil
}

func runGrepTool(pattern: String, path: String? = nil, glob: String? = nil, caseInsensitive: Bool = false) -> ToolResult {
    let rgPath = whichBinary("rg")
    let usingRg = rgPath != nil

    let process = Process()
    var args: [String] = []
    if let rg = rgPath {
        process.launchPath = rg
        args = ["--color=never", "--no-heading", "-n"]
        if caseInsensitive { args.append("--ignore-case") }
        if let g = glob {
            args.append(contentsOf: ["--glob", g])
        }
        args.append("--")
        args.append(pattern)
        if let p = path { args.append(p) }
    } else {
        // Fallback: grep -rn [--ignore-case] <pattern> [path]
        process.launchPath = "/usr/bin/grep"
        args = ["-rn"]
        if caseInsensitive { args.append("--ignore-case") }
        args.append("--")
        args.append(pattern)
        args.append(path ?? ".")
    }
    process.arguments = args

    let pipe = Pipe()
    let errPipe = Pipe()
    process.standardOutput = pipe
    process.standardError = errPipe

    do {
        try process.run()
    } catch {
        return ToolResult(
            content: "grep: failed to launch \(usingRg ? "rg" : "grep"): \(error.localizedDescription)",
            isError: true, truncated: false, originalBytes: 0)
    }

    // Drain both handles on background queues.
    final class GrepBox: @unchecked Sendable {
        var data = Data()
        let lock = NSLock()
        func append(_ d: Data) { lock.lock(); data.append(d); lock.unlock() }
        func snapshot() -> Data { lock.lock(); let s = data; lock.unlock(); return s }
    }
    let outBox = GrepBox()
    let errBox = GrepBox()
    let group = DispatchGroup()
    group.enter()
    DispatchQueue.global().async {
        while true {
            let c = pipe.fileHandleForReading.availableData
            if c.isEmpty { break }
            outBox.append(c)
        }
        group.leave()
    }
    group.enter()
    DispatchQueue.global().async {
        while true {
            let c = errPipe.fileHandleForReading.availableData
            if c.isEmpty { break }
            errBox.append(c)
        }
        group.leave()
    }

    process.waitUntilExit()
    group.wait()

    let exitCode = Int(process.terminationStatus)
    let outData = outBox.snapshot()
    let errData = errBox.snapshot()
    let outText = String(decoding: outData, as: UTF8.self)
    let errText = String(decoding: errData, as: UTF8.self)

    // Exit 0 = matches; 1 = no matches; >1 = real error (both rg and grep follow this).
    let isErr = !(exitCode == 0 || exitCode == 1)
    var content = outText
    if isErr && !errText.isEmpty {
        if !content.isEmpty && !content.hasSuffix("\n") { content += "\n" }
        content += errText
    }
    let originalBytes = outData.count + errData.count

    // Light-touch line-cap for grep too: 2000 lines is more than enough.
    let (capped, truncated) = truncateBashOutput(content)

    return ToolResult(
        content: capped,
        isError: isErr,
        truncated: truncated,
        originalBytes: originalBytes)
}

// MARK: Tool dispatcher (for --tool-test and step 6)

enum ToolDispatchError: Error, CustomStringConvertible {
    case unknownTool(String)
    case badArgs(String)

    var description: String {
        switch self {
        case .unknownTool(let n): return "unknown tool: \(n)"
        case .badArgs(let msg):   return "bad args: \(msg)"
        }
    }
}

/// Dispatch a tool by name with already-parsed JSON input. Returns a
/// `ToolResult` or throws `ToolDispatchError` on unknown tool / bad args.
/// Intentionally synchronous — the tools are all blocking I/O wrapped above,
/// and the step-6 agent loop will call this from a background task.
func dispatchTool(name: String, input: [String: Any]) throws -> ToolResult {
    switch name {
    case "read":
        guard let path = input["path"] as? String else {
            throw ToolDispatchError.badArgs("read: missing 'path' (string)")
        }
        let offset = (input["offset"] as? Int) ?? 0
        let limit = (input["limit"] as? Int) ?? 2000
        return runReadTool(path: path, offset: offset, limit: limit)

    case "write":
        guard let path = input["path"] as? String else {
            throw ToolDispatchError.badArgs("write: missing 'path' (string)")
        }
        guard let content = input["content"] as? String else {
            throw ToolDispatchError.badArgs("write: missing 'content' (string)")
        }
        return runWriteTool(path: path, content: content)

    case "bash":
        guard let command = input["command"] as? String else {
            throw ToolDispatchError.badArgs("bash: missing 'command' (string)")
        }
        let timeout = (input["timeout_s"] as? Int) ?? 120
        return runBashTool(command: command, timeoutSec: timeout)

    case "grep":
        guard let pattern = input["pattern"] as? String else {
            throw ToolDispatchError.badArgs("grep: missing 'pattern' (string)")
        }
        let path = input["path"] as? String
        let glob = input["glob"] as? String
        let ci = (input["case_insensitive"] as? Bool) ?? false
        return runGrepTool(pattern: pattern, path: path, glob: glob, caseInsensitive: ci)

    default:
        throw ToolDispatchError.unknownTool(name)
    }
}

// MARK: - Agent loop (step 6)
//
// The agent loop stitches together step 3 (streaming) + step 5 (tools):
//
//   while true:
//     stream the next turn (text chunks + tool_use content blocks)
//     append assistant message to JSONL (blocks preserved in-order)
//     if stop_reason == end_turn: break
//     if stop_reason == tool_use: dispatch each tool, append tool_result JSONL
//                                 entries, build a user message of tool_result
//                                 content blocks, go again
//
// We cap the loop at `maxTurns` as a safety bound against model loops.
//
// `AgentLoop` is an actor so the running loop's cancellation handle can be
// reached from another task (Esc-cancel in the TUI). One loop per agent step.

/// Progress callback — all methods must be nonisolated-safe to call from the
/// loop's Task context. Passed a closure-bag rather than a protocol to keep
/// call-sites light and avoid ceremony around `@Sendable`.
struct AgentLoopHooks: Sendable {
    /// Called once per streaming turn, right before the first byte hits the wire.
    var onTurnStart: @Sendable (_ turn: Int) -> Void = { _ in }
    /// Called for each text delta chunk as it arrives (inline streaming UX).
    var onText: @Sendable (_ chunk: String) -> Void = { _ in }
    /// Called when a tool_use block starts streaming. Fires before the input JSON
    /// is complete — useful for flipping status to `tool: <name>`.
    var onToolStart: @Sendable (_ id: String, _ name: String) -> Void = { _, _ in }
    /// Called once a tool_use input is fully assembled and ready to dispatch.
    /// Fires before the tool executes.
    var onToolDispatch: @Sendable (_ name: String, _ inputJson: String) -> Void = { _, _ in }
    /// Called after a tool finishes executing, with the result + duration in ms.
    var onToolDone: @Sendable (_ name: String, _ result: ToolResult) -> Void = { _, _ in }
    /// Called after a streaming turn finalizes (either end_turn or after we've
    /// dispatched tools and know we'll loop again).
    var onTurnEnd: @Sendable (_ stopReason: String) -> Void = { _ in }
}

/// Outcome of a single agent turn (one provider round-trip).
struct TurnOutcome {
    let blocks: [AssistantBlock]
    let stopReason: String
    let usageIn: Int
    let usageOut: Int
    let toolUses: [ToolUseBlock]
}

actor AgentLoop {
    private let client: AnthropicClient
    private let log: SessionLog
    private let agent: String
    private let model: String
    private let systemPrompt: String?
    private let tools: [ToolSchema]
    private let maxTurns: Int
    private let hooks: AgentLoopHooks

    /// Conversation history passed to the provider each turn. We build it once
    /// and mutate in place — no re-read from disk — because the loop is the
    /// sole writer inside a single `runUserTurn` invocation.
    private var history: [Msg] = []

    /// In-flight provider stream task; captured so `cancel()` can interrupt.
    private var current: Task<Void, Never>?
    /// Cancelled? Set by `cancel()` — the outer loop checks this between turns.
    private var cancelRequested: Bool = false

    /// Rolling totals across all turns of the latest user turn.
    private(set) var totalUsageIn: Int = 0
    private(set) var totalUsageOut: Int = 0
    private(set) var totalTurns: Int = 0
    private(set) var totalToolCalls: Int = 0

    init(client: AnthropicClient, log: SessionLog, agent: String, model: String,
         systemPrompt: String?, tools: [ToolSchema], maxTurns: Int = 10,
         hooks: AgentLoopHooks) {
        self.client = client
        self.log = log
        self.agent = agent
        self.model = model
        self.systemPrompt = systemPrompt
        self.tools = tools
        self.maxTurns = maxTurns
        self.hooks = hooks
    }

    /// Seed the conversation history from prior session entries (e.g. on resume).
    /// For fresh sessions this is a no-op.
    func seedHistory(_ msgs: [Msg]) { history = msgs }

    /// Cancel the in-flight provider stream and flag the outer loop to stop.
    func cancel() {
        cancelRequested = true
        current?.cancel()
    }

    /// Run one full user turn: appends the user message, loops until end_turn
    /// or max-turns, returns the accumulated assistant text of the final turn.
    /// Throws on unrecoverable provider errors; cancellation is reported via
    /// the returned `Outcome.cancelled` flag.
    struct Outcome {
        var finalText: String
        var turns: Int
        var toolCalls: Int
        var usageIn: Int
        var usageOut: Int
        var cancelled: Bool
        var hitMaxTurns: Bool
    }

    func runUserTurn(_ userText: String) async throws -> Outcome {
        // Reset per-turn counters but keep conversation history.
        cancelRequested = false
        totalUsageIn = 0
        totalUsageOut = 0
        totalTurns = 0
        totalToolCalls = 0

        // Append user message to history + persist JSONL.
        let userBlocks = "[{\"type\":\"text\",\"text\":\(jsonQuote(userText))}]"
        history.append(Msg(role: "user", contentJson: userBlocks))
        await log.append(.message(
            id: ULID.generate(), ts: ISOTime.now(),
            role: .user, agent: agent, text: userText,
            usage: nil, stopReason: nil))

        var finalText = ""
        var hitMax = false
        var turn = 0

        while turn < maxTurns {
            if cancelRequested { break }
            turn += 1
            totalTurns = turn
            hooks.onTurnStart(turn)

            let outcome = try await runOneTurn()
            totalUsageIn += outcome.usageIn
            totalUsageOut += outcome.usageOut

            // Persist the assistant message (text + tool_use blocks, in order).
            if !outcome.blocks.isEmpty {
                await log.append(.assistantMessage(
                    id: ULID.generate(), ts: ISOTime.now(),
                    agent: agent, blocks: outcome.blocks,
                    usage: EntryUsage(input: outcome.usageIn, output: outcome.usageOut, cacheRead: 0),
                    stopReason: outcome.stopReason))
            }

            // Extract final-turn text for the outcome return value.
            var turnText = ""
            for b in outcome.blocks {
                if case .text(let t) = b { turnText += t }
            }
            if !turnText.isEmpty { finalText = turnText }

            // Append assistant message to history regardless (needed for the
            // next request when we have tool_use).
            if !outcome.blocks.isEmpty {
                history.append(Msg(role: "assistant",
                                   contentJson: encodeBlocksAsJsonArray(outcome.blocks)))
            }

            hooks.onTurnEnd(outcome.stopReason)

            // Terminate: no tool calls means we're done (end_turn, or any other
            // stop_reason without pending tools).
            if outcome.toolUses.isEmpty {
                break
            }

            // Dispatch each tool, build tool_result content blocks for the
            // next user message, and persist session entries.
            var resultBlocks: [String] = []
            for tu in outcome.toolUses {
                if cancelRequested { break }
                totalToolCalls += 1

                let input: [String: Any]
                if let data = tu.inputJson.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    input = obj
                } else {
                    input = [:]
                }

                hooks.onToolDispatch(tu.name, tu.inputJson)

                let result: ToolResult
                do {
                    result = try dispatchTool(name: tu.name, input: input)
                } catch {
                    result = ToolResult(
                        content: "tool dispatch error: \(error)",
                        isError: true, truncated: false, originalBytes: 0)
                }

                hooks.onToolDone(tu.name, result)

                // Persist tool_result session entry (SPEC §Data model).
                await log.append(.toolResult(
                    id: ULID.generate(), ts: ISOTime.now(),
                    callId: tu.id, isError: result.isError,
                    content: result.content,
                    truncated: result.truncated,
                    originalBytes: result.originalBytes))

                // Build the content block that goes into the next user message.
                var block = "{\"type\":\"tool_result\""
                block += ",\"tool_use_id\":\(jsonQuote(tu.id))"
                block += ",\"content\":\(jsonQuote(result.content))"
                if result.isError {
                    block += ",\"is_error\":true"
                }
                block += "}"
                resultBlocks.append(block)
            }

            if cancelRequested { break }

            // Build + append the tool_result user message for the next turn.
            let userContent = "[" + resultBlocks.joined(separator: ",") + "]"
            history.append(Msg(role: "user", contentJson: userContent))

            // Loop continues. If stop_reason wasn't tool_use we still loop once
            // so the model can react to the result — but in practice Anthropic
            // returns `tool_use` exactly when we have tool_use blocks.
            if outcome.stopReason == "end_turn" && outcome.toolUses.isEmpty {
                break
            }
        }

        if turn >= maxTurns { hitMax = true }

        return Outcome(
            finalText: finalText,
            turns: turn,
            toolCalls: totalToolCalls,
            usageIn: totalUsageIn,
            usageOut: totalUsageOut,
            cancelled: cancelRequested,
            hitMaxTurns: hitMax)
    }

    /// One round-trip: stream → accumulate blocks → return outcome. Handles
    /// cancellation by throwing CancellationError (we catch in runUserTurn).
    private func runOneTurn() async throws -> TurnOutcome {
        // Per-turn accumulation.
        var blocks: [AssistantBlock] = []
        var textBuf = ""
        // Tool blocks in progress, keyed by id. `order` maintains the emit
        // sequence so the final `blocks` array reflects the stream order.
        var toolBufs: [String: (name: String, input: String)] = [:]
        var toolOrder: [String] = []
        var usageIn = 0
        var usageOut = 0
        var stopReason = "end_turn"

        func flushText() {
            if !textBuf.isEmpty {
                blocks.append(.text(textBuf))
                textBuf = ""
            }
        }

        let stream = client.streamPromptMessages(
            messages: history, tools: tools, system: systemPrompt,
            model: model)
        // Drive the stream inside an iterator so we can plumb cancellation
        // through `current`.
        do {
            for try await delta in stream {
                try Task.checkCancellation()
                switch delta {
                case .text(let t):
                    textBuf += t
                    hooks.onText(t)
                case .thinking:
                    break
                case .usage(let i, let o):
                    if i > 0 { usageIn = i }
                    if o > 0 { usageOut = o }
                case .stop(let r):
                    stopReason = r
                case .toolUseStart(let id, let name):
                    flushText()
                    toolBufs[id] = (name, "")
                    toolOrder.append(id)
                    hooks.onToolStart(id, name)
                case .toolUseDelta(let id, let partial):
                    if var b = toolBufs[id] {
                        b.input += partial
                        toolBufs[id] = b
                    }
                case .toolUseStop(let id):
                    if let b = toolBufs[id] {
                        blocks.append(.toolUse(id: id, name: b.name,
                                               inputJson: b.input.isEmpty ? "{}" : b.input))
                    }
                }
            }
        } catch is CancellationError {
            flushText()
            throw CancellationError()
        }

        flushText()

        // Collect tool_use blocks in emitted order for the outer loop.
        var toolUses: [ToolUseBlock] = []
        for id in toolOrder {
            if let b = toolBufs[id] {
                toolUses.append(ToolUseBlock(id: id, name: b.name,
                                             inputJson: b.input.isEmpty ? "{}" : b.input))
            }
        }

        return TurnOutcome(
            blocks: blocks, stopReason: stopReason,
            usageIn: usageIn, usageOut: usageOut, toolUses: toolUses)
    }
}

/// Render an in-memory `[AssistantBlock]` back to the content-block JSON array
/// we'll ship to Anthropic on the next turn. Keeps `input` embedded verbatim.
func encodeBlocksAsJsonArray(_ blocks: [AssistantBlock]) -> String {
    var s = "["
    for (i, b) in blocks.enumerated() {
        if i > 0 { s += "," }
        switch b {
        case .text(let t):
            s += "{\"type\":\"text\",\"text\":\(jsonQuote(t))}"
        case .toolUse(let id, let name, let inputJson):
            let input = inputJson.isEmpty ? "{}" : inputJson
            s += "{\"type\":\"tool_use\",\"id\":\(jsonQuote(id)),\"name\":\(jsonQuote(name)),\"input\":\(input)}"
        }
    }
    s += "]"
    return s
}

// MARK: - System prompt rendering (lightweight for step 6)
//
// The SPEC ships rich prompt templates under `prompts/*.md` with {{placeholders}}.
// For step 6 we keep the wiring simple: read the coder prompt at runtime and
// substitute the handful of variables the template uses ({{tools}}, {{pwd}},
// {{git_branch}}, {{date}}, {{task}}). Full task-list rendering lands in step 8.

func loadCoderSystemPrompt(pwd: String, gitBranch: String?) -> String {
    // prompts/coder.md lives next to the binary in development; walk a few
    // plausible locations (binary dir, CWD, SwiftPM source dir) and take the
    // first hit. Falls back to a minimal inline prompt so the agent loop
    // still functions even if the file is missing.
    let fm = FileManager.default
    let candidates = [
        "prompts/coder.md",
        "../prompts/coder.md",
        "../../prompts/coder.md",
        "\(pwd)/prompts/coder.md",
        "\(pwd)/../prompts/coder.md",
    ]
    var template: String? = nil
    for c in candidates {
        if fm.fileExists(atPath: c),
           let s = try? String(contentsOfFile: c, encoding: .utf8) {
            template = s
            break
        }
    }
    let base = template ?? """
    # Identity

    You are the coder. You implement the user's request using the available tools and verify your work.

    # Capabilities

    {{tools}}

    # Behavior rules

    - Match existing code style. Prefer small diffs.
    - No comments unless asked.
    - After changes, verify by reading the file or running the appropriate command.
    - If something fails, stop and report — do not silently retry indefinitely.
    """

    // Build a tools listing and substitute placeholders.
    var toolsList = ""
    for t in ToolCatalog.all {
        toolsList += "- `\(t.name)` — \(t.description)\n"
    }
    let dateStr = ISO8601DateFormatter().string(from: Date())
    let branch = gitBranch ?? "(no git)"
    var out = base
    out = out.replacingOccurrences(of: "{{tools}}", with: toolsList)
    out = out.replacingOccurrences(of: "{{pwd}}", with: pwd)
    out = out.replacingOccurrences(of: "{{git_branch}}", with: branch)
    out = out.replacingOccurrences(of: "{{date}}", with: dateStr)
    out = out.replacingOccurrences(of: "{{task}}", with: "(none)")
    return out
}

// MARK: - --agent-prompt runner (step 6)
//
// Headless verification harness for the agent loop.
//   - Feeds one user message, runs the loop to completion.
//   - Assistant text streams to stdout (newline appended per turn).
//   - Each tool invocation prints a concise one-line marker to stderr.
//   - Session JSONL is written (user + assistant + tool_result entries).
//   - Prints [usage] input=N output=M turns=K tool_calls=T on end_turn.
//   - Max 10 turns; if exceeded, exit 1.

func runAgentPrompt(_ prompt: String) async {
    let client: AnthropicClient
    do {
        client = try AnthropicClient()
    } catch ProviderError.missingApiKey {
        fputs("error: ANTHROPIC_API_KEY not set\n", stderr)
        exit(2)
    } catch {
        fputs("error: \(error)\n", stderr)
        exit(2)
    }

    let pwd = FileManager.default.currentDirectoryPath
    let agent = "coder"
    let model = "claude-opus-4-5"
    let sessionId = ULID.generate()
    let now = ISOTime.now()
    let meta = SessionMeta(
        id: sessionId, createdAt: now, updatedAt: now, pwd: pwd,
        gitBranch: gitCurrentBranch(pwd: pwd),
        lastAgent: agent, lastModel: model,
        entryCount: 0, tokensIn: 0, tokensOut: 0, cacheRead: 0)

    let log: SessionLog
    do {
        log = try SessionLog.open(id: sessionId, meta: meta)
    } catch {
        fputs("error: session log open failed: \(error)\n", stderr)
        exit(1)
    }
    await log.append(.sessionStart(id: ULID.generate(), ts: ISOTime.now(),
                                   cwd: pwd, agent: agent, model: model))

    let systemPrompt = loadCoderSystemPrompt(pwd: pwd, gitBranch: gitCurrentBranch(pwd: pwd))

    print("[user] \(prompt)")
    fflush(stdout)

    // Hooks: stream text to stdout, tool markers to stderr.
    let hooks = AgentLoopHooks(
        onTurnStart: { _ in
            // Header so sequential turns are visually separable in the transcript.
            fputs("\n[coder] ", stdout)
            fflush(stdout)
        },
        onText: { chunk in
            fputs(chunk, stdout)
            fflush(stdout)
        },
        onToolStart: { _, name in
            fputs("[tool] \(name) ...\n", stderr)
        },
        onToolDispatch: { name, inputJson in
            // Render a concise one-line summary: `[tool] write path=/tmp/x (N bytes)`.
            let summary = summarizeToolInput(name: name, inputJson: inputJson)
            fputs("[tool] \(name) \(summary)\n", stderr)
        },
        onToolDone: { name, result in
            let tag = result.isError ? "err" : "ok"
            fputs("[tool] \(name) → \(tag) (\(result.originalBytes) bytes)\n", stderr)
        },
        onTurnEnd: { _ in }
    )

    let loop = AgentLoop(
        client: client, log: log, agent: agent, model: model,
        systemPrompt: systemPrompt, tools: ToolCatalog.all,
        maxTurns: 10, hooks: hooks)

    do {
        let outcome = try await loop.runUserTurn(prompt)
        fputs("\n", stdout)
        fflush(stdout)
        fputs("[usage] input=\(outcome.usageIn) output=\(outcome.usageOut) turns=\(outcome.turns) tool_calls=\(outcome.toolCalls)\n", stderr)
        await log.close()
        if outcome.hitMaxTurns {
            fputs("error: agent loop hit max-turns (\(10)) — aborting\n", stderr)
            exit(1)
        }
        exit(0)
    } catch {
        fputs("\nerror: \(error)\n", stderr)
        await log.close()
        exit(1)
    }
}

/// Render a short human-readable summary of a tool invocation input.
/// Examples:
///   write  → `path=/tmp/hello.txt (2 bytes)`
///   read   → `path=README.md offset=0 limit=5`
///   bash   → `command="ls -la"`
///   grep   → `pattern="foo" path=src/`
/// Falls back to the raw JSON when unknown.
func summarizeToolInput(name: String, inputJson: String) -> String {
    guard let data = inputJson.data(using: .utf8),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        return inputJson
    }
    switch name {
    case "write":
        let path = (obj["path"] as? String) ?? "?"
        let content = (obj["content"] as? String) ?? ""
        return "path=\(path) (\(content.utf8.count) bytes)"
    case "read":
        var s = "path=\((obj["path"] as? String) ?? "?")"
        if let o = obj["offset"] as? Int { s += " offset=\(o)" }
        if let l = obj["limit"] as? Int { s += " limit=\(l)" }
        return s
    case "bash":
        let c = (obj["command"] as? String) ?? ""
        let short = c.count > 60 ? String(c.prefix(57)) + "..." : c
        return "command=\(jsonQuote(short))"
    case "grep":
        var s = "pattern=\(jsonQuote((obj["pattern"] as? String) ?? ""))"
        if let p = obj["path"] as? String { s += " path=\(p)" }
        if let g = obj["glob"] as? String { s += " glob=\(g)" }
        return s
    default:
        return inputJson
    }
}

// MARK: --tool-test runner
//
// Usage: tinyagent-swift --tool-test <name> '<json-args>'
// Prints the ToolResult as a single JSON line on stdout. Exit 0 on successful
// invocation (even if the tool itself returned is_error:true). Exit 2 on
// parse / usage errors.

func runToolTest(name: String, jsonArgs: String) {
    guard let data = jsonArgs.data(using: .utf8),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        fputs("error: --tool-test: could not parse JSON args: \(jsonArgs)\n", stderr)
        exit(2)
    }

    do {
        let result = try dispatchTool(name: name, input: obj)
        print(result.jsonLine())
        exit(0)
    } catch let e as ToolDispatchError {
        fputs("error: \(e.description)\n", stderr)
        exit(2)
    } catch {
        fputs("error: \(error)\n", stderr)
        exit(2)
    }
}

// MARK: - CLI flag parsing

func valueForFlag(_ args: [String], _ flag: String) -> String? {
    var i = 0
    while i < args.count {
        let a = args[i]
        if a == flag {
            return i + 1 < args.count ? args[i + 1] : ""
        }
        if a.hasPrefix("\(flag)=") {
            return String(a.dropFirst(flag.count + 1))
        }
        i += 1
    }
    return nil
}

// MARK: - --debug-prompt runner (step 2)
//
// Step 4 decision: `--debug-prompt` is a one-shot whose whole purpose is to
// dump the raw provider response for inspection. We intentionally do NOT
// create a session file for it — it'd pollute `~/.tinyagent/sessions/` with a
// file per shell debug call. `--stream-prompt` is the opposite: it's how we
// smoke-test the real path, so it does write a session.

func runDebugPrompt(_ prompt: String) async {
    let client: AnthropicClient
    do {
        client = try AnthropicClient()
    } catch ProviderError.missingApiKey {
        fputs("error: ANTHROPIC_API_KEY not set\n", stderr)
        exit(2)
    } catch {
        fputs("error: \(error)\n", stderr)
        exit(2)
    }

    do {
        let data = try await client.debugPrompt(prompt)
        FileHandle.standardError.write(data)
        FileHandle.standardError.write(Data([0x0A]))
        exit(0)
    } catch {
        fputs("error: \(error)\n", stderr)
        exit(1)
    }
}

// MARK: - --stream-prompt runner (step 3)

func runStreamPrompt(_ prompt: String) async {
    let client: AnthropicClient
    do {
        client = try AnthropicClient()
    } catch ProviderError.missingApiKey {
        fputs("error: ANTHROPIC_API_KEY not set\n", stderr)
        exit(2)
    } catch {
        fputs("error: \(error)\n", stderr)
        exit(2)
    }

    // Start a session so the one-shot is visible to `jq` and `--resume last`.
    let pwd = FileManager.default.currentDirectoryPath
    let agent = "coder"
    let model = "claude-opus-4-5"
    let sessionId = ULID.generate()
    let now = ISOTime.now()
    let meta = SessionMeta(
        id: sessionId, createdAt: now, updatedAt: now, pwd: pwd,
        gitBranch: gitCurrentBranch(pwd: pwd),
        lastAgent: agent, lastModel: model,
        entryCount: 0, tokensIn: 0, tokensOut: 0, cacheRead: 0)

    let log: SessionLog
    do {
        log = try SessionLog.open(id: sessionId, meta: meta)
    } catch {
        fputs("error: session log open failed: \(error)\n", stderr)
        exit(1)
    }

    await log.append(.sessionStart(id: ULID.generate(), ts: ISOTime.now(),
                                   cwd: pwd, agent: agent, model: model))
    await log.append(.message(id: ULID.generate(), ts: ISOTime.now(),
                              role: .user, agent: agent, text: prompt,
                              usage: nil, stopReason: nil))

    // Header echo so a transcript is self-describing.
    print("[user] \(prompt)")
    fflush(stdout)

    var usageIn = 0
    var usageOut = 0
    var firstByteLogged = false
    var accumulated = ""
    var stopReason = "end_turn"
    let t0 = Date()

    do {
        for try await delta in client.streamPrompt(prompt) {
            switch delta {
            case .text(let chunk):
                if !firstByteLogged {
                    firstByteLogged = true
                    let ms = Int(Date().timeIntervalSince(t0) * 1000)
                    fputs("[ttfb] \(ms)ms\n", stderr)
                }
                accumulated += chunk
                fputs(chunk, stdout)
                fflush(stdout)
            case .thinking:
                break  // ignored in step 3
            case .toolUseStart, .toolUseDelta, .toolUseStop:
                break  // step 3 doesn't send tools; ignore if model emits unprompted
            case .usage(let i, let o):
                // message_start gives input tokens; message_delta gives final output.
                if i > 0 { usageIn = i }
                if o > 0 { usageOut = o }
            case .stop(let reason):
                stopReason = reason
            }
        }
        fputs("\n", stdout)
        fflush(stdout)
        fputs("[usage] input=\(usageIn) output=\(usageOut)\n", stderr)

        await log.append(.message(
            id: ULID.generate(), ts: ISOTime.now(),
            role: .assistant, agent: agent, text: accumulated,
            usage: EntryUsage(input: usageIn, output: usageOut, cacheRead: 0),
            stopReason: stopReason))
        await log.close()
        exit(0)
    } catch {
        fputs("\nerror: \(error)\n", stderr)
        await log.append(.message(
            id: ULID.generate(), ts: ISOTime.now(),
            role: .assistant, agent: agent, text: accumulated,
            usage: EntryUsage(input: usageIn, output: usageOut, cacheRead: 0),
            stopReason: "error"))
        await log.close()
        exit(1)
    }
}

// MARK: - Entry point (top-level — this file is `main.swift`)

let args = CommandLine.arguments

// --tool-test <name> <json-args> — step 5 verification harness. Handled
// before any session / TUI setup so it stays a pure tool invocation.
if let idx = args.firstIndex(of: "--tool-test") {
    guard idx + 2 < args.count else {
        fputs("usage: --tool-test <name> '<json-args>'\n", stderr)
        exit(2)
    }
    let toolName = args[idx + 1]
    let jsonArgs = args[idx + 2]
    runToolTest(name: toolName, jsonArgs: jsonArgs)
    // runToolTest calls exit() directly.
}

if let prompt = valueForFlag(args, "--debug-prompt") {
    await runDebugPrompt(prompt)
    exit(0)
}

if let prompt = valueForFlag(args, "--stream-prompt") {
    await runStreamPrompt(prompt)
    exit(0)
}

if let prompt = valueForFlag(args, "--agent-prompt") {
    await runAgentPrompt(prompt)
    exit(0)
}

let terminal = Terminal()

if args.contains("--smoke") {
    let data = FileHandle.standardInput.availableData
    let text = String(data: data, encoding: .utf8) ?? ""
    await terminal.smoke(input: text)
    exit(0)
}

if args.contains("--no-tui") {
    print("[coder] tinyagent-swift · claude-opus-4-5 · step 4 session log")
    exit(0)
}

// MARK: - Session setup (step 4)
//
// Open/create the JSONL session log before the TUI starts so any startup
// failure still leaves the terminal in a sane state. Resume path replays
// prior messages into scrollback, then opens the same file for continued
// append.

let pwdForSession = FileManager.default.currentDirectoryPath
let defaultAgent = "coder"
let defaultModel = "claude-opus-4-5"

var resumedReplay: [(role: Role, text: String)] = []
var sessionId: String
var sessionMeta: SessionMeta

if let rawResume = valueForFlag(args, "--resume") {
    let resolved: String?
    if rawResume.isEmpty || rawResume == "last" {
        resolved = SessionPaths.findLastSessionId()
        if resolved == nil {
            fputs("error: --resume last: no sessions found in \(SessionPaths.sessionsDir())\n", stderr)
            exit(1)
        }
    } else {
        resolved = rawResume
    }
    let rid = resolved!
    let jsonlPath = SessionPaths.jsonlPath(rid)
    guard FileManager.default.fileExists(atPath: jsonlPath) else {
        fputs("error: --resume: session file not found: \(jsonlPath)\n", stderr)
        exit(1)
    }

    sessionId = rid
    let entries = readSessionEntries(path: jsonlPath)

    // Rebuild meta. Prefer sibling .meta.json for token totals; fall back to
    // defaults if it's missing or unparseable.
    let metaPath = SessionPaths.metaPath(rid)
    let nowIso = ISOTime.now()
    var restored = SessionMeta(
        id: rid, createdAt: nowIso, updatedAt: nowIso,
        pwd: pwdForSession, gitBranch: gitCurrentBranch(pwd: pwdForSession),
        lastAgent: defaultAgent, lastModel: defaultModel,
        entryCount: entries.count, tokensIn: 0, tokensOut: 0, cacheRead: 0)

    if let data = try? Data(contentsOf: URL(fileURLWithPath: metaPath)),
       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
        restored.createdAt = (obj["created_at"] as? String) ?? restored.createdAt
        restored.lastAgent = (obj["last_agent"] as? String) ?? restored.lastAgent
        restored.lastModel = (obj["last_model"] as? String) ?? restored.lastModel
        if let tokens = obj["tokens"] as? [String: Any] {
            restored.tokensIn = (tokens["in"] as? Int) ?? 0
            restored.tokensOut = (tokens["out"] as? Int) ?? 0
            restored.cacheRead = (tokens["cache_read"] as? Int) ?? 0
        }
    }
    sessionMeta = restored

    for obj in entries {
        guard let t = obj["type"] as? String, t == "message" else { continue }
        guard let roleStr = obj["role"] as? String,
              let role = Role(rawValue: roleStr) else { continue }
        resumedReplay.append((role, messageText(from: obj)))
    }
} else {
    sessionId = ULID.generate()
    let nowIso = ISOTime.now()
    sessionMeta = SessionMeta(
        id: sessionId, createdAt: nowIso, updatedAt: nowIso,
        pwd: pwdForSession, gitBranch: gitCurrentBranch(pwd: pwdForSession),
        lastAgent: defaultAgent, lastModel: defaultModel,
        entryCount: 0, tokensIn: 0, tokensOut: 0, cacheRead: 0)
}

let sessionLog: SessionLog
do {
    sessionLog = try SessionLog.open(id: sessionId, meta: sessionMeta)
} catch {
    fputs("error: failed to open session log: \(error)\n", stderr)
    exit(1)
}

// Fresh session → emit session_start. Resume → no new session_start.
if valueForFlag(args, "--resume") == nil {
    await sessionLog.append(.sessionStart(
        id: ULID.generate(), ts: ISOTime.now(),
        cwd: pwdForSession, agent: defaultAgent, model: defaultModel))
}

signal(SIGTERM) { _ in
    let s = "\u{1B}[?25h\n"
    _ = s.withCString { Darwin.write(STDOUT_FILENO, $0, strlen($0)) }
    _exit(143)
}

installSigwinch()

do {
    try await terminal.enterRawMode()
} catch {
    fputs("tinyagent-swift: failed to enter raw mode: \(error)\n", stderr)
    exit(1)
}
await terminal.start()

// Replay prior messages into scrollback after the footer is drawn.
for entry in resumedReplay {
    switch entry.role {
    case .user:
        await terminal.replayLine("> \(entry.text)")
    case .assistant:
        await terminal.replayLine("[\(defaultAgent)] \(entry.text)")
    case .system:
        continue
    }
}
if !resumedReplay.isEmpty {
    await terminal.replayLine("--- resumed session \(sessionId) ---")
}

let (stream, continuation) = AsyncStream<Event>.makeStream()

let stdinTask = Task.detached {
    while !Task.isCancelled {
        guard let byte = readByte() else {
            continuation.yield(.exit(0))
            continuation.finish()
            return
        }
        if let event = await terminal.ingest(byte) {
            continuation.yield(event)
            if case .exit = event {
                continuation.finish()
                return
            }
        }
    }
}

let winchTask = Task.detached {
    var byte: UInt8 = 0
    while !Task.isCancelled {
        let n = read(winchPipe.read, &byte, 1)
        if n <= 0 { return }
        await terminal.handleResize()
        continuation.yield(.resize)
    }
}

// Current in-flight streaming task, if any. Held so Esc can cancel it.
// Actor-isolated holder — accessed only from the main-thread loop below.
actor StreamHolder {
    var task: Task<Void, Never>?
    func set(_ t: Task<Void, Never>?) { task = t }
    func cancel() {
        task?.cancel()
        task = nil
    }
    func get() -> Task<Void, Never>? { task }
}
let streamHolder = StreamHolder()

var exitCode: Int32 = 0
for await event in stream {
    switch event {
    case .submit(let text):
        // Start a streaming call. Capture the task so Esc can cancel it.
        await streamHolder.cancel()  // no overlap — defensive

        // Log the user turn before any provider work begins — if the HTTP
        // call fails or the user cancels, the transcript still records what
        // was asked.
        await sessionLog.append(.message(
            id: ULID.generate(), ts: ISOTime.now(),
            role: .user, agent: defaultAgent, text: text,
            usage: nil, stopReason: nil))

        let client: AnthropicClient
        do {
            client = try AnthropicClient()
        } catch {
            await terminal.appendChunk("error: \(error)\n")
            continue
        }

        let t = Task {
            await terminal.beginStream()
            var usageIn = 0
            var usageOut = 0
            var accumulated = ""
            var stopReason = "end_turn"
            var cancelled = false
            do {
                for try await delta in client.streamPrompt(text) {
                    if Task.isCancelled {
                        cancelled = true
                        break
                    }
                    switch delta {
                    case .text(let chunk):
                        accumulated += chunk
                        await terminal.appendChunk(chunk)
                    case .thinking:
                        break
                    case .toolUseStart, .toolUseDelta, .toolUseStop:
                        break  // TUI stream-prompt path doesn't send tools
                    case .usage(let i, let o):
                        if i > 0 { usageIn = i }
                        if o > 0 { usageOut = o }
                    case .stop(let reason):
                        stopReason = reason
                    }
                }
            } catch is CancellationError {
                cancelled = true
            } catch {
                await terminal.appendChunk("\n[error: \(error)]\n")
                stopReason = "error"
            }
            await terminal.endStream(usageIn: usageIn, usageOut: usageOut, cancelled: cancelled)

            await sessionLog.append(.message(
                id: ULID.generate(), ts: ISOTime.now(),
                role: .assistant, agent: defaultAgent, text: accumulated,
                usage: EntryUsage(input: usageIn, output: usageOut, cacheRead: 0),
                stopReason: cancelled ? "cancelled" : stopReason))
        }
        await streamHolder.set(t)

    case .cancel:
        // Esc. Kill the active stream if there is one; otherwise no-op.
        await streamHolder.cancel()

    case .resize:
        break

    case .exit(let code):
        exitCode = code
        await streamHolder.cancel()
        continuation.finish()
    }
}

stdinTask.cancel()
winchTask.cancel()
// Wait for any still-pending assistant-message append triggered by a cancel
// that raced with Ctrl-D. In practice `stream.finish()` is only called once
// the in-flight task has settled, so this is just defensive.
if let t = await streamHolder.get() { _ = await t.value }
await sessionLog.close()
await terminal.stop()
exit(exitCode)
