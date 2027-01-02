import CryptoKit
import Foundation

public enum NativeAgent: String, Codable, Sendable, CaseIterable {
    case claude, codex, gemini, antigravity, kimi, deepseek, opencode, copilot, grok, muse

    /// These speak the Agent Client Protocol.
    var acp: Bool { self != .claude && self != .codex }
    /// They take model and effort as session options. Gemini CLI takes a flag.
    var takesOptions: Bool { acp && self != .gemini }

    /// Kimi puts a prefix before the UUID.
    func wireID(_ id: UUID) -> String { (self == .kimi ? "session_" : "") + id.uuidString.lowercased() }
    func sessionID(_ wire: String?) -> UUID? {
        guard let wire, !wire.isEmpty else { return nil }
        if let id = UUID(uuidString: self == .kimi && wire.hasPrefix("session_") ? String(wire.dropFirst(8)) : wire) { return id }
        // OpenCode names its sessions "ses_…". The same name always gives the same ID, and the session keeps the name.
        guard self == .opencode else { return nil }
        return Array(SHA256.hash(data: Data(wire.utf8)).prefix(16)).withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }

    /// Signs in, in the CLI's own interface.
    public var signIn: [String]? {
        switch self {
        case .opencode: return ["auth", "login"]
        case .copilot, .grok, .muse: return ["login"]
        default: return nil
        }
    }
    /// The same as a command the user can type.
    public var signInCommand: String? { signIn.map { ([rawValue] + $0).joined(separator: " ") } }

    /// The official page that explains how to install the CLI.
    public var website: URL {
        let page: String
        switch self {
        case .claude: page = "https://claude.com/product/claude-code"
        case .codex: page = "https://developers.openai.com/codex/cli"
        case .gemini: page = "https://geminicli.com"
        case .antigravity: page = "https://antigravity.google/docs/cli"
        case .kimi: page = "https://www.kimi.com/code"
        case .deepseek: page = "https://www.deepseek.com/harness"
        case .opencode: page = "https://opencode.ai/docs"
        case .copilot: page = "https://docs.github.com/en/copilot/how-tos/copilot-cli"
        case .grok: page = "https://docs.x.ai/build/overview"
        case .muse: page = "https://dev.meta.ai/"
        }
        return URL(string: page)!
    }

    /// In a conversation, changes need the user's approval, as with every other agent.
    func prepare(_ environment: inout [String: String]) {
        switch self {
        case .opencode: environment["OPENCODE_PERMISSION"] = #"{"bash":"ask","edit":"ask"}"#   // It asks for nothing by default.
        case .copilot: for key in ["COPILOT_ALLOW_ALL", "COPILOT_ASSISTED_APPROVAL"] { environment[key] = nil }
        case .muse: environment["MUSE_DISABLE_APPROVAL_JUDGE"] = "1"   // Otherwise its own model answers requests meant for the user.
        default: break
        }
    }

    public var name: String {
        switch self {
        case .claude: return "Claude Code"
        case .codex: return "Codex"
        case .gemini: return "Gemini CLI"
        case .antigravity: return "Antigravity"
        case .kimi: return "Kimi"
        case .deepseek: return "DeepSeek"
        case .opencode: return "OpenCode"
        case .copilot: return "GitHub Copilot"
        case .grok: return "Grok"
        case .muse: return "Muse Code"
        }
    }

    public var executable: String? {
        let paths = CLIAgentDiscovery.defaultSearchPaths().filter { $0.hasPrefix("/") }
        switch self {
        case .antigravity: return CLIAgentDiscovery.findExecutable("agy", in: paths)
        case .deepseek:
            // An unrelated remote shell is also called dsh.
            return (paths + ["/Applications/DeepSeek Harness.app/Contents/Resources/runtime/cli/bin"]).lazy
                .compactMap { CLIAgentDiscovery.findExecutable("dsh", in: [$0]) }
                .first { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path.lowercased().contains("deepseek") }
        default: return CLIAgentDiscovery.findExecutable(rawValue, in: paths)
        }
    }

