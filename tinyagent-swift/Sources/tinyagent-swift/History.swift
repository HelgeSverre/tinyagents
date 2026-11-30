// Safe buffer + `read_history` (SPEC §Safe buffer). No compaction: the
// request carries the newest entries that fit 30% of the context window, and
// a manifest line tells the model which older indices `read_history` can
// fetch. Indices are JSONL line numbers, stable for the life of the session.

import Foundation

/// One JSONL line: its index, raw text (for the token estimate and
/// `expand_index`) and parsed object (nil if the line is corrupt).
struct LogLine {
    let index: Int
    let raw: Substring
    let object: [String: Any]?

    var type: String? { object?["type"] as? String }
    var agent: String? { object?["agent"] as? String }

    /// `ceil(utf8 bytes / 4)` — no tokenizer dependency.
    var tokenEstimate: Int { (raw.utf8.count + 3) / 4 }
}

func readLogLines(path: String) -> [LogLine] {
    guard let contents = try? String(contentsOfFile: path, encoding: .utf8) else { return [] }
    return contents.split(separator: "\n").enumerated().map { i, raw in
        LogLine(index: i, raw: raw,
                object: try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
    }
}

/// `TINYAGENT_SAFE_BUFFER_RATIO` (track extension; default 0.3).
func safeBufferRatio() throws(UsageError) -> Double {
    guard let raw = env("TINYAGENT_SAFE_BUFFER_RATIO") else { return 0.3 }
    guard let r = Double(raw), r > 0, r <= 1 else {
        throw .message("TINYAGENT_SAFE_BUFFER_RATIO=\(raw): expected a number in (0, 1]")
    }
    return r
}

struct SafeBuffer {
    /// Log entries from here on are eligible for the request.
    let start: Int
    /// Entries of the agent that fell out of the buffer.
    let dropped: Int
    let total: Int

    /// Walk the agent's entries newest-first, adding them while the running
    /// estimate stays within `budget`; stop at the first one that doesn't fit.
    /// The current turn (from the agent's newest user message) is always
    /// kept, even over budget: sending no prompt at all would be worse.
    init(lines: [LogLine], agent: AgentKind, budget: Int) {
        // Only what goes into this agent's request: its own tagged entries,
        // minus standalone `tool_use` lines (the request builder skips them).
        let mine = lines.filter { $0.agent == agent.rawValue && $0.type != "tool_use" }
        var used = 0
        var start = lines.count
        for line in mine.reversed() {
            used += line.tokenEstimate
            if used > budget { break }
            start = line.index
        }
        if let turn = mine.last(where: { $0.type == "message" && $0.object?["role"] as? String == "user" }) {
            start = min(start, turn.index)
        }
        self.start = start
        self.dropped = mine.prefix { $0.index < start }.count
        self.total = lines.count
    }

    /// The entries to rebuild from, starting at a user turn (rule 0).
    func window(_ lines: [LogLine], agent: AgentKind) -> [[String: Any]] {
        let slice = lines.dropFirst(start)
        let firstUser = slice.firstIndex {
            $0.type == "message" && $0.agent == agent.rawValue && $0.object?["role"] as? String == "user"
        } ?? slice.endIndex
        return slice[firstUser...].compactMap(\.object)
    }

    /// SPEC §Safe buffer: one line, exact wording.
    var manifest: String {
        let n = total - 1
        if dropped == 0 || start == 0 { return "History: entries 0..\(n) are all in context." }
        return "History: entries 0..\(start - 1) are not in context; call read_history to fetch them. Entries \(start)..\(n) follow."
    }
}

// MARK: - read_history

/// `<ts> <type> <agent/role/name>: <body>`, untruncated: what `query`
/// matches against; the returned line cuts the body to 200 chars.
private func render(_ obj: [String: Any]) -> (head: String, body: String) {
    func s(_ key: String) -> String { obj[key] as? String ?? "" }
    func compactJSON(_ v: Any?) -> String {
        guard let v, JSONSerialization.isValidJSONObject(v),
              let d = try? JSONSerialization.data(withJSONObject: v, options: [.withoutEscapingSlashes, .sortedKeys])
        else { return "{}" }
        return String(decoding: d, as: UTF8.self)
    }
    let type = s("type")
    let meta: String
    let body: String
    switch type {
    case "session_start":
        meta = s("agent")
        body = "model=\(s("model")) cwd=\(s("cwd"))"
    case "message":
        meta = "\(s("agent"))/\(s("role"))"
        let blocks = obj["content"] as? [[String: Any]] ?? []
        let calls = blocks.compactMap { $0["type"] as? String == "tool_use" ? $0["name"] as? String : nil }
        var text = messageText(from: obj)
        if !calls.isEmpty { text += (text.isEmpty ? "" : " ") + "[calls: \(calls.joined(separator: ", "))]" }
        body = text
    case "tool_use":
        meta = "\(s("agent"))/\(s("name"))"
        body = compactJSON(obj["input"])
    case "tool_result":
        meta = s("agent")
        body = (obj["is_error"] as? Bool == true ? "[error] " : "") + s("content")
    case "delegate_start":
        meta = "\(s("from"))→\(s("to"))"
        body = s("brief")
    case "delegate_end":
        meta = "\(s("to"))→\(s("from"))"
        body = s("summary")
    default:
        meta = ""
        body = ""
    }
    return ("\(s("ts")) \(type) \(meta)", body)
}

func runReadHistory(path: String, input: ToolInput) -> ToolResult {
    let lines = readLogLines(path: path)
    if let i = input.int("expand_index") {
        guard lines.indices.contains(i) else {
            return .error("read_history: expand_index \(i) out of range (0..\(lines.count - 1))")
        }
        return .ok(String(lines[i].raw), summary: "1 entries")
    }
    let offset = max(0, input.int("offset") ?? 0)
    let limit = max(1, input.int("limit") ?? 20)
    let types = input.strings("types").map(Set.init)
    let role = input.optionalString("role")
    let query = input.optionalString("query")?.lowercased()

    let picked = lines.dropFirst(offset).lazy.compactMap { line -> (Int, String, String)? in
        guard let obj = line.object else { return nil }
        if let types, !types.contains(line.type ?? "") { return nil }
        if let role, obj["role"] as? String != role { return nil }
        let (head, body) = render(obj)
        if let query, !"\(head): \(body)".lowercased().contains(query) { return nil }
        return (line.index, head, body)
    }.prefix(limit)

    var out: [String] = picked.map { "[\($0.0)] \($0.1): \(truncateDisplay($0.2, 200))" }
    let count = out.count
    if out.isEmpty { out.append("(no matching entries)") }
    out.append("(\(lines.count) entries in session, indices 0..\(max(0, lines.count - 1)))")
    return .ok(out.joined(separator: "\n"), summary: "\(count) entries")
}
