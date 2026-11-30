// Tools: the seven-tool catalog as one `ToolKind` enum (schema, transcript
// argument summary, per-agent toolsets), and the file/process tools
// (`read`, `write`, `bash`, `grep`). `read_history` lives in History.swift,
// `task_*` in Tasks.swift; `delegate` is run by the agent loop itself
// (Agent.swift), since it needs the loop.

import Darwin
import Foundation

/// SPEC §Architectural contracts. `summary` is the transcript's result
/// summary (`exit=0 · 3 lines`, `2 bytes`, …); it is never logged.
struct ToolResult: Sendable {
    var content: String
    var isError: Bool
    var truncated: Bool
    var originalBytes: Int
    var summary: String? = nil

    static let cancelledContent = "[cancelled by user]"
    static let cancelled = ToolResult.error(cancelledContent)

    /// `--tool-test` output, keys in SPEC order.
    func jsonLine() -> String {
        "{\"content\":\(jsonQuote(content)),\"is_error\":\(isError),\"truncated\":\(truncated),\"original_bytes\":\(originalBytes)}"
    }

    static func error(_ message: String) -> ToolResult {
        ToolResult(content: message, isError: true, truncated: false, originalBytes: 0)
    }

    static func ok(_ content: String, summary: String? = nil) -> ToolResult {
        ToolResult(content: content, isError: false, truncated: false,
                   originalBytes: content.utf8.count, summary: summary)
    }

    /// The `    → <summary>` part of the transcript.
    var transcriptSummary: String {
        if content == Self.cancelledContent { return "cancelled" }
        if let summary { return summary }
        if isError {
            let first = content.split(separator: "\n", omittingEmptySubsequences: true).first.map(String.init) ?? ""
            return "error: " + truncateDisplay(first, 80)
        }
        return "ok"
    }
}

/// Collapse newlines to spaces; longer than `max` characters → the first
/// `max - 1` plus `…`, so the result is never longer than `max`.
func truncateDisplay(_ s: String, _ max: Int) -> String {
    let flat = s.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: " ")
    return flat.count > max ? String(flat.prefix(max - 1)) + "…" : flat
}

/// The delegate brief in the transcript: its first 60 characters (+ `…`).
func briefDisplay(_ brief: String) -> String { truncateDisplay(brief, 61) }

// MARK: - Schemas

struct ToolProperty: Encodable, Sendable {
    struct Items: Encodable, Sendable { let type: String }

    let type: String
    let description: String?
    let items: Items?
    let enumValues: [String]?

    enum CodingKeys: String, CodingKey {
        case type, description, items
        case enumValues = "enum"
    }

    static func string(_ description: String, oneOf values: [String]? = nil) -> ToolProperty {
        ToolProperty(type: "string", description: description, items: nil, enumValues: values)
    }
    static func integer(_ description: String) -> ToolProperty {
        ToolProperty(type: "integer", description: description, items: nil, enumValues: nil)
    }
    static func boolean(_ description: String) -> ToolProperty {
        ToolProperty(type: "boolean", description: description, items: nil, enumValues: nil)
    }
    static func strings(_ description: String) -> ToolProperty {
        ToolProperty(type: "array", description: description, items: Items(type: "string"), enumValues: nil)
    }
}

struct ToolInputSchema: Encodable, Sendable {
    var type = "object"
    let properties: [String: ToolProperty]
    let required: [String]
}

struct ToolSchema: Encodable, Sendable {
    let name: String
    let description: String
    let input_schema: ToolInputSchema
}

// MARK: - Catalog

enum ToolKind: String, CaseIterable, Sendable {
    case bash, grep, read, write
    case readHistory = "read_history"
    case taskCreate = "task_create"
    case taskUpdate = "task_update"
    case taskList = "task_list"
    case taskGetActive = "task_get_active"
    case delegate

    static let taskTools: [ToolKind] = [.taskCreate, .taskUpdate, .taskList, .taskGetActive]

    var schema: ToolSchema {
        ToolSchema(name: rawValue, description: description, input_schema: inputSchema)
    }

