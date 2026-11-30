// tinyagent-swift — CLI parsing, session open/resume, the headless
// `--prompt` turn, the one-shot debug runners, and the plain line REPL.
//
// Layout: Providers.swift (resolution, neutral conversation, wire formats),
// Agent.swift (agent loop + delegate), Tools.swift (catalog + file/process
// tools), History.swift (safe buffer + read_history), Tasks.swift (task_*),
// Session.swift (JSONL), Config.swift (env + embedded prompts).

import Darwin
import Foundation

// MARK: - CLI

enum Command {
    case help
    case repl
    case prompt(String)
    case toolTest(name: String, json: String)
    case debugPrompt(String)
}

struct CLI {
    var command = Command.repl
    var resume: String?
    var agent: AgentKind?

    static let usage = """
        usage: tinyagent-swift [--agent <explorer|planner|coder>] [--resume <id|last>]
               tinyagent-swift --prompt <text> [--agent <kind>] [--resume <id|last>]
               tinyagent-swift --debug-prompt <text>
               tinyagent-swift --tool-test <name> <json-args>
        """

    static func parse(_ args: [String]) throws(UsageError) -> CLI {
        var cli = CLI()
        var i = 0
        func value(_ flag: String) throws(UsageError) -> String {
            guard i + 1 < args.count else { throw .message("\(flag) needs a value") }
            i += 1
            return args[i]
        }
        while i < args.count {
            let flag = args[i]
            switch flag {
            case "-h", "--help": cli.command = .help
            case "--prompt": cli.command = .prompt(try value(flag))
            case "--debug-prompt": cli.command = .debugPrompt(try value(flag))
            case "--agent":
                let raw = try value(flag)
                guard let kind = AgentKind(rawValue: raw) else {
                    throw .message("--agent \(raw): unknown agent (expected explorer | planner | coder)")
                }
                cli.agent = kind
            case "--resume":
                // Bare `--resume` means `last`.
                if i + 1 < args.count, !args[i + 1].hasPrefix("-") {
                    i += 1
                    cli.resume = args[i]
                } else {
                    cli.resume = "last"
                }
            case "--tool-test":
                let name = try value(flag)
                cli.command = .toolTest(name: name, json: try value(flag))
            default:
                throw .message("unknown argument: \(flag)")
            }
            i += 1
        }
        return cli
    }
}

// MARK: - Output style
//
// Color only when stdout is a TTY and NO_COLOR is unset or empty.

struct Style: Sendable {
    let color: Bool

    static let current = Style(color: isatty(STDOUT_FILENO) == 1 && env("NO_COLOR") == nil)

    private func sgr(_ code: String, _ s: String) -> String { color ? "\u{1B}[\(code)m\(s)\u{1B}[0m" : s }
    func dim(_ s: String) -> String { sgr("2", s) }
    func bold(_ s: String) -> String { sgr("1", s) }
    func agent(_ s: String) -> String { sgr("36", s) }
}

/// `12.3k`, `1M`, `999`.
func compactTokens(_ n: Int) -> String {
    func trim(_ v: Double, _ suffix: String) -> String {
        var s = String(format: "%.1f", v)
        if s.hasSuffix(".0") { s.removeLast(2) }
        return s + suffix
    }
    if n >= 1_000_000 { return trim(Double(n) / 1_000_000, "M") }
    if n >= 1_000 { return trim(Double(n) / 1_000, "k") }
    return String(n)
}

func displayPath(_ path: String) -> String {
    let home = SessionPaths.homeDir()
    if path == home { return "~" }
    if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
    return path
}

func fail(_ message: String, code: Int32) -> Never {
    fputs("error: \(message)\n", stderr)
    exit(code)
}

// MARK: - Sessions

/// A session picked by `--resume`, before anything is opened for writing.
struct ResumedSession {
    let id: String
    let entries: [[String: Any]]
    let agent: AgentKind

    /// Resolve `<id|last>`, check `--agent` against the session's agent, and
    /// chdir into the recorded cwd. Exits 2 on any usage problem.
    static func resolve(_ raw: String, requestedAgent: AgentKind?) -> ResumedSession {
        let id: String
        if raw == "last" {
            guard let last = SessionPaths.findLastSessionId() else {
                fail("--resume last: no sessions in \(SessionPaths.sessionsDir())", code: 2)
            }
            id = last
        } else {
            id = raw
        }
        let path = SessionPaths.jsonlPath(id)
        guard FileManager.default.fileExists(atPath: path) else {
            fail("--resume: no session file \(path)", code: 2)
        }
        let entries = readSessionEntries(path: path)
        let start = entries.first { $0["type"] as? String == "session_start" }
        let agent = (start?["agent"] as? String).flatMap(AgentKind.init(rawValue:)) ?? .coder
        if let requestedAgent, requestedAgent != agent {
            fail("--agent \(requestedAgent.rawValue): session \(id) runs the \(agent.rawValue) agent; agents cannot be switched", code: 2)
        }
        if let cwd = start?["cwd"] as? String, cwd != FileManager.default.currentDirectoryPath,
           !FileManager.default.changeCurrentDirectoryPath(cwd) {
            fputs("warning: session cwd \(cwd) is gone; staying in \(FileManager.default.currentDirectoryPath)\n", stderr)
        }
        return ResumedSession(id: id, entries: entries, agent: agent)
    }

