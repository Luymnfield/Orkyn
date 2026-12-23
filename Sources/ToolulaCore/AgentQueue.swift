import Foundation

/// Messages the user writes while an agent works. They wait for the end of the turn, or go into it.
extension AgentRuntime {
    public struct Queued: Identifiable, Equatable, Sendable {
        public let id: UUID
        public let text: String
        /// Meant for the running turn. Becomes an ordinary queued message if the turn ends first.
        public let steer: Bool
        /// The last turn failed or was stopped, so nothing is sent until the user says so.
        public let held: Bool
    }

    static let queueSchema = """
        CREATE TABLE IF NOT EXISTS agent_queue (
            id TEXT PRIMARY KEY,
            session_id TEXT NOT NULL REFERENCES agent_sessions(id) ON DELETE CASCADE,
            text TEXT NOT NULL,
            steer INTEGER NOT NULL DEFAULT 0,
            sent INTEGER NOT NULL DEFAULT 0,
            held INTEGER NOT NULL DEFAULT 0
        );
        CREATE INDEX IF NOT EXISTS idx_agent_queue ON agent_queue(session_id);
        """

    public func queue(_ session: UUID) throws -> [Queued] {
        try sql.query("SELECT * FROM agent_queue WHERE session_id=? ORDER BY rowid", [.text(session.uuidString)]).compactMap { row in
            guard let id = row.string("id").flatMap(UUID.init(uuidString:)), let text = row.string("text") else { return nil }
            return Queued(id: id, text: text, steer: row.bool("steer"), held: row.bool("held"))
        }
    }

    @discardableResult
    public func addToQueue(_ session: UUID, text: String, steer: Bool = false) throws -> UUID {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines), id = UUID()
        guard !words.isEmpty else { throw BotRuntime.Failure("Expected a non-empty message.") }
        try sql.run("INSERT INTO agent_queue(id,session_id,text,steer) VALUES (?,?,?,?)",
                    [.text(id.uuidString), .text(session.uuidString), .text(words), .int(steer ? 1 : 0)])
        AgentSignal.post(session)
        return id
    }

    /// Takes a message back. Nil when the agent already has it.
    public func takeFromQueue(_ id: UUID) throws -> String? {
        try sql.transaction {
            guard let text = try sql.query("SELECT text FROM agent_queue WHERE id=? AND sent=0", [.text(id.uuidString)]).first?.string("text") else { return nil }
            try sql.run("DELETE FROM agent_queue WHERE id=?", [.text(id.uuidString)])
            return text
        }
    }

    public func steer(_ id: UUID) throws {
        try sql.run("UPDATE agent_queue SET steer=1 WHERE id=? AND sent=0", [.text(id.uuidString)])
    }

    /// Sends what was held back after a failure or a stop.
    public func releaseQueue(_ session: UUID) throws {
        try sql.transaction { _ = try deliver(session.uuidString, force: true) }
        AgentSignal.post(session)
    }

    /// Whether a message of this conversation still has to be sent by itself.
    func queueWaits(_ session: UUID) throws -> Bool {
        try !sql.query("SELECT 1 FROM agent_queue WHERE session_id=? AND held=0 LIMIT 1", [.text(session.uuidString)]).isEmpty
    }

    /// Starts the next message of every conversation that has become idle.
    func deliverQueues() throws {
        let waiting = """
            SELECT DISTINCT q.session_id FROM agent_queue q WHERE q.held=0
              AND NOT EXISTS (SELECT 1 FROM agent_turns t WHERE t.session_id=q.session_id)
              AND NOT EXISTS (SELECT 1 FROM agent_reviews r WHERE r.session_id=q.session_id AND r.provider_key IS NULL)
            """
        for key in try sql.query(waiting).compactMap({ $0.string("session_id") }) {
            if try sql.transaction({ try deliver(key, force: false) }) { UUID(uuidString: key).map(AgentSignal.post) }
        }
    }

    /// The message leaves the queue in the same transaction that starts its turn, so it is never sent twice.
    private func deliver(_ key: String, force: Bool) throws -> Bool {
        guard let id = UUID(uuidString: key),
              let tree = try sql.query("SELECT worktree_id FROM agent_sessions WHERE id=?", [.text(key)]).first?.string("worktree_id"),
              let session = try database.agentSession(id: id, worktreeId: tree), !session.busy else { return false }
        if let last = session.entries.last {
            // Out of quota: the conversation goes on with another CLI, and so do its messages.
            if let (_, next) = AgentRelay.relayed(last) {
                try sql.run("UPDATE agent_queue SET session_id=?,steer=0,sent=0 WHERE session_id=?", [.text(next.uuidString), .text(key)])
                return false
            }
            if !force, last.kind == .failure || last.kind == .interrupted {
                try sql.run("UPDATE agent_queue SET held=1,steer=0,sent=0 WHERE session_id=?", [.text(key)])
                return false
            }
        }
        guard let row = try sql.query("SELECT id,text FROM agent_queue WHERE session_id=? ORDER BY rowid LIMIT 1", [.text(key)]).first,
              let message = row.string("id"), let text = row.string("text") else { return false }
        _ = try enqueue(session, prompt: text, launch: {})
        try sql.run("DELETE FROM agent_queue WHERE id=?", [.text(message)])
        try sql.run("UPDATE agent_queue SET held=0,steer=0,sent=0 WHERE session_id=?", [.text(key)])
        return true
    }
}