    var description: String {
        switch self {
        case .bash:
            "Run a shell command with bash -c (stdin is /dev/null). stdout+stderr are merged. Output truncated at 100KB / 2000 lines. The process group is killed on timeout."
        case .grep:
            "Search files for a regex. Uses ripgrep (respects .gitignore); falls back to grep -rn if rg is missing."
        case .read:
            "Read a UTF-8 text file. Optional line-based offset/limit. Binary files are rejected."
        case .write:
            "Write a UTF-8 string to a file. Creates parent directories. Overwrites freely. Returns bytes_written."
        case .readHistory:
            "Read older entries of this session's log by index: rendered ~200-char summaries, filterable by type/role/text, or one full entry with expand_index."
        case .taskCreate:
            "Create the session's task list (archives any previous list). Items start as pending, with ids t1, t2, …"
        case .taskUpdate:
            "Update one task item by id: set status (pending | in_progress | done | skipped) and/or replace its text."
        case .taskList:
            "Show the active task list as markdown."
        case .taskGetActive:
            "Return the active task list as raw JSON."
        case .delegate:
            "Run a sub-agent (explorer or planner) on a brief and return its final text. Serial; the sub-agent sees only the brief and its own earlier work in this session. You cannot delegate to yourself."
        }
    }

    private var inputSchema: ToolInputSchema {
        switch self {
        case .bash:
            ToolInputSchema(properties: [
                "command": .string("Shell command to execute."),
                "timeout_s": .integer("Timeout in seconds (default 120)."),
            ], required: ["command"])
        case .grep:
            ToolInputSchema(properties: [
                "pattern": .string("Regex pattern to search for."),
                "path": .string("File or directory to search (default: current directory)."),
                "glob": .string("Glob filter (rg only)."),
                "case_insensitive": .boolean("Case-insensitive match (default false)."),
            ], required: ["pattern"])
        case .read:
            ToolInputSchema(properties: [
                "path": .string("Path to the file to read."),
                "offset": .integer("0-indexed line offset."),
                "limit": .integer("Maximum lines to return (default 2000)."),
            ], required: ["path"])
        case .write:
            ToolInputSchema(properties: [
                "path": .string("Path to the file to write."),
                "content": .string("UTF-8 content to write."),
            ], required: ["path", "content"])
        case .readHistory:
            ToolInputSchema(properties: [
                "offset": .integer("First entry index to consider (default 0)."),
                "limit": .integer("Maximum entries to return (default 20)."),
                "types": .strings("Only these entry types (session_start, message, tool_use, tool_result, delegate_start, delegate_end)."),
                "role": .string("Only messages with this role (user | assistant)."),
                "query": .string("Case-insensitive substring the entry must contain."),
                "expand_index": .integer("Return this one entry in full instead of summaries."),
            ], required: [])
        case .taskCreate:
            ToolInputSchema(properties: [
                "title": .string("Title of the task list."),
                "items": .strings("Task texts, in order; each one concrete and verifiable."),
            ], required: ["title", "items"])
        case .taskUpdate:
            ToolInputSchema(properties: [
                "id": .string("Task item id, e.g. t2."),
                "status": .string("New status.", oneOf: TaskStatus.allCases.map(\.rawValue)),
                "text": .string("Replacement text."),
            ], required: ["id"])
        case .taskList, .taskGetActive:
            ToolInputSchema(properties: [:], required: [])
        case .delegate:
            ToolInputSchema(properties: [
                "agent": .string("Sub-agent to run.", oneOf: ["explorer", "planner"]),
                "brief": .string("Self-contained task description for the sub-agent."),
            ], required: ["agent", "brief"])
        }
    }

    /// The `⊙ <tool>(<arg summary>)` part of the transcript (before truncation).
    func argSummary(_ input: [String: Any]) -> String {
        func s(_ key: String) -> String { input[key] as? String ?? "" }
        switch self {
        case .bash: return s("command")
        case .read, .write: return s("path")
        case .grep:
            let path = s("path")
            return path.isEmpty ? s("pattern") : "\(s("pattern")) in \(path)"
        case .readHistory:
            if let i = input["expand_index"] as? Int { return "expand \(i)" }
            return "\(input["offset"] as? Int ?? 0)+\(input["limit"] as? Int ?? 20)"
        case .taskCreate: return s("title")
        case .taskUpdate:
            return "\(s("id")) \(input["status"] as? String ?? "text")"
        case .taskList, .taskGetActive: return ""
        case .delegate: return "\(s("agent")), \"\(briefDisplay(s("brief")))\""
        }
    }
}

extension AgentKind {
    /// SPEC §Agents. Behaviour differences beyond this are prompt-only.
    var tools: [ToolKind] {
        switch self {
        case .explorer: [.bash, .grep, .read, .readHistory]
        case .planner: [.grep, .read, .readHistory] + ToolKind.taskTools + [.delegate]
        case .coder: [.bash, .grep, .read, .write, .readHistory] + ToolKind.taskTools + [.delegate]
        }
    }

