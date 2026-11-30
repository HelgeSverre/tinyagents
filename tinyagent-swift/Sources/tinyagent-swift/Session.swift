// Session log: ULIDs, RFC 3339 timestamps, the JSONL entry shapes, and the
// append-only writer. There is no `.meta.json`: static facts live in the
// `session_start` line, everything else is derived by scanning the file.

import Foundation

// MARK: - ULID
//
// Crockford base32: 48-bit millisecond timestamp + 80 random bits = 26 chars,
// lexicographically sortable by time. `UInt64` keeps the timestamp intact.

enum ULID {
    static let alphabet: [Character] = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")

    static func generate(date: Date = Date()) -> String {
        var ms = UInt64(date.timeIntervalSince1970 * 1000.0)
        var time: [Character] = []
        for _ in 0..<10 {
            time.append(alphabet[Int(ms & 0x1F)])
            ms >>= 5
        }
        var rng = SystemRandomNumberGenerator()
        let random = (0..<16).map { _ in alphabet[Int(rng.next(upperBound: UInt8(32)))] }
        return String(time.reversed() + random)
    }
}

// MARK: - RFC 3339 UTC with milliseconds (`2026-11-30T09:04:24.123Z`)

enum ISOTime {
    nonisolated(unsafe) static let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.timeZone = TimeZone(identifier: "UTC")
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    static func now() -> String { formatter.string(from: Date()) }
}

// MARK: - JSON string literal

/// Encode a String as a JSON string literal (RFC 8259 escapes).
func jsonQuote(_ s: String) -> String {
    var out = "\""
    out.reserveCapacity(s.utf8.count + 2)
    for ch in s.unicodeScalars {
        switch ch {
        case "\"": out += "\\\""
        case "\\": out += "\\\\"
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
    return out + "\""
}

// MARK: - Entries
//
// Hand-rolled so the key order matches the SPEC examples. `id` and `ts` are
// stamped by `SessionLog.append`.

enum Role: String, Sendable {
    case user, assistant, system
}

enum Entry {
    case sessionStart(cwd: String, gitBranch: String?, agent: String, model: String)
    case message(role: Role, agent: String, blocks: [ContentBlock], usage: TokenUsage?, stopReason: String?)
    case toolUse(agent: String, callId: String, name: String, inputJson: String)
    case toolResult(agent: String, callId: String, result: ToolResult)
    case delegateStart(from: String, to: String, parentCallId: String, brief: String)
    case delegateEnd(from: String, to: String, parentCallId: String, summary: String)

    func jsonLine(id: String, ts: String) -> String {
        var s = "{"
        func field(_ key: String, _ raw: String) { s += ",\"\(key)\":\(raw)" }
        switch self {
        case let .sessionStart(cwd, gitBranch, agent, model):
            s += "\"type\":\"session_start\""
            field("id", jsonQuote(id)); field("ts", jsonQuote(ts))
            field("cwd", jsonQuote(cwd))
            field("git_branch", gitBranch.map(jsonQuote) ?? "null")
            field("agent", jsonQuote(agent)); field("model", jsonQuote(model))
        case let .message(role, agent, blocks, usage, stopReason):
            s += "\"type\":\"message\""
            field("id", jsonQuote(id)); field("ts", jsonQuote(ts))
            field("role", jsonQuote(role.rawValue)); field("agent", jsonQuote(agent))
            field("content", encodeBlocksAsJsonArray(blocks))
            if let u = usage {
                field("usage", "{\"in\":\(u.input),\"out\":\(u.output),\"cache_read\":\(u.cacheRead)}")
            }
            if let stopReason { field("stop_reason", jsonQuote(stopReason)) }
        case let .toolUse(agent, callId, name, inputJson):
            s += "\"type\":\"tool_use\""
            field("id", jsonQuote(id)); field("ts", jsonQuote(ts))
            field("agent", jsonQuote(agent)); field("call_id", jsonQuote(callId))
            field("name", jsonQuote(name)); field("input", inputJson.isEmpty ? "{}" : inputJson)
        case let .toolResult(agent, callId, r):
            s += "\"type\":\"tool_result\""
            field("id", jsonQuote(id)); field("ts", jsonQuote(ts))
            field("agent", jsonQuote(agent)); field("call_id", jsonQuote(callId))
            field("is_error", r.isError ? "true" : "false")
            field("content", jsonQuote(r.content))
            field("truncated", r.truncated ? "true" : "false")
            field("original_bytes", String(r.originalBytes))
        case let .delegateStart(from, to, parentCallId, brief):
            s += "\"type\":\"delegate_start\""
            field("id", jsonQuote(id)); field("ts", jsonQuote(ts))
            field("from", jsonQuote(from)); field("to", jsonQuote(to))
            field("parent_call_id", jsonQuote(parentCallId)); field("brief", jsonQuote(brief))
        case let .delegateEnd(from, to, parentCallId, summary):
            s += "\"type\":\"delegate_end\""
            field("id", jsonQuote(id)); field("ts", jsonQuote(ts))
            field("from", jsonQuote(from)); field("to", jsonQuote(to))
            field("parent_call_id", jsonQuote(parentCallId)); field("summary", jsonQuote(summary))
        }
        return s + "}"
    }
}

// MARK: - Paths

enum SessionPaths {
    static func homeDir() -> String {
        if let h = env("HOME") { return h }
        return NSHomeDirectory()
    }

    static func sessionsDir() -> String { homeDir() + "/.tinyagent/sessions" }
    static func jsonlPath(_ id: String) -> String { sessionsDir() + "/\(id).jsonl" }

    /// `~/.tinyagent` and `~/.tinyagent/sessions`, both mode 0700 (sessions
    /// hold tool output).
    static func ensureSessionsDir() throws {
        let fm = FileManager.default
        for dir in [homeDir() + "/.tinyagent", sessionsDir()] {
            if !fm.fileExists(atPath: dir) {
                try fm.createDirectory(atPath: dir, withIntermediateDirectories: true,
                                       attributes: [.posixPermissions: 0o700])
            }
        }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: sessionsDir())
    }

    /// The most recently modified `<id>.jsonl`.
    static func findLastSessionId() -> String? {
        let dir = sessionsDir()
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir) else { return nil }
        return names
            .filter { $0.hasSuffix(".jsonl") }
            .compactMap { name -> (String, Date)? in
                guard let m = try? fm.attributesOfItem(atPath: dir + "/" + name)[.modificationDate] as? Date
                else { return nil }
                return (String(name.dropLast(".jsonl".count)), m)
            }
            .max { $0.1 < $1.1 }?.0
    }
}

