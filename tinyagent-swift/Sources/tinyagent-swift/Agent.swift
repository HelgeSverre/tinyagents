// The agent loop (SPEC §Agent step): rebuild the request from the log →
// stream → log the assistant message → run each tool call (standalone
// `tool_use` entry, then its `tool_result`) → loop while the model calls
// tools, up to 50 round-trips. `delegate` runs the target agent's own loop
// inline, in the same task, so a SIGINT that cancels the turn reaches the
// sub-agent's stream and its `bash` process group too.

import Foundation

/// Unbuffered stdout write: the transcript is streamed.
func emit(_ s: String) {
    fputs(s, stdout)
    fflush(stdout)
}

enum LoopEnd: Equatable, Sendable {
    case endTurn
    case cancelled
    case loopCap
    case error(String)
    /// Any other provider stop reason (`max_tokens`, `refusal`, …).
    case stopped(String)

    init(stopReason: String) { self = stopReason == "end_turn" ? .endTurn : .stopped(stopReason) }

    var label: String {
        switch self {
        case .endTurn: "end_turn"
        case .cancelled: "cancelled"
        case .loopCap: "loop_cap"
        case .error: "error"
        case .stopped(let reason): reason
        }
    }
}

struct LoopOutcome: Sendable {
    /// Text of the last round that produced any (a sub-agent's summary).
    var text: String
    var end: LoopEnd
    /// Usage of the agent's newest assistant message (the status line's `<used>`).
    var usage: TokenUsage?
}

/// One tool call as the model emitted it.
private struct Call {
    let id: String
    let name: String
    /// Valid JSON object text: what gets logged and sent back.
    let json: String
    let input: [String: Any]
    let parseError: String?

    init(id: String, name: String, rawJSON: String) {
        self.id = id
        self.name = name
        let raw = rawJSON.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.isEmpty {
            (json, input, parseError) = ("{}", [:], nil)
        } else if let obj = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any] {
            (json, input, parseError) = (raw, obj, nil)
        } else {
            // Never write invalid JSON into the log: it would corrupt the line.
            (json, input, parseError) = ("{}", [:], "invalid JSON arguments: \(truncateDisplay(raw, 120))")
        }
    }
}

/// What one streamed reply produced.
private struct Round {
    var blocks: [ContentBlock] = []
    var calls: [Call] = []
    var text = ""
    var usage = TokenUsage()
    var stopReason = "end_turn"
    var cancelled = false
    var error: String?
}

/// Indents streamed `bash` output by four spaces, a line at a time.
private final class OutputIndenter {
    let style: Style
    var pending = ""

    init(style: Style) { self.style = style }

    func feed(_ chunk: String) {
        pending += chunk
        while let nl = pending.firstIndex(of: "\n") {
            emit(style.dim("    " + pending[..<nl]) + "\n")
            pending = String(pending[pending.index(after: nl)...])
        }
    }

    func finish() {
        if !pending.isEmpty { emit(style.dim("    " + pending) + "\n") }
        pending = ""
    }
}

/// Everything the agent loops of one session share.
final class AgentRunner: Sendable {
    static let roundCap = 50

    let log: SessionLog
    let sessionId: String
    let sessionPath: String
    let choices: [AgentKind: ModelChoice]
    let providers: [ProviderKind: any Provider]
    let bufferBudget: Int
    let style: Style
    let pwd: String
    let gitBranch: String?

    init(log: SessionLog, choices: [AgentKind: ModelChoice], providers: [ProviderKind: any Provider],
         contextWindow: Int, safeBufferRatio: Double, style: Style) {
        self.log = log
        sessionId = log.id
        sessionPath = log.path
        self.choices = choices
        self.providers = providers
        bufferBudget = Int(Double(contextWindow) * safeBufferRatio)
        self.style = style
        pwd = FileManager.default.currentDirectoryPath
        gitBranch = gitCurrentBranch(pwd: pwd)
    }

    // MARK: Request

