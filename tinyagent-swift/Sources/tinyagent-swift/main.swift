// tinyagent-swift — steps 1–5: plain line REPL, both wire formats, SSE
// streaming, JSONL session log + --resume, and the four step-5 tools.
//
// Layout: Providers.swift (resolution, neutral conversation, wire formats),
// Session.swift (JSONL), Tools.swift, Config.swift (env + embedded prompts),
// AgentHarness.swift (pre-step-6 `--agent-prompt`), and this file: CLI
// parsing, the one-shot runners and the REPL.

import Darwin
import Foundation

// MARK: - CLI

enum Command {
    case help
    case repl
    case toolTest(name: String, json: String)
    case debugPrompt(String)
    case streamPrompt(String)
    case agentPrompt(String)
}

struct CLI {
    var command = Command.repl
    var resume: String?

    static let usage = """
        usage: tinyagent-swift [--resume <id|last>]
               tinyagent-swift --debug-prompt <text>
               tinyagent-swift --stream-prompt <text> [--resume <id|last>]
               tinyagent-swift --agent-prompt <text>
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
            case "--debug-prompt": cli.command = .debugPrompt(try value(flag))
            case "--stream-prompt": cli.command = .streamPrompt(try value(flag))
            case "--agent-prompt": cli.command = .agentPrompt(try value(flag))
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

// MARK: - Sessions

/// `--resume <id|last>` → session id. Exits 2 when there is nothing to resume.
func resolveSessionId(_ raw: String) -> String {
    let id: String
    if raw == "last" {
        guard let last = SessionPaths.findLastSessionId() else {
            fputs("error: --resume last: no sessions in \(SessionPaths.sessionsDir())\n", stderr)
            exit(2)
        }
        id = last
    } else {
        id = raw
    }
    guard FileManager.default.fileExists(atPath: SessionPaths.jsonlPath(id)) else {
        fputs("error: --resume: no session file \(SessionPaths.jsonlPath(id))\n", stderr)
        exit(2)
    }
    return id
}

/// A resumed session runs in the cwd recorded in its `session_start` line.
func enterSessionCwd(_ entries: [[String: Any]]) {
    guard let cwd = entries.first(where: { $0["type"] as? String == "session_start" })?["cwd"] as? String,
          cwd != FileManager.default.currentDirectoryPath else { return }
    if !FileManager.default.changeCurrentDirectoryPath(cwd) {
        fputs("warning: session cwd \(cwd) is gone; staying in \(FileManager.default.currentDirectoryPath)\n", stderr)
    }
}

/// The next request, rebuilt from the session file (the source of truth).
/// Tool schemas go along only when the history holds tool blocks: Anthropic
/// rejects tool_use/tool_result history without `tools`, and these tool-less
/// paths should not invite calls nothing will execute.
func chatRequestFromLog(path: String, agent: AgentKind, model: String) -> ChatRequest {
    let messages = conversation(from: readSessionEntries(path: path), agent: agent.rawValue)
    let tools = messages.contains(where: \.hasToolBlocks) ? ToolCatalog.all : []
    return ChatRequest(model: model, system: agent.systemPrompt(model: model), messages: messages, tools: tools)
}

// MARK: - Streaming one reply

struct Reply: Sendable {
    var text = ""
    var usage = TokenUsage()
    var stopReason = "end_turn"
    var cancelled = false
    var error: String?

    /// The assistant message to log, or nil. A provider error never writes
    /// one; a cancelled reply is kept only if it produced text.
    var entryBlocks: [ContentBlock]? {
        guard error == nil, !text.isEmpty else { return nil }
        return [.text(text)]
    }
}

/// Stream one reply, writing text deltas straight to stdout. Cancellation of
/// the calling task tears down the provider stream (and its URLSession task).
func streamReply(_ provider: any Provider, _ request: ChatRequest,
                 onFirstText: (@Sendable () -> Void)? = nil) async -> Reply {
    var reply = Reply()
    do {
        for try await delta in provider.stream(request) {
            switch delta {
            case .text(let chunk):
                if reply.text.isEmpty { onFirstText?() }
                reply.text += chunk
                fputs(chunk, stdout)
                fflush(stdout)
            case .usage(let u): reply.usage.merge(u)
            case .stop(let reason): reply.stopReason = reason
            case .thinking, .toolUseStart, .toolUseDelta, .toolUseStop: break
            }
        }
    } catch {
        if !Task.isCancelled { reply.error = "\(error)" }
    }
    reply.cancelled = Task.isCancelled
    return reply
}

// MARK: - One-shot runners

func runToolTest(name: String, json: String) -> Never {
    guard let obj = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] else {
        fputs("error: --tool-test: could not parse JSON args: \(json)\n", stderr)
        exit(2)
    }
    // Ctrl-C kills the command's process group instead of orphaning it.
    signal(SIGINT, SIG_IGN)
    let sigint = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
    sigint.setEventHandler { if !ActiveCommand.shared.cancel() { exit(130) } }
    sigint.resume()
    do {
        let result = try dispatchTool(name: name, input: obj)
        print(result.jsonLine())
        exit(0)
    } catch {
        fputs("error: \(error)\n", stderr)
        exit(2)
    }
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
        tools: ToolCatalog.all,
        maxTokens: 1024)
    do {
        FileHandle.standardError.write(try await providers[coder.provider]!.complete(request))
        FileHandle.standardError.write(Data("\n".utf8))
        exit(0)
    } catch {
        fputs("error: \(error)\n", stderr)
        exit(1)
    }
}

/// One streamed turn without tools. Writes a session (or appends to the
/// resumed one); the key check runs before any file is touched.
func runStreamPrompt(_ prompt: String, choices: [AgentKind: ModelChoice], resume: String?) async -> Never {
    let providers = providersOrExit(choices)
    let coder = choices[.coder]!
    let agent = AgentKind.coder

    let log: SessionLog
    do {
        if let resume {
            let id = resolveSessionId(resume)
            enterSessionCwd(readSessionEntries(path: SessionPaths.jsonlPath(id)))
            log = try SessionLog.open(id: id)
        } else {
            log = try await SessionLog.create(cwd: FileManager.default.currentDirectoryPath,
                                              agent: agent.rawValue, model: coder.model)
        }
    } catch {
        fputs("error: session log: \(error)\n", stderr)
        exit(1)
    }
    fputs("session: \(log.path)\n", stderr)

    await log.append(.message(role: .user, agent: agent.rawValue, blocks: [.text(prompt)], usage: nil, stopReason: nil))
    let request = chatRequestFromLog(path: log.path, agent: agent, model: coder.model)
    print("[user] \(prompt)")
    fflush(stdout)

    let t0 = Date()
    let reply = await streamReply(providers[coder.provider]!, request) {
        fputs("[ttfb] \(Int(Date().timeIntervalSince(t0) * 1000))ms\n", stderr)
    }
    print("")
    fflush(stdout)
    if let error = reply.error {
        fputs("error: \(error)\n", stderr)
        exit(1)
    }
    if let blocks = reply.entryBlocks {
        await log.append(.message(role: .assistant, agent: agent.rawValue, blocks: blocks,
                                  usage: reply.usage, stopReason: reply.stopReason))
    }
    fputs("[usage] input=\(reply.usage.input) output=\(reply.usage.output) cache_read=\(reply.usage.cacheRead)\n", stderr)
    exit(reply.stopReason == "end_turn" ? 0 : 1)
}

// MARK: - REPL
//
// Read a line, stream the reply, repeat. No raw mode, no redrawn regions: the
// status line is printed once per turn. SIGINT is handled by a dispatch
// source: during a reply it cancels the stream and returns to the prompt; at
// the idle prompt it exits like Ctrl-D.

/// The reply in flight, reachable from the SIGINT handler.
final class InFlight: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Reply, Never>?

    func set(_ t: Task<Reply, Never>?) { lock.withLock { task = t } }

    /// Cancel the in-flight reply (or bash command); false when idle.
    func cancel() -> Bool {
        if ActiveCommand.shared.cancel() { return true }
        return lock.withLock {
            guard let task else { return false }
            task.cancel()
            return true
        }
    }
}

func runRepl(choices: [AgentKind: ModelChoice], resume: String?, budget: Int) async -> Never {
    let style = Style.current
    let agent = AgentKind.coder
    let coder = choices[agent]!
    var log: SessionLog?
    var contextUsed = 0

    if let resume {
        let id = resolveSessionId(resume)
        let entries = readSessionEntries(path: SessionPaths.jsonlPath(id))
        enterSessionCwd(entries)
        for obj in entries where obj["type"] as? String == "message" {
            let text = messageText(from: obj)
            switch obj["role"] as? String {
            case "user": print("> \(text)")
            case "assistant": print("\(style.agent("[\(obj["agent"] as? String ?? agent.rawValue)]")) \(text)")
            default: continue
            }
        }
        print(style.dim("--- resumed session \(id) ---"))
        contextUsed = lastContextTokens(entries)
        do { log = try SessionLog.open(id: id) } catch {
            fputs("error: session log: \(error)\n", stderr)
            exit(1)
        }
    }

    let inFlight = InFlight()
    signal(SIGINT, SIG_IGN)
    let sigint = DispatchSource.makeSignalSource(signal: SIGINT, queue: DispatchQueue(label: "tinyagent.sigint"))
    sigint.setEventHandler {
        if !inFlight.cancel() {
            fputs("\n", stdout)
            exit(0)
        }
    }
    sigint.resume()

    var providers: [ProviderKind: any Provider]?
    while true {
        let cwd = displayPath(FileManager.default.currentDirectoryPath)
        print(style.dim("\(cwd) · \(agent.rawValue) · \(coder.model) · \(compactTokens(contextUsed))/\(compactTokens(budget))"))
        fputs(style.bold("> "), stdout)
        fflush(stdout)
        guard let raw = readLine() else {
            print("")
            break
        }
        let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if line.isEmpty { continue }
        if line == "/exit" { break }

        // First submit: keys are checked before the user message is appended
        // and before a new session file exists.
        if providers == nil { providers = providersOrExit(choices) }
        if log == nil {
            do {
                log = try await SessionLog.create(cwd: FileManager.default.currentDirectoryPath,
                                                  agent: agent.rawValue, model: coder.model)
            } catch {
                fputs("error: session log: \(error)\n", stderr)
                exit(1)
            }
        }
        guard let log, let provider = providers?[coder.provider] else { continue }

        await log.append(.message(role: .user, agent: agent.rawValue, blocks: [.text(line)], usage: nil, stopReason: nil))
        let request = chatRequestFromLog(path: log.path, agent: agent, model: coder.model)

        fputs(style.agent("[\(agent.rawValue)]") + " ", stdout)
        fflush(stdout)
        let task = Task.detached { await streamReply(provider, request) }
        inFlight.set(task)
        let reply = await task.value
        inFlight.set(nil)
        print("")

        if reply.cancelled { print(style.dim("[cancelled]")) }
        if let error = reply.error { print("error: \(error)") }
        if let blocks = reply.entryBlocks {
            let usage = reply.usage.input + reply.usage.output > 0 ? reply.usage : nil
            await log.append(.message(role: .assistant, agent: agent.rawValue, blocks: blocks,
                                      usage: usage, stopReason: reply.cancelled ? "cancelled" : reply.stopReason))
        }
        if reply.usage.input + reply.usage.output > 0 {
            contextUsed = reply.usage.input + reply.usage.output
        }
    }
    exit(0)
}

// MARK: - Entry point

let cli: CLI
let choices: [AgentKind: ModelChoice]
let budget: Int
do {
    cli = try CLI.parse(Array(CommandLine.arguments.dropFirst()))
    if case .help = cli.command {
        print(CLI.usage)
        exit(0)
    }
    choices = try ModelChoice.resolveAll()
    budget = try contextWindow()
} catch let error as UsageError {
    fputs("error: \(error)\n\(CLI.usage)\n", stderr)
    exit(2)
} catch {
    fputs("error: \(error)\n", stderr)
    exit(2)
}

switch cli.command {
case .help: exit(0)
case let .toolTest(name, json): runToolTest(name: name, json: json)
case .debugPrompt(let text): await runDebugPrompt(text, choices: choices)
case .streamPrompt(let text): await runStreamPrompt(text, choices: choices, resume: cli.resume)
case .agentPrompt(let text): await runAgentPrompt(text, choices: choices)
case .repl: await runRepl(choices: choices, resume: cli.resume, budget: budget)
}
