import Foundation

/// One item of the to-do list that an agent keeps while it works. Every CLI reports it in its own way.
public struct AgentStep: Codable, Sendable, Equatable {
    public enum State: String, Codable, Sendable { case pending, active, done }
    /// Only Claude Code's task tools name single items. The others always send the whole list.
    public internal(set) var id: String?
    public var title: String
    public var state: State

    static let limit = 100

    init(id: String? = nil, _ title: String, _ state: State = .pending) {
        self.id = id
        self.title = Self.line(title)
        self.state = state
    }

    static func line(_ text: String) -> String {
        String(text.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(300))
    }

    static func state(_ value: Any?) -> State? {
        if let done = value as? Bool { return done ? .done : .pending }
        switch value as? String {
        case "pending": return .pending
        case "in_progress", "inProgress": return .active
        case "completed": return .done
        default: return nil
        }
    }

    /// Codex says "step" or "text", the others "content".
    static func list(_ value: Any?) -> [AgentStep]? {
        guard let items = value as? [AgentJSON] else { return nil }
        return items.prefix(limit).compactMap { item in
            guard let title = ["content", "step", "text"].lazy.compactMap({ item[$0] as? String }).first, !line(title).isEmpty else { return nil }
            return AgentStep(title, state(item["status"] ?? item["completed"]) ?? .pending)
        }
    }

    /// What a tool call of Claude Code says about its list.
    static func claude(_ tool: String, _ input: AgentJSON) -> AgentEvent? {
        switch tool {
        case "TodoWrite": return list(input["todos"]).map(AgentEvent.steps)
        case "TaskUpdate":
            guard let id = input["taskId"] as? String ?? (input["taskId"] as? Int).map(String.init) else { return nil }
            return .step(id: id, title: input["subject"] as? String, state: state(input["status"]), removed: input["status"] as? String == "deleted")
        default: return nil
        }
    }

    /// Only the result of TaskCreate tells the number of the new item.
    static func created(_ result: String) -> AgentStep? {
        guard let match = result.prefix(2_000).firstMatch(of: #/^Task #(\w+) created successfully: (.+)/#) else { return nil }
        return AgentStep(id: String(match.1), String(match.2))
    }
}

extension AgentSession {
    mutating func updateStep(_ id: String, title: String?, state: AgentStep.State?, removed: Bool) {
        var list = steps ?? []
        if let index = list.firstIndex(where: { $0.id == id }) {
            if removed { list.remove(at: index) } else {
                if let title { list[index].title = AgentStep.line(title) }
                if let state { list[index].state = state }
            }
        } else if !removed, let title, list.count < AgentStep.limit { list.append(AgentStep(id: id, title, state ?? .pending)) }
        steps = list.isEmpty ? nil : list
    }
}