    /// RPC transports negotiate session restoration on the wire. Codex takes the model in the protocol.
    func arguments(resuming id: UUID?, interactive: Bool, model: String? = nil, effort: String? = nil) -> [String] {
        switch (self, interactive) {
        case (.gemini, true): return ["--approval-mode=default", "--acp"] + Self.flag(model)
        case (.codex, true): return ["app-server", "--listen", "stdio://"]
        default: return arguments(resuming: id, model: model, effort: effort)
        }
    }

    static func flag(_ model: String?) -> [String] {
        guard let model = model?.trimmingCharacters(in: .whitespaces), !model.isEmpty, !model.hasPrefix("-") else { return [] }
        return ["--model", model]
    }

    /// Gemini CLI has no effort option.
    func effortFlag(_ effort: String?) -> [String] {
        guard let effort, AgentSession.validEffort(effort) else { return [] }
        switch self {
        case .claude: return ["--effort", effort]
        case .codex: return ["-c", "model_reasoning_effort=\"\(effort)\""]
        default: return []   // Gemini CLI has none. The others take it in the protocol.
        }
    }

    public func arguments(resuming id: UUID?, model: String? = nil, effort: String? = nil) -> [String] {
        let session = id?.uuidString.lowercased()
        switch self {
        case .claude:
            return ["--print", "--output-format", "stream-json", "--verbose", "--include-partial-messages",
                    "--input-format", "stream-json", "--permission-prompt-tool", "stdio", "--replay-user-messages"]
                + (session.map { ["--resume", $0] } ?? []) + Self.flag(model) + effortFlag(effort)
        case .antigravity, .kimi, .deepseek, .opencode, .muse: return ["acp"]
        case .copilot: return ["--acp"]
        case .grok: return ["agent", "stdio"]
        case .gemini:
            return ["--output-format", "stream-json"] + (session.map { ["--resume", $0] } ?? []) + Self.flag(model)
        case .codex:
            return ["exec"] + Self.flag(model) + effortFlag(effort) + (session.map { ["resume", "--json", $0] } ?? ["--json"]) + ["-"]
        }
    }

    public func terminalArguments(resuming id: UUID, named name: String? = nil, model: String? = nil, effort: String? = nil) -> [String] {
        let session = id.uuidString.lowercased()
        // The conversation keeps its own model and effort.
        switch self {
        case .antigravity: return ["--conversation", session]
        case .kimi: return ["--session", wireID(id)]
        case .deepseek: return ["tui", "--resume", session]
        case .opencode: return ["--session", name ?? session]
        case .copilot, .grok: return ["--resume", session]
        case .muse: return ["resume", session]
        default: break
        }
        // The shared Codex daemon can retain the thread's writer after /exit, blocking the next exec resume.
        return (self == .codex ? ["resume", "--no-alt-screen", "--no-daemon", session] : ["--resume", session]) + Self.flag(model) + effortFlag(effort)
    }

    /// Two tiers per CLI: an inexpensive model for routine work and a strong one for hard problems.
    /// Aliases follow each CLI. Any other model name can be typed.
    public var modelTiers: (economy: String, strong: String)? {
        switch self {
        case .claude: return ("haiku", "opus")
        case .gemini: return ("flash", "pro")
        default: return nil
        }
    }
}

public struct AgentEntry: Identifiable, Codable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case user, assistant, tool, failure, interrupted, terminal
    }

    public var id = UUID()
    public var kind: Kind
    public var text: String
    public var detail: String
    public var succeeded: Bool?
    /// Local entry references survive reloads, forks and repeated CLI tool identifiers.
    public internal(set) var parentTool: UUID?
    public enum ChildState: String, Codable, Sendable { case running, completed, failed, stopped }
    public internal(set) var childState: ChildState?
    public internal(set) var childTokens: Int?
    public internal(set) var childUSD: Double?
    public internal(set) var childResponse: String?
    public internal(set) var turnUsage: FleetUsage?

    public init(_ kind: Kind, _ text: String = "", detail: String = "", succeeded: Bool? = nil) {
        self.kind = kind
        self.text = text
        self.detail = detail
        self.succeeded = succeeded
    }
}