extension NativeAgent {
    /// Whether the CLI accepts a message while it works. The others only take the next turn.
    public var steers: Bool { self == .claude || self == .codex }
}

extension AgentEntry {
    /// Marks what the user added to a running turn. It does not begin a turn.
    static let steered = "steered"
    public var isSteered: Bool { kind == .user && detail == Self.steered }
}

/// A question of Claude Code to the user.
public struct AgentQuestion: Equatable, Sendable {
    public struct Option: Equatable, Sendable {
        public let label: String
        public let detail: String
    }
    /// The full text. Answers refer to it.
    public let question: String
    public let header: String
    public let options: [Option]
    public let multiple: Bool

    static func parse(_ input: AgentJSON) -> [AgentQuestion]? {
        guard let items = input["questions"] as? [AgentJSON], !items.isEmpty else { return nil }
        let list = items.compactMap { item -> AgentQuestion? in
            guard let question = item["question"] as? String, !question.isEmpty else { return nil }
            let options = (item["options"] as? [AgentJSON] ?? []).compactMap { option in
                (option["label"] as? String).map { Option(label: $0, detail: option["description"] as? String ?? "") }
            }
            return AgentQuestion(question: question, header: item["header"] as? String ?? "", options: options, multiple: item["multiSelect"] as? Bool ?? false)
        }
        return list.count == items.count ? list : nil
    }

    /// The form in which `decide` takes the answers.
    public static func encode(_ answers: [String: String]) -> String {
        (try? JSONEncoder().encode(answers)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }
}

/// Claude Code's tools that put something to the user and need more than a yes or no.
enum ClaudeDialog {
    static let question = "AskUserQuestion", plan = "ExitPlanMode", tools = [question, plan, "EnterPlanMode"]

    static func reply(_ tool: String, input: AgentJSON, allow: Bool, answer: String?) -> AgentJSON {
        let words = answer?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard allow else {
            // Claude ignores feedback that reads like an error of the tool, so it says whose words these are.
            let subject = tool == question ? "The user does not want to answer these questions." : "The user reviewed this and does not want to proceed with it yet."
            return ["behavior": "deny", "message": words.isEmpty ? subject + " Ask what they want instead, or end your turn." :
                        subject + " To tell you how to proceed, the user wrote:\n" + words]
        }
        var updated = input
        if tool == question { updated["answers"] = (try? JSONDecoder().decode([String: String].self, from: Data(words.utf8))) ?? [:] }
        return ["behavior": "allow", "updatedInput": updated]
    }
}

extension AgentRuntime.Review {
    private var claudeInput: AgentJSON? {
        guard provider == .claude, ClaudeDialog.tools.contains(tool) else { return nil }
        return try? JSONSerialization.jsonObject(with: Data(detail.utf8)) as? AgentJSON
    }
    public var questions: [AgentQuestion]? { tool == ClaudeDialog.question ? claudeInput.flatMap(AgentQuestion.parse) : nil }
    public var plan: String? { tool == ClaudeDialog.plan ? claudeInput?["plan"] as? String : nil }
}

/// Keeps the Mac from sleeping while a turn makes progress. The system ends it if the process dies.
final class AwakeHold: @unchecked Sendable {
    private let lock = NSLock()
    private var activity: NSObjectProtocol?

    func set(_ on: Bool) {
        lock.lock()
        defer { lock.unlock() }
        if on, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: .idleSystemSleepDisabled, reason: "Orkyn agent task")
        } else if !on, let held = activity {
            ProcessInfo.processInfo.endActivity(held)
            activity = nil
        }
    }

    deinit { if let activity { ProcessInfo.processInfo.endActivity(activity) } }
}

extension ToolulaDatabase {
    /// Stored here because the helpers that run the tasks need it, also when the app is closed.
    public func keepsAwake() throws -> Bool {
        try db.query("SELECT keep_awake FROM agent_limits WHERE id=1").first?.bool("keep_awake") ?? true
    }

    public func setKeepsAwake(_ on: Bool) throws {
        try db.run("INSERT INTO agent_limits(id,capacity,keep_awake) VALUES (1,?,?) ON CONFLICT(id) DO UPDATE SET keep_awake=excluded.keep_awake",
                   [.int(Int64(AgentRuntime.defaultCapacity)), .int(on ? 1 : 0)])
    }
}
