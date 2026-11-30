// `--agent-prompt`: the pre-step-6 tool-loop harness. One user turn, coder
// only, the four step-5 tools, at most 10 round-trips. It exists to exercise
// the tools against a real model; the step-6 agent loop (`--prompt`, request
// rebuild from the log, 50-turn cap, delegate) replaces it.
//
// Entry order per SPEC §Data model: assistant `message` (tool_use blocks in
// `content`) → per call: standalone `tool_use` → its `tool_result`. All
// entries carry `agent`. A provider error writes no assistant message.

import Foundation

func runAgentPrompt(_ prompt: String, choices: [AgentKind: ModelChoice]) async -> Never {
    let providers = providersOrExit(choices)
    let choice = choices[.coder]!
    let provider = providers[choice.provider]!
    let agent = AgentKind.coder.rawValue
    let pwd = FileManager.default.currentDirectoryPath

    let log: SessionLog
    do {
        log = try await SessionLog.create(cwd: pwd, agent: agent, model: choice.model)
    } catch {
        fputs("error: session log: \(error)\n", stderr)
        exit(1)
    }
    fputs("session: \(log.path)\n", stderr)

    let system = AgentKind.coder.systemPrompt(model: choice.model, pwd: pwd)
    var history = [Message(role: .user, blocks: [.text(prompt)])]
    await log.append(.message(role: .user, agent: agent, blocks: [.text(prompt)], usage: nil, stopReason: nil))

    for _ in 0..<10 {
        var blocks: [ContentBlock] = []
        var text = ""
        var calls: [(id: String, name: String, input: String)] = []
        var usage = TokenUsage()
        var stopReason = "end_turn"
        print("[coder] ", terminator: "")
        do {
            let request = ChatRequest(model: choice.model, system: system, messages: history, tools: ToolCatalog.all)
            for try await delta in provider.stream(request) {
                switch delta {
                case .text(let t):
                    text += t
                    print(t, terminator: "")
                    fflush(stdout)
                case .toolUseStart(let id, let name):
                    if !text.isEmpty { blocks.append(.text(text)); text = "" }
                    calls.append((id, name, ""))
                case .toolUseDelta(let id, let fragment):
                    if let i = calls.firstIndex(where: { $0.id == id }) { calls[i].input += fragment }
                case .toolUseStop(let id):
                    if let c = calls.first(where: { $0.id == id }) {
                        blocks.append(.toolUse(id: c.id, name: c.name, inputJson: c.input.isEmpty ? "{}" : c.input))
                    }
                case .usage(let u): usage.merge(u)
                case .stop(let r): stopReason = r
                case .thinking: break
                }
            }
        } catch {
            fputs("\nerror: \(error)\n", stderr)
            exit(1)
        }
        print("")
        if !text.isEmpty { blocks.append(.text(text)) }
        guard !blocks.isEmpty else {
            fputs("error: empty assistant response\n", stderr)
            exit(1)
        }
        await log.append(.message(role: .assistant, agent: agent, blocks: blocks, usage: usage, stopReason: stopReason))
        history.append(Message(role: .assistant, blocks: blocks))
        fputs("[usage] input=\(usage.input) output=\(usage.output) cache_read=\(usage.cacheRead)\n", stderr)

        if calls.isEmpty {
            exit(stopReason == "end_turn" ? 0 : 1)
        }
        var results: [ContentBlock] = []
        for call in calls {
            let input = call.input.isEmpty ? "{}" : call.input
            await log.append(.toolUse(agent: agent, callId: call.id, name: call.name, inputJson: input))
            fputs("  ⊙ \(call.name)(\(input))\n", stderr)
            let obj = (try? JSONSerialization.jsonObject(with: Data(input.utf8))) as? [String: Any] ?? [:]
            let result: ToolResult
            do { result = try dispatchTool(name: call.name, input: obj) } catch { result = .error("\(error)") }
            fputs("    → \(result.isError ? "error" : "ok"), \(result.originalBytes) bytes\n", stderr)
            await log.append(.toolResult(agent: agent, callId: call.id, result: result))
            results.append(.toolResult(toolUseId: call.id, content: result.content, isError: result.isError))
        }
        history.append(Message(role: .user, blocks: results))
    }
    fputs("error: harness hit its 10-round-trip cap\n", stderr)
    exit(1)
}
