import Foundation
import Darwin

/// A single reader owns both directions of the provider stream. Only decisions and
/// presentation data cross the database boundary, never reusable authorization rules.
final class AgentPermissionChannel {
    private let sql: SQLiteDB
    private var turn: String
    let directory: String
    private let writer: FileHandle
    private var pending: [String: (Bool, String?) -> AgentJSON] = [:]
    /// Writes a message into the running turn. False while the CLI cannot take one yet.
    var steer: ((UUID, String) throws -> Bool)?
    /// Sent into the turn, not confirmed by the CLI yet.
    var unread: [UUID: String] = [:]
    /// Claude has begun this turn.
    var begun = false
    private var seen = Set<String>()
    private let writes = Writes()

    /// Large frames, written in order on another thread.
    private final class Writes: @unchecked Sendable {
        private let queue = DispatchQueue(label: "agent-writes", qos: .userInitiated), lock = NSLock()
        private var count = 0
        var waiting: Bool { lock.withLock { count > 0 } }
        func add(_ write: @escaping @Sendable () -> Void) {
            lock.withLock { count += 1 }
            queue.async { write(); self.lock.withLock { self.count -= 1 } }
        }
    }
    private(set) var closed = false
    /// The CLI outlives this turn, so finishing must not close its stdin.
    private var keepsWriter = false
    /// Claude starts another turn by itself when a background task ends.
    var hasBackgroundTasks = false
    /// Nobody is there to answer, so everything that is not allowed in advance is refused.
    var unattended = false
    /// Records of earlier conversations that this one was given. Reading them needs no approval.
    var records: Set<String> = []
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
        unread.removeAll()
        begun = false
    }

    static func pretty(_ input: Any) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: input, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }

    func send(_ frame: AgentJSON) throws {
        guard !closed else { throw AgentRunError.incomplete }
        let data = try JSONSerialization.data(withJSONObject: frame) + Data([10])
        // A picture does not fit into the pipe. Waiting here could block both sides, because this thread also reads.
        guard data.count > 32 * 1024 || writes.waiting else { return try writer.write(contentsOf: data) }
        writes.add { [writer] in try? writer.write(contentsOf: data) }
    }

    func finish() throws {
        guard !closed else { return }
        closed = true
        pending.removeAll()
        try sql.run("DELETE FROM agent_reviews WHERE turn_id=?", [.text(turn)])
        guard !keepsWriter else { return }
        if writes.waiting { writes.add { [writer] in try? writer.close() } } else { try writer.close() }
    }

    func withdraw(_ key: String) throws {
        pending[key] = nil
        try sql.run("DELETE FROM agent_reviews WHERE turn_id=? AND provider_key=?", [.text(turn), .text(key)])
    }

    func request(_ key: String, tool: String, detail: String, context: String,
                 allow: AgentJSON, deny: AgentJSON) throws {
        try request(key, tool: tool, detail: detail, context: context) { yes, _ in yes ? allow : deny }
    }

    func request(_ key: String, tool: String, detail: String, context: String, reply: @escaping (Bool, String?) -> AgentJSON) throws {
        guard !closed, !key.isEmpty, !key.hasPrefix(AgentRuntime.toolKey), !key.utf8.contains(0), seen.insert(key).inserted,
              !tool.isEmpty, !detail.isEmpty else { throw AgentRunError.incomplete }
        guard try sql.run("""
            INSERT INTO agent_reviews(id,session_id,turn_id,provider_key,directory,tool,detail,context)
            SELECT ?,session_id,turn_id,?,?,?,?,? FROM agent_turns
            WHERE turn_id=? AND owner_pid=? AND cancel_requested=0
            """, [.text(UUID().uuidString), .text(key), .text(directory), .text(tool), .text(detail), .text(context),
                  .text(turn), .int(Int64(getpid()))]) == 1 else { throw CancellationError() }
        pending[key] = reply
    }

    /// Prioritize an already-readable withdrawal or end-of-turn frame over a UI decision.
    func waitForOutput(_ reader: FileHandle) throws {
        while !closed, !pending.isEmpty || steer != nil {
            var fd = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
            let count = poll(&fd, 1, 150)
            if count > 0 {
                // Activity on another tool must not starve an already displayed request.
                if ProcessInfo.processInfo.systemUptime - lastDecisionCheck > 0.3 {
                    try attend()
                }
                return
            }
            if count < 0 {
                if errno == EINTR { continue }
                throw AgentRunError.incomplete
            }
            try attend()
        }
    }

    private func attend() throws {
        lastDecisionCheck = ProcessInfo.processInfo.systemUptime
        if !pending.isEmpty { try sendDecisions() }
        guard let steer else { return }
        for row in try sql.query("""
            SELECT q.id,q.text FROM agent_queue q JOIN agent_turns t ON t.session_id=q.session_id
            WHERE t.turn_id=? AND t.cancel_requested=0 AND q.steer=1 AND q.sent=0 ORDER BY q.rowid
            """, [.text(turn)]) {
            guard let key = row.string("id"), let id = UUID(uuidString: key), let text = row.string("text") else { continue }
            // Marked first, so that nothing sends it twice.
            guard try sql.run("UPDATE agent_queue SET sent=1 WHERE id=? AND sent=0", [.text(key)]) == 1 else { continue }
            unread[id] = text
            // The conversation shows what the user wrote.
            let steps = unattended ? nil : SharedKnowledge().picked(in: text)
            if try !steer(id, steps.map { SharedKnowledge.request(text, steps: $0) } ?? text) { try unsteer(id) }
        }
    }

    /// The CLI could not take it. It waits for the next turn, or for the next attempt.
    func unsteer(_ id: UUID, giveUp: Bool = false) throws {
        unread[id] = nil
        try sql.run("UPDATE agent_queue SET sent=0,steer=? WHERE id=?", [.int(giveUp ? 0 : 1), .text(id.uuidString)])
    }

    func sendDecisions() throws {
        let rows = try sql.query("""
            SELECT id,provider_key,decision,answer FROM agent_reviews WHERE turn_id=? AND decision IS NOT NULL AND provider_key NOT LIKE '\(AgentRuntime.toolKey)%'
            """, [.text(turn)])
        for row in rows {
            guard let key = row.string("provider_key"), let reply = pending.removeValue(forKey: key),
                  let id = row.string("id") else { throw AgentRunError.wrongSession }
            guard try sql.run("DELETE FROM agent_reviews WHERE id=?", [.text(id)]) == 1 else { throw CancellationError() }
            try send(reply(row.bool("decision"), row.string("answer")))
        }
    }
}