    /// `{{tools}}` in the prompt template.
    var toolsMarkdown: String {
        tools.map { "- `\($0.rawValue)` — \($0.description)" }.joined(separator: "\n")
    }
}

// MARK: - Truncation (100 KB / 2000 lines, whichever hits first)

func truncateOutput(_ s: String) -> (String, Bool) {
    var working = s
    var truncated = false
    if working.utf8.count > 100 * 1024 {
        working = String(decoding: Array(working.utf8.prefix(100 * 1024)), as: UTF8.self)
        truncated = true
    }
    let lines = working.split(separator: "\n", omittingEmptySubsequences: false)
    if lines.count > 2000 {
        working = lines.prefix(2000).joined(separator: "\n")
        truncated = true
    }
    return (working, truncated)
}

/// Lines in `s`, counting a final line without `\n`.
func lineCount(_ s: String) -> Int {
    guard !s.isEmpty else { return 0 }
    let newlines = s.utf8.reduce(0) { $1 == 0x0A ? $0 + 1 : $0 }
    return s.hasSuffix("\n") ? newlines : newlines + 1
}

// MARK: - read

func runReadTool(path: String, offset: Int = 0, limit: Int = 2000) -> ToolResult {
    guard FileManager.default.fileExists(atPath: path) else {
        return .error("read: file not found: \(path)")
    }
    guard let data = FileManager.default.contents(atPath: path) else {
        return .error("read: failed to open: \(path)")
    }
    guard !data.contains(0), let text = String(data: data, encoding: .utf8) else {
        return ToolResult(content: "read: binary file rejected: \(path) (\(data.count) bytes)",
                          isError: true, truncated: false, originalBytes: data.count)
    }
    let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
    let start = min(max(0, offset), lines.count)
    let end = min(lines.count, start + max(0, limit))
    let slice = lines[start..<end]
    let content = slice.joined(separator: "\n")
    return ToolResult(content: content, isError: false,
                      truncated: slice.count < lines.count, originalBytes: data.count,
                      summary: "\(lineCount(content)) lines")
}

// MARK: - write

func runWriteTool(path: String, content: String) -> ToolResult {
    let url = URL(fileURLWithPath: path)
    let data = Data(content.utf8)
    do {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    } catch {
        return .error("write: \(error.localizedDescription)")
    }
    return ToolResult(content: "{\"bytes_written\":\(data.count)}", isError: false,
                      truncated: false, originalBytes: data.count, summary: "\(data.count) bytes")
}

// MARK: - bash
//
// `posix_spawn` of `/bin/bash -c <command>` with:
//   - POSIX_SPAWN_SETPGROUP (pgroup 0): the child leads its own process group,
//     so `kill(-pid, …)` reaches everything it forks;
//   - stdin opened on /dev/null, stdout+stderr dup'd onto one pipe (merged, so
//     a single reader can never deadlock on the other stream);
//   - POSIX_SPAWN_CLOEXEC_DEFAULT: no other agent fd (session log, sockets)
//     leaks into the command;
//   - SETSIGDEF: the REPL ignores SIGINT, and ignored signals survive exec.
// One poll loop drains the pipe, reaps the child, and enforces the timeout:
// SIGTERM to the group, SIGKILL to the group 2 s later. Cancellation comes
// from the calling task (`Task.isCancelled`, set by the SIGINT handler) or,
// for `--tool-test`, from `ActiveCommand`.

/// The `--tool-test` bash call in flight, so its SIGINT handler can kill it.
final class ActiveCommand: @unchecked Sendable {
    static let shared = ActiveCommand()
    private let lock = NSLock()
    private var running = false
    private var cancelRequested = false

    func begin() { lock.withLock { running = true; cancelRequested = false } }
    func end() { lock.withLock { running = false } }
    var isCancelled: Bool { lock.withLock { cancelRequested } }

    /// True when a command was running and is now flagged for cancellation.
    func cancel() -> Bool {
        lock.withLock {
            guard running else { return false }
            cancelRequested = true
            return true
        }
    }
}