/// `git branch --show-current` in `pwd`, or nil outside a repo.
func gitCurrentBranch(pwd: String) -> String? {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    task.arguments = ["git", "-C", pwd, "branch", "--show-current"]
    let pipe = Pipe()
    task.standardInput = FileHandle.nullDevice
    task.standardOutput = pipe
    task.standardError = FileHandle.nullDevice
    do { try task.run() } catch { return nil }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    task.waitUntilExit()
    guard task.terminationStatus == 0 else { return nil }
    let s = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    return s.isEmpty ? nil : s
}

// MARK: - Writer

actor SessionLog {
    let id: String
    let path: String
    private let handle: FileHandle

    private init(id: String, path: String, handle: FileHandle) {
        self.id = id
        self.path = path
        self.handle = handle
    }

    /// New session: create `<ulid>.jsonl` (0600) and write `session_start`.
    static func create(cwd: String, agent: String, model: String) async throws -> SessionLog {
        try SessionPaths.ensureSessionsDir()
        let id = ULID.generate()
        let path = SessionPaths.jsonlPath(id)
        guard FileManager.default.createFile(atPath: path, contents: nil,
                                             attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: path])
        }
        let log = SessionLog(id: id, path: path, handle: try FileHandle(forWritingTo: URL(fileURLWithPath: path)))
        await log.append(.sessionStart(cwd: cwd, gitBranch: gitCurrentBranch(pwd: cwd), agent: agent, model: model))
        return log
    }

    /// Existing session: append to the end, no new `session_start`.
    static func open(id: String) throws -> SessionLog {
        let path = SessionPaths.jsonlPath(id)
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        try handle.seekToEnd()
        return SessionLog(id: id, path: path, handle: handle)
    }

    func append(_ entry: Entry) {
        let line = entry.jsonLine(id: ULID.generate(), ts: ISOTime.now()) + "\n"
        do {
            try handle.write(contentsOf: Data(line.utf8))
        } catch {
            FileHandle.standardError.write(Data("session log write failed: \(error)\n".utf8))
        }
    }
}

// MARK: - Reader

func readSessionEntries(path: String) -> [[String: Any]] {
    guard let contents = try? String(contentsOfFile: path, encoding: .utf8) else { return [] }
    return contents.split(separator: "\n").compactMap {
        try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
    }
}

/// Concatenated text blocks of a `message` entry.
func messageText(from obj: [String: Any]) -> String {
    (obj["content"] as? [[String: Any]] ?? [])
        .compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
        .joined()
}

/// Context occupancy for the status line: `in + out` of `agent`'s newest
/// assistant message that carries usage (derived from the log, not stored).
func lastContextTokens(_ entries: [[String: Any]], agent: String) -> Int {
    for obj in entries.reversed() where obj["agent"] as? String == agent {
        if let u = obj["usage"] as? [String: Any] {
            return (u["in"] as? Int ?? 0) + (u["out"] as? Int ?? 0)
        }
    }
    return 0
}
