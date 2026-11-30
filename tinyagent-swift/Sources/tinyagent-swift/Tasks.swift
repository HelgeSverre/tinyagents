// The session's task list: `sessions/<ulid>/tasks-<uuid>.json`, at most one
// active. `task_create` moves the previous file to
// `sessions/<ulid>/tasks/archive/`, so "active" is simply the one
// `tasks-*.json` directly under the session directory.

import Foundation

enum TaskStatus: String, Decodable, CaseIterable, Sendable {
    case pending, inProgress = "in_progress", done, skipped

    var mark: String {
        switch self {
        case .pending: "[ ]"
        case .inProgress: "[>]"
        case .done: "[x]"
        case .skipped: "[-]"
        }
    }
}

struct TaskItem: Decodable, Sendable {
    var id: String
    var status: TaskStatus
    var text: String
}

struct TaskList: Decodable, Sendable {
    var id: String
    var session_id: String
    var created_at: String
    var updated_at: String
    var title: String
    var items: [TaskItem]

    /// Pretty JSON in SPEC key order (JSONEncoder doesn't keep declaration order).
    var json: String {
        let items = self.items.map {
            "    { \"id\": \(jsonQuote($0.id)), \"status\": \(jsonQuote($0.status.rawValue)), \"text\": \(jsonQuote($0.text)) }"
        }
        return """
            {
              "id": \(jsonQuote(id)),
              "session_id": \(jsonQuote(session_id)),
              "created_at": \(jsonQuote(created_at)),
              "updated_at": \(jsonQuote(updated_at)),
              "title": \(jsonQuote(title)),
              "items": [
            \(items.joined(separator: ",\n"))
              ]
            }

            """
    }

    var markdown: String {
        ([title] + items.map { "- \($0.status.mark) \($0.id): \($0.text)" }).joined(separator: "\n")
    }
}

struct TaskStore {
    let sessionId: String

    var directory: String { SessionPaths.sessionsDir() + "/" + sessionId }
    var archiveDirectory: String { directory + "/tasks/archive" }

    private var activePath: String? {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []
        return names.filter { $0.hasPrefix("tasks-") && $0.hasSuffix(".json") }.sorted().last
            .map { directory + "/" + $0 }
    }

    func active() -> TaskList? {
        guard let path = activePath, let data = FileManager.default.contents(atPath: path) else { return nil }
        return try? JSONDecoder().decode(TaskList.self, from: data)
    }

    /// `{{task}}` in the prompt templates.
    var promptSnapshot: String { active()?.markdown ?? "none" }

    private func save(_ list: TaskList) throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: directory) {
            try fm.createDirectory(atPath: directory, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
        }
        let path = directory + "/tasks-\(list.id).json"
        try Data(list.json.utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
    }

    func create(title: String, items: [String]) throws -> TaskList {
        let fm = FileManager.default
        if let prior = activePath {
            try fm.createDirectory(atPath: archiveDirectory, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            let target = archiveDirectory + "/" + (prior as NSString).lastPathComponent
            try? fm.removeItem(atPath: target)
            try fm.moveItem(atPath: prior, toPath: target)
        }
        let now = ISOTime.now()
        let list = TaskList(
            id: UUID().uuidString.lowercased(), session_id: sessionId, created_at: now, updated_at: now,
            title: title,
            items: items.enumerated().map { TaskItem(id: "t\($0.offset + 1)", status: .pending, text: $0.element) })
        try save(list)
        return list
    }

    func run(_ tool: ToolKind, input: ToolInput) -> ToolResult {
        do {
            switch tool {
            case .taskCreate:
                let title = try input.string("title")
                guard let items = input.strings("items"), !items.isEmpty else {
                    return .error("task_create: 'items' must be a non-empty array of strings")
                }
                return .ok(try create(title: title, items: items).markdown, summary: "ok")
            case .taskUpdate:
                let id = try input.string("id")
                guard var list = active() else { return .error("task_update: no active task list") }
                guard let i = list.items.firstIndex(where: { $0.id == id }) else {
                    return .error("task_update: no task \(id) (have \(list.items.map(\.id).joined(separator: ", ")))")
                }
                if let raw = input.optionalString("status") {
                    guard let status = TaskStatus(rawValue: raw) else {
                        return .error("task_update: unknown status \(raw) (pending | in_progress | done | skipped)")
                    }
                    list.items[i].status = status
                }
                if let text = input.optionalString("text") { list.items[i].text = text }
                guard input.raw["status"] != nil || input.raw["text"] != nil else {
                    return .error("task_update: give 'status' and/or 'text'")
                }
                list.updated_at = ISOTime.now()
                try save(list)
                return .ok(list.markdown, summary: "ok")
            case .taskList:
                return .ok(active()?.markdown ?? "no active task list", summary: "ok")
            case .taskGetActive:
                guard let path = activePath, let data = FileManager.default.contents(atPath: path) else {
                    return .ok("no active task list", summary: "ok")
                }
                return .ok(String(decoding: data, as: UTF8.self), summary: "ok")
            default:
                return .error("\(tool.rawValue): not a task tool")
            }
        } catch let error as ToolInput.Missing {
            return .error("bad args: \(error.message)")
        } catch {
            return .error("\(tool.rawValue): \(error.localizedDescription)")
        }
    }
}