private func spawnBash(_ command: String, stdoutFD: Int32) -> pid_t? {
    var actions: posix_spawn_file_actions_t?
    var attr: posix_spawnattr_t?
    posix_spawn_file_actions_init(&actions)
    posix_spawnattr_init(&attr)
    defer {
        posix_spawn_file_actions_destroy(&actions)
        posix_spawnattr_destroy(&attr)
    }
    posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
    posix_spawn_file_actions_adddup2(&actions, stdoutFD, STDOUT_FILENO)
    posix_spawn_file_actions_adddup2(&actions, stdoutFD, STDERR_FILENO)

    var defaults = sigset_t()
    sigemptyset(&defaults)
    for sig in [SIGINT, SIGQUIT, SIGTERM, SIGHUP, SIGPIPE] { sigaddset(&defaults, sig) }
    var noMask = sigset_t()
    sigemptyset(&noMask)
    posix_spawnattr_setsigdefault(&attr, &defaults)
    posix_spawnattr_setsigmask(&attr, &noMask)
    posix_spawnattr_setpgroup(&attr, 0)
    posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF
                                          | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT))

    let argv: [UnsafeMutablePointer<CChar>?] = [String](["/bin/bash", "-c", command]).map { strdup($0) } + [nil]
    defer { argv.forEach { free($0) } }
    var pid: pid_t = 0
    guard posix_spawn(&pid, "/bin/bash", &actions, &attr, argv, environ) == 0 else { return nil }
    return pid
}

func runBashTool(command: String, timeoutSec: Int = 120,
                 onOutput: ((String) -> Void)? = nil) -> ToolResult {
    var fds: [Int32] = [0, 0]
    guard pipe(&fds) == 0 else { return .error("bash: pipe failed: \(String(cString: strerror(errno)))") }
    let (readFD, writeFD) = (fds[0], fds[1])
    guard let pid = spawnBash(command, stdoutFD: writeFD) else {
        let message = String(cString: strerror(errno))
        close(readFD); close(writeFD)
        return .error("bash: failed to launch /bin/bash: \(message)")
    }
    close(writeFD)
    defer { close(readFD) }

    ActiveCommand.shared.begin()
    defer { ActiveCommand.shared.end() }

    enum Ending { case running, timedOut, cancelled }
    var ending = Ending.running
    var termSentAt: Date?
    var output = Data()
    var buffer = [UInt8](repeating: 0, count: 65536)
    var pipeOpen = true
    var reaped = false
    var waitStatus: Int32 = 0
    let timeout = max(1, timeoutSec)
    let deadline = Date().addingTimeInterval(TimeInterval(timeout))

    func groupAlive() -> Bool { kill(-pid, 0) == 0 || errno == EPERM }

    while true {
        // Drain whatever is readable (100 ms tick doubles as the timer).
        var pfd = pollfd(fd: pipeOpen ? readFD : -1, events: Int16(POLLIN), revents: 0)
        if poll(&pfd, 1, reaped ? 0 : 100) > 0, pipeOpen {
            let n = read(readFD, &buffer, buffer.count)
            if n > 0 {
                let chunk = Data(buffer[0..<n])
                output.append(chunk)
                onOutput?(String(decoding: chunk, as: UTF8.self))
                if ending == .running, !(Task.isCancelled || ActiveCommand.shared.isCancelled),
                   Date() < deadline { continue }
            }
            if n == 0 { pipeOpen = false }
        }
        if !reaped, waitpid(pid, &waitStatus, WNOHANG) == pid {
            reaped = true
            continue  // one more non-blocking drain before deciding
        }

        if ending == .running {
            // Normal end: the shell exited and nothing more is buffered. A
            // background job may still hold the pipe; don't wait on it.
            if reaped { break }
            if Task.isCancelled || ActiveCommand.shared.isCancelled { ending = .cancelled }
            else if Date() >= deadline { ending = .timedOut }
            if ending != .running {
                kill(-pid, SIGTERM)
                termSentAt = Date()
            }
        } else if let sent = termSentAt {
            if reaped && !groupAlive() { break }
            if Date().timeIntervalSince(sent) >= 2 {
                kill(-pid, SIGKILL)
                if !reaped { waitpid(pid, &waitStatus, 0); reaped = true }
                break
            }
        }
    }

    if ending == .cancelled { return .cancelled }
    let text = String(decoding: output, as: UTF8.self)
    let lines = lineCount(text)
    let (capped, truncated) = truncateOutput(text)
    var body = capped
    if !body.isEmpty && !body.hasSuffix("\n") { body += "\n" }
    let signal = waitStatus & 0x7F
    let code = signal == 0 ? (waitStatus >> 8) & 0xFF : 128 + signal
    let summary: String
    switch ending {
    case .timedOut:
        summary = "killed after \(timeout)s timeout"
        body += summary
    default:
        summary = "exit=\(code) · \(lines) lines"
        body += "exit=\(code)"
    }
    // A non-zero exit is not an error (SPEC §Tool semantics); only a timeout is.
    return ToolResult(content: body, isError: ending == .timedOut,
                      truncated: truncated, originalBytes: output.count, summary: summary)
}

