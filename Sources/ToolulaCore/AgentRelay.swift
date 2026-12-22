import Foundation

/// Opt-in: when every account of one CLI is out of quota, continue in the next installed CLI from a local brief.
public struct AgentRelay: Codable, Equatable, Sendable {
    public var enabled = false
    public var order: [NativeAgent] = [.claude, .codex, .gemini, .antigravity, .kimi, .deepseek]
    public init() {}

    static func url(_ layout: CorePathLayout) -> URL { layout.root.appendingPathComponent("relay.json") }

    public static func load(_ layout: CorePathLayout = .default) -> AgentRelay {
        var relay = (try? Data(contentsOf: url(layout))).flatMap { try? JSONDecoder().decode(AgentRelay.self, from: $0) } ?? AgentRelay()
        // The saved order may be older than some agents.
        relay.order += NativeAgent.allCases.filter { !relay.order.contains($0) }
        return relay
    }

    public func save(_ layout: CorePathLayout = .default) throws {
        try FileManager.default.createDirectory(at: layout.root, withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: Self.url(layout), options: .atomic)
    }

    /// The next CLI after `current` in the user's order that is installed. Never the same CLI.
    public func next(after current: NativeAgent, installed: (NativeAgent) -> Bool = { $0.executable != nil }) -> NativeAgent? {
        guard enabled else { return nil }
        guard let index = order.firstIndex(of: current) else { return order.first { $0 != current && installed($0) } }
        return (order[(index + 1)...] + order[..<index]).first(where: installed)
    }

    /// Quota exhaustion that switching accounts within the CLI could not solve.
    public static func exhausted(_ error: Error) -> Bool {
        switch error {
        case ClaudeAccounts.Failure.balance, ClaudeAccounts.Failure.drained, CodexQuotaError.exhausted: return true
        default: return false
        }
    }

    /// Gemini reports quota as text. Rate limits that clear in seconds are not exhaustion.
    public static func geminiExhausted(_ message: String) -> Bool {
        let text = message.lowercased()
        return text.contains("quota") || text.contains("resource_exhausted") || text.contains("usage limit")
    }

    /// Marks the original conversation so the UI can open where the work continued.
    public static func marker(_ target: NativeAgent, session: UUID) -> AgentEntry {
        AgentEntry(.interrupted, target.rawValue, detail: "relay:" + session.uuidString)
    }

    public static func relayed(_ entry: AgentEntry) -> (NativeAgent, UUID)? {
        guard entry.kind == .interrupted, entry.detail.hasPrefix("relay:"),
              let id = UUID(uuidString: String(entry.detail.dropFirst(6))), let agent = NativeAgent(rawValue: entry.text) else { return nil }
        return (agent, id)
    }
}

public enum CodexQuotaError: LocalizedError, Equatable {
    case exhausted
    public var errorDescription: String? { String(localized: "所有 Codex 账号额度都已用完，额度恢复后可重试。") }
}
