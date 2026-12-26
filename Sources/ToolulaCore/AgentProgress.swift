import Foundation

/// One rolling observation per turn, separate from authored Fleet checkpoints.
/// A returned tool call says nothing about whether the task passed acceptance.
public struct AgentProgress: Codable, Equatable, Identifiable, Sendable {
    public enum State: String, Codable, Sendable {
        case running, waitingCredit, returned, failed, interrupted, cancelled, declined, transferred
    }
    public let id: String
    public let session: UUID
    public let provider: NativeAgent
    public let date: Date
    public let state: State
    public let lastResponse: String
    public let files: [String]
    public let succeeded: Int
    public let failed: Int
    public let unresolved: Int
    public let next: String

    init?(_ source: AgentSession, turn: String, state: State) {
        guard let start = source.entries.lastIndex(where: { $0.kind == .user && $0.id.uuidString == turn }) else { return nil }
        let entries = source.entries[start...]
        let tools = entries.filter { $0.kind == .tool && $0.compaction == nil }
        id = turn
        session = source.id
        provider = source.provider
        date = Date()
        self.state = state
        let text = entries.last(where: { $0.kind == .assistant })?.text ?? ""
        lastResponse = text.count > 900 ? String(text.prefix(420)) + " … " + text.suffix(460) : text
        succeeded = tools.filter { $0.succeeded == true }.count
        failed = tools.filter { $0.succeeded == false }.count
        unresolved = tools.count - succeeded - failed
        // Never copy command lines, output, patch hunks or terminal buffers.
        let writes = tools.filter { $0.succeeded == true }
        files = Array(AgentHandoff.editedFiles(writes).suffix(12)).map { AgentHandoff.clip($0, 180) }
        switch state {
        case .cancelled, .declined: next = "Stop. Await a new user request."
        case .transferred: next = "Follow the successor session."
        case .waitingCredit: next = "Wait for credit before continuing."
        case .returned: next = "Compare the diff and checks with the acceptance criteria. A reply is not verification."
        case .running: next = "Check live status before starting other work in this checkout."
        case .failed, .interrupted:
            next = "Inspect the last error, pending operations and current diff. Verify side effects before resuming unfinished work."
        }
    }
}

extension ToolulaDatabase {
    /// Called inside the same transaction as the transcript write.
    func observeProgress(_ session: AgentSession, turn: String, state: AgentProgress.State) throws {
        guard let progress = AgentProgress(session, turn: turn, state: state) else { return }
        let payload = String(decoding: try JSONEncoder().encode(progress), as: UTF8.self)
        try db.run("""
            INSERT INTO agent_progress(turn_id,session_id,worker_id,payload)
            VALUES(?,?,(SELECT id FROM fleet_workers WHERE conversation_id=? AND worktree_id=? LIMIT 1),?)
            ON CONFLICT(turn_id) DO UPDATE SET payload=excluded.payload
            WHERE session_id=excluded.session_id
            """, [.text(turn), .text(session.id.uuidString), .text(session.id.uuidString), .text(session.worktreeId), .text(payload)])
    }

    private func decodeProgress(_ row: SQLRow) throws -> AgentProgress {
        try JSONDecoder().decode(AgentProgress.self, from: Data((row.string("payload") ?? "").utf8))
    }

    public func agentProgress(session: UUID) throws -> [AgentProgress] {
        try db.query("SELECT payload FROM agent_progress WHERE session_id=? ORDER BY rowid DESC LIMIT 30",
                     [.text(session.uuidString)]).map(decodeProgress)
    }

    func workerProgress(_ id: String, limit: Int = 30) throws -> [AgentProgress] {
        try db.query("SELECT payload FROM agent_progress WHERE worker_id=? ORDER BY rowid DESC LIMIT ?",
                     [.text(id), .int(Int64(limit))]).map(decodeProgress)
    }

    public func latestFleetProgress() throws -> [String: AgentProgress] {
        var updates = [String: AgentProgress]()
        for row in try db.query("""
            SELECT worker_id,payload FROM agent_progress WHERE rowid IN
              (SELECT MAX(rowid) FROM agent_progress WHERE worker_id IS NOT NULL GROUP BY worker_id)
            """) {
            if let id = row.string("worker_id") { updates[id] = try decodeProgress(row) }
        }
        return updates
    }
}