    /// `[system prompt (+ task snapshot via {{task}}) + history manifest,
    /// ...safe buffer]`, rebuilt from the log every round.
    func buildRequest(for agent: AgentKind) -> ChatRequest {
        let model = choices[agent]!.model
        let lines = readLogLines(path: sessionPath)
        let buffer = SafeBuffer(lines: lines, agent: agent, budget: bufferBudget)
        let messages = conversation(from: buffer.window(lines, agent: agent), agent: agent.rawValue)
        let prompt = agent.systemPrompt(model: model, pwd: pwd, gitBranch: .some(gitBranch),
                                        task: TaskStore(sessionId: sessionId).promptSnapshot)
        return ChatRequest(model: model, system: prompt + "\n\n" + buffer.manifest,
                           messages: messages, tools: agent.tools.map(\.schema))
    }

    // MARK: Loop

    /// Run `agent` until it stops calling tools. The caller has already
    /// logged the user message (or the delegate brief) for `agent`.
    func runLoop(_ agent: AgentKind) async -> LoopOutcome {
        let provider = providers[choices[agent]!.provider]!
        var outcome = LoopOutcome(text: "", end: .endTurn, usage: nil)

        for _ in 0..<Self.roundCap {
            let round = await stream(agent, provider, buildRequest(for: agent))
            if let error = round.error {
                // A provider error never writes an assistant message.
                emit("error: \(error)\n")
                outcome.end = .error(error)
                return outcome
            }
            if round.cancelled {
                if !round.text.isEmpty {
                    await log.append(.message(role: .assistant, agent: agent.rawValue, blocks: [.text(round.text)],
                                              usage: nil, stopReason: "cancelled"))
                }
                outcome.end = .cancelled
                return outcome
            }
            guard !round.blocks.isEmpty else {
                outcome.end = LoopEnd(stopReason: round.stopReason)
                return outcome
            }
            await log.append(.message(role: .assistant, agent: agent.rawValue, blocks: round.blocks,
                                      usage: round.usage, stopReason: round.stopReason))
            outcome.usage = round.usage
            if !round.text.isEmpty { outcome.text = round.text }

            // Tool calls are executed whatever the stop reason says.
            guard !round.calls.isEmpty else {
                outcome.end = LoopEnd(stopReason: round.stopReason)
                return outcome
            }
            for call in round.calls {
                await log.append(.toolUse(agent: agent.rawValue, callId: call.id, name: call.name, inputJson: call.json))
                let result = Task.isCancelled ? ToolResult.cancelled : await execute(call, by: agent)
                await log.append(.toolResult(agent: agent.rawValue, callId: call.id, result: result))
            }
            if Task.isCancelled {
                outcome.end = .cancelled
                return outcome
            }
        }
        emit("error: stopped after \(Self.roundCap) model round-trips\n")
        outcome.end = .loopCap
        return outcome
    }

    /// Stream one reply, printing text as `[<agent>] …` blocks.
    private func stream(_ agent: AgentKind, _ provider: any Provider, _ request: ChatRequest) async -> Round {
        enum Part { case text(String), tool(id: String, name: String, json: String) }
        var parts: [Part] = []
        var round = Round()
        var inText = false
        var lastChar: Character = "\n"

        func endText() {
            if inText, lastChar != "\n" { emit("\n") }
            inText = false
            lastChar = "\n"
        }

        do {
            for try await delta in provider.stream(request) {
                switch delta {
                case .text(let chunk):
                    guard !chunk.isEmpty else { continue }
                    if !inText {
                        emit(style.agent("[\(agent.rawValue)]") + " ")
                        inText = true
                        parts.append(.text(""))
                    }
                    if case .text(let t) = parts[parts.count - 1] { parts[parts.count - 1] = .text(t + chunk) }
                    emit(chunk)
                    lastChar = chunk.last!
                case let .toolUseStart(id, name):
                    endText()
                    parts.append(.tool(id: id, name: name, json: ""))
                case let .toolUseDelta(id, fragment):
                    if let i = parts.lastIndex(where: { if case .tool(id, _, _) = $0 { true } else { false } }),
                       case let .tool(_, name, json) = parts[i] {
                        parts[i] = .tool(id: id, name: name, json: json + fragment)
                    }
                case .usage(let u): round.usage.merge(u)
                case .stop(let reason): round.stopReason = reason
                case .toolUseStop, .thinking: break
                }
            }
        } catch {
            if !Task.isCancelled { round.error = "\(error)" }
        }
        endText()
        round.cancelled = Task.isCancelled

        for part in parts {
            switch part {
            case .text(let t):
                round.text += t
                round.blocks.append(.text(t))
            case let .tool(id, name, json):
                let call = Call(id: id, name: name, rawJSON: json)
                round.calls.append(call)
                round.blocks.append(.toolUse(id: id, name: name, inputJson: call.json))
            }
        }
        return round
    }

