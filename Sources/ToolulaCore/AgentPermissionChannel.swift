import Foundation
import Darwin

/// A single reader owns both directions of the provider stream. Only decisions and
/// presentation data cross the database boundary, never reusable authorization rules.
final class AgentPermissionChannel {
    private let sql: SQLiteDB
    private var turn: String
    let directory: String
    private let writer: FileHandle
    private var pending: [String: (allow: AgentJSON, deny: AgentJSON)] = [:]
    private var seen = Set<String>()
    private(set) var closed = false
    /// The CLI outlives this turn, so finishing must not close its stdin.
    private var keepsWriter = false
    /// Claude starts another turn by itself when a background task ends.
    var hasBackgroundTasks = false
    /// Nobody is there to answer, so everything that is not allowed in advance is refused.
    var unattended = false
    private var lastDecisionCheck = ProcessInfo.processInfo.systemUptime

    init(sql: SQLiteDB, turn: String, directory: String, writer: FileHandle) {
        self.sql = sql
        self.turn = turn
        self.directory = directory
        self.writer = writer
    }

    func attach(turn: String, keepsWriter: Bool) {
        self.turn = turn
        self.keepsWriter = keepsWriter
        closed = false
        pending.removeAll()
        seen.removeAll()
    }

    static func pretty(_ input: Any) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: input, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }

    func send(_ frame: AgentJSON) throws {
        guard !closed else { throw AgentRunError.incomplete }
        try writer.write(contentsOf: JSONSerialization.data(withJSONObject: frame) + Data([10]))
    }

    func finish() throws {
        guard !closed else { return }
        closed = true
        pending.removeAll()
        try sql.run("DELETE FROM agent_reviews WHERE turn_id=?", [.text(turn)])
        if !keepsWriter { try writer.close() }
    }

    func withdraw(_ key: String) throws {
        pending[key] = nil
        try sql.run("DELETE FROM agent_reviews WHERE turn_id=? AND provider_key=?", [.text(turn), .text(key)])
    }

    func request(_ key: String, tool: String, detail: String, context: String,
                 allow: AgentJSON, deny: AgentJSON) throws {
        guard !closed, !key.isEmpty, !key.hasPrefix(AgentRuntime.toolKey), !key.utf8.contains(0), seen.insert(key).inserted,
              !tool.isEmpty, !detail.isEmpty else { throw AgentRunError.incomplete }
        guard try sql.run("""
            INSERT INTO agent_reviews(id,session_id,turn_id,provider_key,directory,tool,detail,context)
            SELECT ?,session_id,turn_id,?,?,?,?,? FROM agent_turns
            WHERE turn_id=? AND owner_pid=? AND cancel_requested=0
            """, [.text(UUID().uuidString), .text(key), .text(directory), .text(tool), .text(detail), .text(context),
                  .text(turn), .int(Int64(getpid()))]) == 1 else { throw CancellationError() }
        pending[key] = (allow, deny)
    }

    /// Prioritize an already-readable withdrawal or end-of-turn frame over a UI decision.
    func waitForOutput(_ reader: FileHandle) throws {
        while !pending.isEmpty {
            var fd = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
            let count = poll(&fd, 1, 150)
            if count > 0 {
                // Activity on another tool must not starve an already displayed request.
                if ProcessInfo.processInfo.systemUptime - lastDecisionCheck > 0.3 {
                    try sendDecisions()
                }
                return
            }
            if count < 0 {
                if errno == EINTR { continue }
                throw AgentRunError.incomplete
            }
            try sendDecisions()
        }
    }

    func sendDecisions() throws {
        lastDecisionCheck = ProcessInfo.processInfo.systemUptime
        let rows = try sql.query("""
            SELECT id,provider_key,decision FROM agent_reviews WHERE turn_id=? AND decision IS NOT NULL AND provider_key NOT LIKE '\(AgentRuntime.toolKey)%'
            """, [.text(turn)])
        for row in rows {
            guard let key = row.string("provider_key"), let answers = pending.removeValue(forKey: key),
                  let id = row.string("id") else { throw AgentRunError.wrongSession }
            guard try sql.run("DELETE FROM agent_reviews WHERE id=?", [.text(id)]) == 1 else { throw CancellationError() }
            try send(row.bool("decision") ? answers.allow : answers.deny)
        }
    }
}