    func open() -> SessionLog {
        do { return try SessionLog.open(id: id) } catch { fail("session log: \(error)", code: 1) }
    }
}

func createSession(agent: AgentKind, model: String) async -> SessionLog {
    do {
        return try await SessionLog.create(cwd: FileManager.default.currentDirectoryPath,
                                           agent: agent.rawValue, model: model)
    } catch {
        fail("session log: \(error)", code: 1)
    }
}

// MARK: - SIGINT
//
// SIGINT is ignored at the process level and observed through a dispatch
// source (kqueue still reports ignored signals), so the handler is ordinary
// Swift code: it cancels the turn task in flight. Cancellation reaches the
// provider stream (URLSession task) and the running `bash` (process group).

final class InFlight: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelTurn: (@Sendable () -> Void)?

    func run<T: Sendable>(_ body: @escaping @Sendable () async -> T) async -> T {
        let task = Task.detached { await body() }
        lock.withLock { cancelTurn = { task.cancel() } }
        let value = await task.value
        lock.withLock { cancelTurn = nil }
        return value
    }

    /// Cancel the turn in flight; false when idle.
    func cancel() -> Bool {
        lock.withLock {
            guard let cancelTurn else { return false }
            cancelTurn()
            return true
        }
    }
}

/// True when SIGINT was already ignored when we started (a background job of
/// a non-interactive shell).
func sigintInheritedIgnored() -> Bool {
    var old = sigaction()
    sigaction(SIGINT, nil, &old)
    return unsafeBitCast(old.__sigaction_u.__sa_handler, to: Int.self) == 1  // SIG_IGN
}

func installSigint(_ handler: @escaping @Sendable () -> Void) -> DispatchSourceSignal {
    signal(SIGINT, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: SIGINT, queue: DispatchQueue(label: "tinyagent.sigint"))
    source.setEventHandler(handler: handler)
    source.resume()
    return source
}

// MARK: - --prompt

/// One user turn through the full agent loop, then exit: 0 on `end_turn`,
/// 1 on anything else, 2 on usage/key errors (before anything is written).
func runPrompt(_ text: String, cli: CLI, choices: [AgentKind: ModelChoice], window: Int, ratio: Double) async -> Never {
    let resumed = cli.resume.map { ResumedSession.resolve($0, requestedAgent: cli.agent) }
    let agent = resumed?.agent ?? cli.agent ?? .coder
    let providers = providersOrExit(choices)
    let log = if let resumed { resumed.open() } else { await createSession(agent: agent, model: choices[agent]!.model) }
    fputs("session: \(log.path)\n", stderr)

    let runner = AgentRunner(log: log, choices: choices, providers: providers,
                             contextWindow: window, safeBufferRatio: ratio, style: .current)
    let inFlight = InFlight()
    let sigint = installSigint { if !inFlight.cancel() { exit(1) } }
    defer { sigint.cancel() }

    await log.append(.message(role: .user, agent: agent.rawValue, blocks: [.text(text)], usage: nil, stopReason: nil))
    let outcome = await inFlight.run { await runner.runLoop(agent) }
    if outcome.end == .cancelled { emit("[cancelled]\n") }
    exit(outcome.end == .endTurn ? 0 : 1)
}

// MARK: - One-shot debug runners

func runToolTest(name: String, json: String) -> Never {
    guard let obj = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] else {
        fail("--tool-test: could not parse JSON args: \(json)", code: 2)
    }
    guard let tool = ToolKind(rawValue: name) else { fail("--tool-test: unknown tool: \(name)", code: 2) }
    // Ctrl-C kills the command's process group instead of orphaning it.
    let sigint = installSigint { if !ActiveCommand.shared.cancel() { exit(130) } }
    let result = runTool(tool, input: obj, context: ToolContext(session: nil, onOutput: nil))
    sigint.cancel()
    print(result.jsonLine())
    exit(0)
}

/// One non-streaming request with the coder's rendered system prompt, the
/// user text and the coder's tool schemas; raw response JSON to stderr. No
/// session file.
func runDebugPrompt(_ prompt: String, choices: [AgentKind: ModelChoice]) async -> Never {
    let providers = providersOrExit(choices)
    let coder = choices[.coder]!
    let request = ChatRequest(
        model: coder.model,
        system: AgentKind.coder.systemPrompt(model: coder.model),
        messages: [Message(role: .user, blocks: [.text(prompt)])],
        tools: AgentKind.coder.tools.map(\.schema),
        maxTokens: 1024)
    do {
        FileHandle.standardError.write(try await providers[coder.provider]!.complete(request))
        FileHandle.standardError.write(Data("\n".utf8))
        exit(0)
    } catch {
        fail("\(error)", code: 1)
    }
}