    // MARK: Tools

    private func execute(_ call: Call, by agent: AgentKind) async -> ToolResult {
        func header(_ summary: String) { emit("  ⊙ \(call.name)(\(truncateDisplay(summary, 80)))\n") }
        func fail(_ message: String) -> ToolResult {
            let result = ToolResult.error(message)
            emit("    → \(result.transcriptSummary)\n")
            return result
        }

        guard let tool = ToolKind(rawValue: call.name), agent.tools.contains(tool) else {
            header(call.json)
            return fail("unknown tool for \(agent.rawValue): \(call.name)")
        }
        if tool == .delegate { return await delegate(call, from: agent) }
        header(tool.argSummary(call.input))
        if let parseError = call.parseError { return fail("\(tool.rawValue): \(parseError)") }

        let indenter = OutputIndenter(style: style)
        let result = runTool(tool, input: call.input,
                             context: ToolContext(session: (sessionId, sessionPath), onOutput: indenter.feed))
        indenter.finish()
        emit("    → \(result.transcriptSummary)\n")
        return result
    }

    /// `delegate(agent, brief)`: pause this loop, run the target's loop on
    /// the brief (plus its own earlier entries), return its final text.
    private func delegate(_ call: Call, from caller: AgentKind) async -> ToolResult {
        let target = call.input["agent"] as? String ?? ""
        let brief = (call.input["brief"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        func reject(_ message: String) -> ToolResult {
            emit("  ∘ delegate(\(ToolKind.delegate.argSummary(call.input)))\n")
            let result = ToolResult.error(message)
            emit("    → \(result.transcriptSummary)\n")
            return result
        }
        if let parseError = call.parseError { return reject("delegate: \(parseError)") }
        guard let kind = AgentKind(rawValue: target), kind != .coder else {
            return reject("delegate: unknown agent '\(target)' (expected explorer | planner)")
        }
        guard kind != caller else {
            return reject("delegate: \(caller.rawValue) cannot delegate to itself (\(kind.rawValue))")
        }
        guard !brief.isEmpty else { return reject("delegate: 'brief' is empty") }

        await log.append(.delegateStart(from: caller.rawValue, to: kind.rawValue, parentCallId: call.id, brief: brief))
        emit("  ∘ delegate(\(kind.rawValue), \"\(briefDisplay(brief))\")\n")
        await log.append(.message(role: .user, agent: kind.rawValue, blocks: [.text(brief)], usage: nil, stopReason: nil))

        let outcome = await runLoop(kind)
        let result: ToolResult
        let endLine: String
        switch outcome.end {
        case .endTurn:
            result = .ok(outcome.text.isEmpty ? "(\(kind.rawValue) returned no text)" : outcome.text)
            endLine = "\(result.content.count) chars"
        case .cancelled:
            result = .cancelled
            endLine = "cancelled"
        case .error(let message):
            result = .error("\(kind.rawValue) failed: \(message)")
            endLine = "error: " + truncateDisplay(message, 80)
        default:
            let message = "\(kind.rawValue) stopped without finishing (\(outcome.end.label))"
            let tail = outcome.text.isEmpty ? "" : "\n" + outcome.text
            result = .error(message + tail)
            endLine = "error: " + message
        }
        // Always close the range, or the caller's rebuild would skip the rest.
        await log.append(.delegateEnd(from: caller.rawValue, to: kind.rawValue, parentCallId: call.id,
                                      summary: result.content))
        emit("  ∘ delegate → \(endLine)\n")
        return result
    }
}