public struct AgentSession: Identifiable, Codable, Sendable {
    public let id: UUID
    public let worktreeId: String
    public let provider: NativeAgent
    public var remoteID: UUID?
    /// What the CLI itself calls this conversation, if that is not a UUID. Belongs to `remoteID`.
    public internal(set) var remoteName: String?
    public var claudeAccount: String?
    /// Chosen per conversation and applied from the next turn. `nil` uses the CLI's configured model.
    public var model: String?
    /// Reasoning effort, passed to the CLI as is. `nil` uses the CLI's own setting.
    public var effort: String?
    /// The Gemini login whose home holds this session. `nil` is the system login.
    public var geminiProfile: String?
    /// The Codex identity whose home holds this thread. `nil` is the system login without switching.
    public var codexProfile: String?
    /// Set for the shift of a position. Limits what the CLI may do, also when the user continues the conversation.
    public var duty: AgentDuty?
    /// Created only to warm up the CLI. Hidden from history until the first message.
    public var prepared: Bool?
    /// Claude Code reads and proposes a plan, but changes nothing until the user agrees.
    public var planning: Bool?
    /// How full the model's memory of this conversation is, as of the last answer.
    public var context: AgentContext?
    /// Set in a branch until its first message: where in `remoteID`, the original conversation, it goes on.
    public internal(set) var fork: String?
    /// Continues another conversation from an earlier point. That one stays as it is.
    public internal(set) var branched: Bool?
    var claudeThreadUSD: Double?
    var codexThreadTokens: Int?
    /// The agent's own to-do list, as it last reported it.
    public internal(set) var steps: [AgentStep]?
    public var entries: [AgentEntry] = []
    public var busy = false
    public var requireApproval: Bool?
    // Pin the reviewed project and revision, never the contents, to this turn.
    var memoryProject: String?
    var memoryRevision: Int?
    /// Digests of the shared memory and skills: pinned to this turn, and last told to the CLI's thread.
    var knowledge: String?
    var knowledgeSent: String?
    /// Steps of the skill this turn's message begins with, as they were when the user sent it.
    var skill: String?
    public private(set) var terminalOwner: Int32?

    static func validEffort(_ value: String) -> Bool {
        (1...20).contains(value.count) && value.allSatisfy { $0.isASCII && $0.isLowercase }
    }

    mutating func reserveTerminal() {
        busy = true
        terminalOwner = getpid()
    }

    public mutating func releaseTerminal() {
        busy = false
        terminalOwner = nil
    }

    public var title: String {
        let prompt = entries.first { $0.kind == .user }.map {
            let goal = AgentHandoff.originalGoal($0.text) ?? $0.text
            return ExternalSessions.title(IssueMention.short(AgentAttachments.readable(goal)))
        }
        return (branched == true ? "↳ " : "") + String((duty?.title ?? prompt ?? provider.name).prefix(48))
            .replacingOccurrences(of: "\n", with: " ")
    }

    /// The CLI's conversation, once it is this one's own.
    public var ownRemoteID: UUID? { fork == nil ? remoteID : nil }

    public init(worktreeId: String, provider: NativeAgent) {
        self.init(id: UUID(), worktreeId: worktreeId, provider: provider)
    }

    init(id: UUID, worktreeId: String, provider: NativeAgent) {
        self.id = id
        self.worktreeId = worktreeId
        self.provider = provider
    }

    public mutating func interrupt() {
        guard busy else { return }
        releaseTerminal()
        entries.append(AgentEntry(.interrupted))
    }
}

public struct AgentHistoryItem: Identifiable, Sendable {
    public let id: UUID
    public let provider: NativeAgent
    public let title: String
    public let updatedAt: Date
}

extension ToolulaDatabase {
    public func saveAgentSession(_ session: AgentSession) throws {
        try writeAgentSession(session, turn: nil)
    }