// MARK: - REPL
//
// Status line, `> `, a blocking `readLine()`, then the turn streams to
// stdout. No raw mode, no redrawn regions. SIGINT during a turn cancels it
// and returns to the prompt; at the idle prompt it exits 0 like Ctrl-D.

let replCommands = """
    /help   list commands
    /exit   exit (same as Ctrl-D)
    /quit   exit (same as Ctrl-D)
    """

/// Prior messages, printed into the scrollback on `--resume`.
func replay(_ entries: [[String: Any]], style: Style) {
    for obj in entries where obj["type"] as? String == "message" {
        let text = messageText(from: obj)
        guard !text.isEmpty else { continue }
        switch obj["role"] as? String {
        case "user": print("> \(text)")
        case "assistant": print("\(style.agent("[\(obj["agent"] as? String ?? "?")]")) \(text)")
        default: continue
        }
    }
}

func runRepl(cli: CLI, choices: [AgentKind: ModelChoice], window: Int, ratio: Double) async -> Never {
    let style = Style.current
    let stdinIsTTY = isatty(STDIN_FILENO) == 1
    let resumed = cli.resume.map { ResumedSession.resolve($0, requestedAgent: cli.agent) }
    let agent = resumed?.agent ?? cli.agent ?? .coder
    let model = choices[agent]!.model
    var contextUsed = resumed.map { lastContextTokens($0.entries, agent: agent.rawValue) } ?? 0
    var runner: AgentRunner?
    var pendingReplay = resumed?.entries

    if sigintInheritedIgnored() && stdinIsTTY {
        fputs("warning: SIGINT was ignored at startup; Ctrl-C is handled anyway\n", stderr)
    }
    let inFlight = InFlight()
    let sigint = installSigint {
        if !inFlight.cancel() {
            emit("\n")
            exit(0)
        }
    }
    defer { sigint.cancel() }

    while true {
        let cwd = displayPath(FileManager.default.currentDirectoryPath)
        print(style.dim("\(cwd) · \(agent.rawValue) · \(model) · \(compactTokens(contextUsed))/\(compactTokens(window))"))
        if let entries = pendingReplay {
            // Once, right after the first status line.
            replay(entries, style: style)
            pendingReplay = nil
        }
        emit(style.bold("> "))
        guard let raw = readLine() else {
            emit("\n")
            break
        }
        let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !stdinIsTTY { print(line) }
        if line.isEmpty { continue }
        if line.hasPrefix("/") {
            switch line {
            case "/exit", "/quit": exit(0)
            case "/help": print(replCommands)
            default: print("unknown command: \(line)  (try /help)")
            }
            continue
        }

        // First submit: keys are checked before the user message is appended
        // and before a new session file exists.
        if runner == nil {
            let providers = providersOrExit(choices)
            let log = if let resumed { resumed.open() } else { await createSession(agent: agent, model: model) }
            runner = AgentRunner(log: log, choices: choices, providers: providers,
                                 contextWindow: window, safeBufferRatio: ratio, style: style)
        }
        guard let runner else { continue }

        await runner.log.append(.message(role: .user, agent: agent.rawValue, blocks: [.text(line)],
                                         usage: nil, stopReason: nil))
        let outcome = await inFlight.run { await runner.runLoop(agent) }
        if outcome.end == .cancelled { print(style.dim("[cancelled]")) }
        if let u = outcome.usage { contextUsed = u.input + u.output }
    }
    exit(0)
}

// MARK: - Entry point

let cli: CLI
let choices: [AgentKind: ModelChoice]
let window: Int
let ratio: Double
do {
    cli = try CLI.parse(Array(CommandLine.arguments.dropFirst()))
    if case .help = cli.command {
        print(CLI.usage)
        exit(0)
    }
    choices = try ModelChoice.resolveAll()
    window = try contextWindow()
    ratio = try safeBufferRatio()
} catch let error as UsageError {
    fputs("error: \(error)\n\(CLI.usage)\n", stderr)
    exit(2)
} catch {
    fail("\(error)", code: 2)
}

switch cli.command {
case .help: exit(0)
case let .toolTest(name, json): runToolTest(name: name, json: json)
case .debugPrompt(let text): await runDebugPrompt(text, choices: choices)
case .prompt(let text): await runPrompt(text, cli: cli, choices: choices, window: window, ratio: ratio)
case .repl: await runRepl(cli: cli, choices: choices, window: window, ratio: ratio)
}
