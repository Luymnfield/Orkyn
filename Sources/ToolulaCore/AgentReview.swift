import Foundation

extension AgentRuntime {
    public struct Review: Codable, Identifiable, Equatable, Sendable {
        public let id: UUID
        public let sessionId: UUID
        public let provider: NativeAgent
        public let directory: String
        public let tool: String
        public let context: String
        public let detail: String
        /// Asked by one of Orkyn's own tools.
        public var own: Bool?
    }

    public func reviews() throws -> [Review] {
        try sql.query("""
            SELECT r.*,s.provider FROM agent_reviews r JOIN agent_sessions s ON r.session_id=s.id
            WHERE r.decision IS NULL ORDER BY r.rowid
            """).compactMap { row in
            guard let id = row.string("id").flatMap(UUID.init(uuidString:)),
                  let session = row.string("session_id").flatMap(UUID.init(uuidString:)),
                  let provider = row.string("provider").flatMap(NativeAgent.init(rawValue:)),
                  let dir = row.string("directory"), let tool = row.string("tool"),
                  let detail = row.string("detail") else { return nil }
            return Review(id: id, sessionId: session, provider: provider, directory: dir, tool: tool,
                          context: row.string("context") ?? "", detail: detail,
                          own: row.string("provider_key")?.hasPrefix(Self.toolKey) == true)
        }
    }

    /// The public UUID is unique even if a provider reuses its own wire request key.
    /// `answer` carries the user's words: answers to questions, or feedback on a plan.
    public func decide(_ request: UUID, allow: Bool, answer: String? = nil, launch: (() throws -> Void)? = nil) throws {
        try sql.transaction {
            let key = SQLValue.text(request.uuidString)
            guard let row = try sql.query("""
                SELECT r.*,s.worktree_id,s.provider,w.path FROM agent_reviews r JOIN agent_sessions s ON s.id=r.session_id
                JOIN worktrees w ON w.id=s.worktree_id WHERE r.id=? AND r.decision IS NULL
                """, [key]).first, let session = row.string("session_id"), let turn = row.string("turn_id"),
                  !allow || row.string("directory") == row.string("path") else { throw AgentRunError.wrongSession }
            if let wire = row.string("provider_key") {
                if allow, answer == nil, row.string("provider") == NativeAgent.claude.rawValue, row.string("tool") == ClaudeDialog.question, !wire.hasPrefix(Self.toolKey) {
                    throw BotRuntime.Failure("This question needs an answer. Open the conversation in Orkyn.")
                }
                guard try sql.run("""
                    UPDATE agent_reviews SET decision=?,answer=? WHERE id=? AND EXISTS
                      (SELECT 1 FROM agent_turns WHERE turn_id=? AND cancel_requested=0 AND owner_pid IS NOT NULL)
                    """, [.int(allow ? 1 : 0), answer.map(SQLValue.text) ?? .null, key, .text(turn)]) == 1 else { throw AgentRunError.wrongSession }
            } else if allow {
                try sql.run("DELETE FROM agent_reviews WHERE id=?", [key])
                try schedule(session, turn: turn, launch: launch)
            } else {
                try interrupt(row, declined: true)
            }
        }
    }

    func schedule(_ session: String, turn: String, launch: (() throws -> Void)?) throws {
        try sql.run("INSERT INTO agent_turns(session_id,turn_id) VALUES (?,?)", [.text(session), .text(turn)])
        if let launch { try launch() } else { _ = try BotRuntime.launchHelper(action: "agent-drain") }
    }
}
