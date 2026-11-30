// Environment configuration and prompt rendering.

import Foundation

/// An environment variable, with empty treated as unset (SPEC §Configuration).
func env(_ name: String) -> String? {
    guard let v = ProcessInfo.processInfo.environment[name], !v.isEmpty else { return nil }
    return v
}

enum UsageError: Error, CustomStringConvertible {
    case message(String)
    var description: String { if case .message(let m) = self { m } else { "" } }
}

/// `TINYAGENT_CONTEXT_WINDOW` (tokens, default 1,000,000): the status line's
/// budget and the safe buffer's base.
func contextWindow() throws(UsageError) -> Int {
    guard let raw = env("TINYAGENT_CONTEXT_WINDOW") else { return 1_000_000 }
    guard let n = Int(raw), n > 0 else {
        throw .message("TINYAGENT_CONTEXT_WINDOW=\(raw): expected a positive integer")
    }
    return n
}

/// Check the key of every provider any agent resolves to, before the first
/// request and before anything is written. Exits 2 naming the variable.
func providersOrExit(_ choices: [AgentKind: ModelChoice]) -> [ProviderKind: any Provider] {
    var out: [ProviderKind: any Provider] = [:]
    for kind in ProviderKind.allCases where choices.values.contains(where: { $0.provider == kind }) {
        do {
            out[kind] = try makeProvider(kind)
        } catch {
            fputs("error: \(error)\n", stderr)
            exit(2)
        }
    }
    return out
}

// MARK: - Prompts
//
// `EmbeddedPrompts` is generated at build time by the EmbedPrompts plugin
// from prompts/*.md; nothing is read from disk at runtime.

extension AgentKind {
    var template: String {
        switch self {
        case .coder: EmbeddedPrompts.coder
        case .explorer: EmbeddedPrompts.explorer
        case .planner: EmbeddedPrompts.planner
        }
    }

    /// The system prompt with every template variable substituted.
    func systemPrompt(model: String,
                      pwd: String = FileManager.default.currentDirectoryPath,
                      gitBranch: String?? = nil,
                      task: String = "none") -> String {
        let branch = gitBranch ?? gitCurrentBranch(pwd: pwd)
        let values: [(String, String)] = [
            ("{{pwd}}", pwd),
            ("{{git_branch}}", branch ?? "no git branch"),
            ("{{date}}", String(ISOTime.now().prefix(10))),
            ("{{model}}", model),
            ("{{tools}}", toolsMarkdown),
            ("{{task}}", task),
            ("{{observations}}", ""),
        ]
        return values.reduce(template) { $0.replacingOccurrences(of: $1.0, with: $1.1) }
    }
}