    /// Drops conversations that were prepared but never used: all of them, just one, or all but the one still being written.
    public func discardPreparedAgentSessions(only: UUID? = nil, keeping: UUID? = nil) throws {
        try db.run("""
            DELETE FROM agent_sessions WHERE json_extract(transcript,'$.prepared')=1
            AND (?1 IS NULL OR id=?1) AND (?2 IS NULL OR id<>?2)
            AND NOT EXISTS (SELECT 1 FROM agent_turns WHERE session_id=agent_sessions.id)
            """, [only.map { .text($0.uuidString) } ?? .null, keeping.map { .text($0.uuidString) } ?? .null])
    }

    /// Keep a stale editor or terminal from overwriting a worker's checkpoint.
    func writeAgentSession(_ session: AgentSession, turn: String?) throws {
        let json = String(decoding: try JSONEncoder().encode(session), as: UTF8.self)
        let changed = try db.run("""
        INSERT INTO agent_sessions (id, worktree_id, provider, title, updated_at, transcript)
        VALUES (?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET title = excluded.title, updated_at = excluded.updated_at,
          transcript = excluded.transcript WHERE worktree_id = excluded.worktree_id AND provider = excluded.provider
          AND NOT EXISTS (SELECT 1 FROM agent_reviews WHERE session_id=excluded.id AND provider_key IS NULL)
          AND (SELECT turn_id FROM agent_turns WHERE session_id = excluded.id) IS ?
        """, [.text(session.id.uuidString), .text(session.worktreeId), .text(session.provider.rawValue),
              .text(session.title), .double(Date().timeIntervalSince1970), .text(json), turn.map(SQLValue.text) ?? .null])
        guard changed == 1 else { throw AgentRunError.wrongSession }
    }

    /// Whether a conversation is stored, without reading its transcript.
    public func hasAgentSession(_ id: UUID, worktreeId: String) throws -> Bool {
        try !db.query("SELECT 1 FROM agent_sessions WHERE id = ? AND worktree_id = ?", [.text(id.uuidString), .text(worktreeId)]).isEmpty
    }

    public func agentSession(id: UUID, worktreeId: String) throws -> AgentSession? {
        guard let row = try db.query("""
            SELECT transcript, coalesce(t.turn_id, r.turn_id) AS turn_id FROM agent_sessions s
            LEFT JOIN agent_turns t ON t.session_id=s.id
            LEFT JOIN agent_reviews r ON r.session_id=s.id AND r.provider_key IS NULL
            WHERE s.id = ? AND worktree_id = ?
            """, [.text(id.uuidString), .text(worktreeId)]).first,
              let json = row.string("transcript") else { return nil }
        var session = try JSONDecoder().decode(AgentSession.self, from: Data(json.utf8))
        guard session.id == id, session.worktreeId == worktreeId else { return nil }
        // An open terminal owns this session even when another process reads it.
        if row.string("turn_id") == nil {
            if let pid = session.terminalOwner, pid > 0, kill(pid, 0) == 0 || errno == EPERM { return session }
            session.interrupt()
        }
        return session
    }

    public func agentHistory(worktreeId: String) throws -> [AgentHistoryItem] {
        try db.query("""
        SELECT id, provider, title, updated_at FROM agent_sessions WHERE worktree_id = ?
        AND json_extract(transcript,'$.prepared') IS NULL ORDER BY updated_at DESC
        """, [.text(worktreeId)]).compactMap { row in
            guard let id = row.string("id").flatMap(UUID.init(uuidString:)),
                  let provider = row.string("provider").flatMap(NativeAgent.init(rawValue:)),
                  let title = row.string("title") else { return nil }
            // Older versions flattened the first prompt and saved only 48 characters.
            // Recover the request from the transcript only for affected rows, without rewriting history.
            let legacy = title.contains("<pasted_content") || title.contains("://") ||
                title.hasPrefix("/Users/") || title.hasPrefix("~/") || title.hasPrefix("[Conversation context")
            let display = legacy ? (try? agentSession(id: id, worktreeId: worktreeId))?.title ?? title : title
            return AgentHistoryItem(id: id, provider: provider, title: display,
                                    updatedAt: Date(timeIntervalSince1970: row.double("updated_at") ?? 0))
        }
    }
}