// MARK: - grep

func whichBinary(_ cmd: String) -> String? {
    let dirs = (env("PATH") ?? "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin").split(separator: ":")
    return dirs.map { "\($0)/\(cmd)" }.first { FileManager.default.isExecutableFile(atPath: $0) }
}

func runGrepTool(pattern: String, path: String? = nil, glob: String? = nil,
                 caseInsensitive: Bool = false) -> ToolResult {
    let process = Process()
    var args: [String]
    if let rg = whichBinary("rg") {
        process.executableURL = URL(fileURLWithPath: rg)
        args = ["--color=never", "--no-heading", "-n"]
        if caseInsensitive { args.append("--ignore-case") }
        if let glob { args += ["--glob", glob] }
    } else {
        process.executableURL = URL(fileURLWithPath: "/usr/bin/grep")
        args = ["-rn"]
        if caseInsensitive { args.append("-i") }
    }
    // Always pass a path: with stdin not a TTY, rg would search stdin instead.
    process.arguments = args + ["--", pattern, path ?? "."]

    let out = Pipe(), err = Pipe()
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = out
    process.standardError = err
    do { try process.run() } catch {
        return .error("grep: failed to launch: \(error.localizedDescription)")
    }
    // Drain both pipes concurrently; reading one to EOF first can deadlock.
    nonisolated(unsafe) var errData = Data()
    let errDone = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
        errData = err.fileHandleForReading.readDataToEndOfFile()
        errDone.signal()
    }
    let outData = out.fileHandleForReading.readDataToEndOfFile()
    errDone.wait()
    process.waitUntilExit()

    // 0 = matches, 1 = none, >1 = error (rg and grep agree).
    let code = process.terminationStatus
    let matches = String(decoding: outData, as: UTF8.self)
    var content = matches
    if code > 1 { content += String(decoding: errData, as: UTF8.self) }
    let (capped, truncated) = truncateOutput(content)
    let count = lineCount(matches)
    return ToolResult(content: capped.isEmpty ? "no matches" : capped, isError: code > 1, truncated: truncated,
                      originalBytes: outData.count + errData.count,
                      summary: count == 0 ? "no matches" : "\(count) matches")
}

// MARK: - Dispatch

/// What a tool may need beyond its input: the session it runs in (for
/// `read_history` / `task_*`) and a sink for `bash`'s streamed output.
struct ToolContext {
    var session: (id: String, path: String)?
    var onOutput: ((String) -> Void)?
}

/// Typed argument access with uniform error messages.
struct ToolInput {
    let tool: ToolKind
    let raw: [String: Any]

    struct Missing: Error { let message: String }

    func string(_ key: String) throws(Missing) -> String {
        guard let v = raw[key] as? String else { throw Missing(message: "\(tool.rawValue): missing '\(key)' (string)") }
        return v
    }
    func optionalString(_ key: String) -> String? { raw[key] as? String }
    func int(_ key: String) -> Int? { raw[key] as? Int }
    func bool(_ key: String) -> Bool? { raw[key] as? Bool }
    func strings(_ key: String) -> [String]? { raw[key] as? [String] }
}

/// Run every tool except `delegate` (the agent loop owns that one).
func runTool(_ tool: ToolKind, input raw: [String: Any], context: ToolContext) -> ToolResult {
    let input = ToolInput(tool: tool, raw: raw)
    do {
        switch tool {
        case .read:
            return runReadTool(path: try input.string("path"),
                               offset: input.int("offset") ?? 0,
                               limit: input.int("limit") ?? 2000)
        case .write:
            return runWriteTool(path: try input.string("path"), content: try input.string("content"))
        case .bash:
            return runBashTool(command: try input.string("command"),
                               timeoutSec: input.int("timeout_s") ?? 120,
                               onOutput: context.onOutput)
        case .grep:
            return runGrepTool(pattern: try input.string("pattern"),
                               path: input.optionalString("path"),
                               glob: input.optionalString("glob"),
                               caseInsensitive: input.bool("case_insensitive") ?? false)
        case .readHistory:
            guard let session = context.session else { return .error("read_history: no session") }
            return runReadHistory(path: session.path, input: input)
        case .taskCreate, .taskUpdate, .taskList, .taskGetActive:
            guard let session = context.session else { return .error("\(tool.rawValue): no session") }
            return TaskStore(sessionId: session.id).run(tool, input: input)
        case .delegate:
            return .error("delegate: only available inside an agent loop")
        }
    } catch {
        return .error("bad args: \(error.message)")
    }
}
