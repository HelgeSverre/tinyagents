// Tools: read / write / bash / grep. Each is a plain function returning a
// `ToolResult`; `dispatchTool` maps a name + decoded JSON input onto them.

import Darwin
import Foundation

/// SPEC §Architectural contracts.
struct ToolResult: Sendable {
    var content: String
    var isError: Bool
    var truncated: Bool
    var originalBytes: Int

    /// `--tool-test` output, keys in SPEC order.
    func jsonLine() -> String {
        "{\"content\":\(jsonQuote(content)),\"is_error\":\(isError),\"truncated\":\(truncated),\"original_bytes\":\(originalBytes)}"
    }

    static func error(_ message: String) -> ToolResult {
        ToolResult(content: message, isError: true, truncated: false, originalBytes: 0)
    }
}

// MARK: - Schemas

struct ToolProperty: Encodable, Sendable {
    let type: String
    let description: String?
    let `default`: PropertyDefault?

    enum PropertyDefault: Encodable, Sendable {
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

struct ToolInputSchema: Encodable, Sendable {
    let type: String
    let properties: [String: ToolProperty]
    let required: [String]
}

struct ToolSchema: Encodable, Sendable {
    let name: String
    let description: String
    let input_schema: ToolInputSchema
}

enum ToolCatalog {
    static let all: [ToolSchema] = [bash, grep, read, write]

    static let read = ToolSchema(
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

    static let write = ToolSchema(
        name: "write",
        description: "Write a UTF-8 string to a file. Creates parent directories. Overwrites freely. Returns bytes_written.",
        input_schema: ToolInputSchema(
            type: "object",
            properties: [
                "path": ToolProperty(type: "string", description: "Path to the file to write."),
                "content": ToolProperty(type: "string", description: "UTF-8 content to write."),
            ],
            required: ["path", "content"]))

    static let bash = ToolSchema(
        name: "bash",
        description: "Run a shell command with bash -c (stdin is /dev/null). stdout+stderr are merged. Output truncated at 100KB / 2000 lines. The process group is killed on timeout.",
        input_schema: ToolInputSchema(
            type: "object",
            properties: [
                "command": ToolProperty(type: "string", description: "Shell command to execute."),
                "timeout_s": ToolProperty(type: "integer", description: "Timeout in seconds.", default: .int(120)),
            ],
            required: ["command"]))

    static let grep = ToolSchema(
        name: "grep",
        description: "Search files for a pattern. Uses ripgrep (respects .gitignore); falls back to grep -rn if rg is missing.",
        input_schema: ToolInputSchema(
            type: "object",
            properties: [
                "pattern": ToolProperty(type: "string", description: "Regex pattern to search for."),
                "path": ToolProperty(type: "string", description: "File or directory to search. Defaults to the current directory."),
                "glob": ToolProperty(type: "string", description: "Glob filter (rg only)."),
                "case_insensitive": ToolProperty(type: "boolean", description: "Case-insensitive match.", default: .bool(false)),
            ],
            required: ["pattern"]))

    /// `{{tools}}` in the prompt templates.
    static var markdownList: String {
        all.map { "- `\($0.name)` — \($0.description)" }.joined(separator: "\n")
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
    return ToolResult(content: slice.joined(separator: "\n"), isError: false,
                      truncated: slice.count < lines.count, originalBytes: data.count)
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
                      truncated: false, originalBytes: data.count)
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
// SIGTERM to the group, SIGKILL to the group 2 s later.

/// The bash call in flight, so a SIGINT handler can kill its group.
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
    let deadline = Date().addingTimeInterval(TimeInterval(max(1, timeoutSec)))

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
                continue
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
            if ActiveCommand.shared.isCancelled { ending = .cancelled }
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

    let (capped, truncated) = truncateOutput(String(decoding: output, as: UTF8.self))
    var body = capped
    if !body.isEmpty && !body.hasSuffix("\n") { body += "\n" }
    let signal = waitStatus & 0x7F
    let code = signal == 0 ? (waitStatus >> 8) & 0xFF : 128 + signal
    switch ending {
    case .running: body += "exit=\(code)"
    case .timedOut: body += "killed after \(timeoutSec)s timeout"
    case .cancelled: body += "cancelled: process group killed"
    }
    return ToolResult(content: body, isError: ending != .running || code != 0,
                      truncated: truncated, originalBytes: output.count)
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
    var content = String(decoding: outData, as: UTF8.self)
    if code > 1 { content += String(decoding: errData, as: UTF8.self) }
    let (capped, truncated) = truncateOutput(content)
    return ToolResult(content: capped, isError: code > 1, truncated: truncated,
                      originalBytes: outData.count + errData.count)
}

// MARK: - Dispatch

enum ToolDispatchError: Error, CustomStringConvertible {
    case unknownTool(String)
    case badArgs(String)

    var description: String {
        switch self {
        case .unknownTool(let n): "unknown tool: \(n)"
        case .badArgs(let msg): "bad args: \(msg)"
        }
    }
}

func dispatchTool(name: String, input: [String: Any],
                  onOutput: ((String) -> Void)? = nil) throws(ToolDispatchError) -> ToolResult {
    func string(_ key: String) throws(ToolDispatchError) -> String {
        guard let v = input[key] as? String else { throw .badArgs("\(name): missing '\(key)' (string)") }
        return v
    }
    switch name {
    case "read":
        return runReadTool(path: try string("path"),
                           offset: input["offset"] as? Int ?? 0,
                           limit: input["limit"] as? Int ?? 2000)
    case "write":
        return runWriteTool(path: try string("path"), content: try string("content"))
    case "bash":
        return runBashTool(command: try string("command"),
                           timeoutSec: input["timeout_s"] as? Int ?? 120,
                           onOutput: onOutput)
    case "grep":
        return runGrepTool(pattern: try string("pattern"),
                           path: input["path"] as? String,
                           glob: input["glob"] as? String,
                           caseInsensitive: input["case_insensitive"] as? Bool ?? false)
    default:
        throw .unknownTool(name)
    }
}
