import Foundation
import Darwin

/// A pending turn references the last user entry. The prompt never travels on the worker command line.
public struct AgentRuntime: Sendable {
    public struct Active: Identifiable, Codable, Equatable, Sendable {
        public enum State: String, Codable, Sendable { case queued, running, stopping, awaitingApproval, waitingCredit }
        public let id: UUID
        public let worktreeId: String
        public let provider: NativeAgent
        public let title: String
        public let state: State
    }

    private let store: ToolulaDatabase
    var sql: SQLiteDB { store.db }
    public static let capacity = 2

    private let accounts: ClaudeAccounts
    public init(store: ToolulaDatabase) {
        self.store = store
        accounts = ClaudeAccounts(store)
    }

    init(store: ToolulaDatabase, vault: any ClaudeVault) {
        self.store = store
        accounts = ClaudeAccounts(store, vault: vault)
    }

    public func active() throws -> [Active] {
        try sql.query("""
            SELECT s.id,s.worktree_id,s.provider,s.title,t.owner_pid,t.cancel_requested,t.waiting_credit,
                EXISTS(SELECT 1 FROM agent_reviews r WHERE r.turn_id=t.turn_id AND r.decision IS NULL) AS pending
            FROM agent_turns t JOIN agent_sessions s ON s.id=t.session_id
            UNION ALL
            SELECT s.id,s.worktree_id,s.provider,s.title,NULL,0,0,1
            FROM agent_reviews r JOIN agent_sessions s ON s.id=r.session_id WHERE r.provider_key IS NULL
            """).compactMap { row in
            guard let id = row.string("id").flatMap(UUID.init(uuidString:)),
                  let worktree = row.string("worktree_id"),
                  let provider = row.string("provider").flatMap(NativeAgent.init(rawValue:)),
                  let title = row.string("title") else { return nil }
            let state: Active.State = row.bool("cancel_requested") ? .stopping :
                row.bool("pending") ? .awaitingApproval : (row.int("owner_pid") != nil ? .running : row.bool("waiting_credit") ? .waitingCredit : .queued)
            return Active(id: id, worktreeId: worktree, provider: provider, title: title, state: state)
        }
    }

    private func validateIdle(_ session: AgentSession) throws {
        guard !session.busy else { throw AgentRunError.wrongSession }
        if let stored = try store.agentSession(id: session.id, worktreeId: session.worktreeId) {
            guard !stored.busy, stored.provider == session.provider, stored.remoteID == session.remoteID,
                  stored.requireApproval == session.requireApproval,
                  stored.entries.count == session.entries.count,
                  stored.entries.last?.id == session.entries.last?.id ||
                    (stored.entries.last?.kind == .interrupted && session.entries.last?.kind == .interrupted &&
                     stored.entries.dropLast().last?.id == session.entries.dropLast().last?.id)
            else { throw AgentRunError.wrongSession }
        }
    }

    public func setConfirmation(_ required: Bool, for session: AgentSession) throws -> AgentSession {
        try sql.transaction {
            try validateIdle(session)
            var next = session
            next.requireApproval = required
            try store.saveAgentSession(next)
            return next
        }
    }

    public func reserveTerminal(_ session: AgentSession) throws -> AgentSession {
        try sql.transaction {
            try validateIdle(session)
            guard session.remoteID != nil else { throw AgentRunError.wrongSession }
            if let tree = try store.worktree(id: session.worktreeId),
               try store.gitCheckouts().contains(CheckoutIdentity(tree.path)) { throw GitIssue.busy }
            var next = session
            next.reserveTerminal()
            try store.saveAgentSession(next)
            return next
        }
    }

    /// Publishing the user entry and scheduling it are atomic. A failed launch leaves the draft intact.
    public func submit(_ session: AgentSession, prompt: String, requireApproval: Bool? = nil,
                       launch: (() throws -> Void)? = nil) throws -> AgentSession {
        try sql.transaction {
            try enqueue(session, prompt: prompt, requireApproval: requireApproval, launch: launch)
        }
    }

    /// The caller owns the transaction, allowing a Fleet to publish a whole batch together.
    func enqueue(_ session: AgentSession, prompt: String, requireApproval: Bool? = nil,
                 launch: (() throws -> Void)?) throws -> AgentSession {
        guard !session.busy, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw BotRuntime.Failure("Expected an idle conversation and a non-empty prompt.")
        }
        try validateIdle(session)
        var next = session
        let entry = AgentEntry(.user, prompt)
        next.entries.append(entry)
        next.busy = true
        next.requireApproval = requireApproval ?? session.requireApproval
        try store.saveAgentSession(next)
        if next.requireApproval == true {
            guard let tree = try store.worktree(id: session.worktreeId) else { throw AgentRunError.wrongSession }
            try sql.run("""
                INSERT INTO agent_reviews(id,session_id,turn_id,directory,tool,detail) VALUES (?,?,?,?,'',?)
                """, [.text(UUID().uuidString), .text(next.id.uuidString), .text(entry.id.uuidString),
                      .text(tree.path), .text(prompt)])
        } else {
            try schedule(next.id.uuidString, turn: entry.id.uuidString, launch: launch)
        }
        return next
    }

    public func cancel(_ id: UUID) throws {
        try sql.transaction {
            if let pending = try sql.query("SELECT * FROM agent_reviews WHERE session_id=? AND provider_key IS NULL",
                                           [.text(id.uuidString)]).first {
                try interrupt(pending)
                return
            }
            guard let row = try sql.query("SELECT * FROM agent_turns WHERE session_id=?", [.text(id.uuidString)]).first else { return }
            if row.int("owner_pid") == nil {
                try interrupt(row)
            } else {
                try sql.run("UPDATE agent_turns SET cancel_requested=1 WHERE session_id=?", [.text(id.uuidString)])
                try sql.run("DELETE FROM agent_reviews WHERE session_id=?", [.text(id.uuidString)])
            }
        }
    }

    func interrupt(_ row: SQLRow, declined: Bool = false) throws {
        guard let key = row.string("session_id"), let id = UUID(uuidString: key),
              let tree = try sql.query("SELECT worktree_id FROM agent_sessions WHERE id=?", [.text(key)]).first?.string("worktree_id"),
              var session = try store.agentSession(id: id, worktreeId: tree) else { throw AgentRunError.wrongSession }
        if declined {
            session.busy = false
            session.entries.append(AgentEntry(.interrupted, detail: "declined"))
        } else {
            session.interrupt()
        }
        try sql.run("DELETE FROM agent_reviews WHERE session_id=?", [.text(key)])
        try sql.run("DELETE FROM agent_turns WHERE session_id=?", [.text(key)])
        try store.saveAgentSession(session)
    }

    /// Never re-execute a partially applied turn. Only unclaimed submissions may be picked up.
    public func recover() throws {
        if try !sql.query("SELECT 1 FROM runtime_jobs WHERE owner_pid IS NOT NULL LIMIT 1").isEmpty {
            _ = try sql.transaction { try BotRuntime(store: store).recoverWorkers() }
        }
        let abandoned = try sql.query("SELECT * FROM agent_turns WHERE owner_pid IS NOT NULL").filter { row in
            guard let pid = row.int("owner_pid").flatMap(Int32.init(exactly:)), pid > 0 else { return true }
            return kill(pid, 0) != 0 && errno == ESRCH
        }
        for row in abandoned {
            guard let turn = row.string("turn_id") else { continue }
            try sql.transaction {
                if let current = try sql.query("SELECT * FROM agent_turns WHERE turn_id=?", [.text(turn)]).first {
                    try interrupt(current)
                }
            }
        }
    }

    public func resumeQueue() throws {
        try recover()
        let count = try eligibleTurns().count
        for _ in 0..<count { _ = try BotRuntime.launchHelper(action: "agent-drain") }
    }

    private struct Job {
        let key: String
        let directory: String
        let session: AgentSession
        let prompt: String
        let worker: String?
        let retrying: Bool
    }

    private func eligibleTurns() throws -> [SQLRow] {
        let queued = try sql.query("""
            SELECT t.turn_id,t.waiting_credit,s.id,s.worktree_id,w.path,f.id AS worker FROM agent_turns t
            JOIN agent_sessions s ON s.id=t.session_id JOIN worktrees w ON w.id=s.worktree_id
            LEFT JOIN fleet_workers f ON f.conversation_id=s.id
            WHERE t.owner_pid IS NULL AND (t.waiting_credit=0 OR \(ClaudeAccounts.readySQL)) ORDER BY t.rowid
            """)
        if queued.isEmpty { return [] }
        let count = try sql.query("SELECT COUNT(*) AS n FROM agent_turns WHERE owner_pid IS NOT NULL").first?.int("n") ?? 0
        var occupied = try store.occupiedCheckouts()
        return try Array(queued.filter { row in
            if let worker = row.string("worker"), try store.pausedFleet(worker: worker) { return false }
            guard let path = row.string("path") else { return false }
            return occupied.insert(CheckoutIdentity(path)).inserted
        }.prefix(max(0, Self.capacity - Int(count))))
    }

    private func claim() throws -> Job? {
        try recover()
        return try sql.transaction {
            guard let row = try eligibleTurns().first else { return nil }
            guard let id = row.string("id").flatMap(UUID.init(uuidString:)),
                  let tree = row.string("worktree_id"), let path = row.string("path"),
                  let turn = row.string("turn_id"),
                  let session = try store.agentSession(id: id, worktreeId: tree),
                  let entry = session.entries.last, entry.kind == .user, entry.id.uuidString == turn else {
                throw AgentRunError.wrongSession
            }
            try sql.run("UPDATE agent_turns SET owner_pid=? WHERE turn_id=?", [.int(Int64(getpid())), .text(turn)])
            return Job(key: turn, directory: path, session: session, prompt: entry.text, worker: row.string("worker"),
                       retrying: row.bool("waiting_credit"))
        }
    }

    private func cancelled(_ key: String) throws -> Bool {
        let row = try sql.query("SELECT cancel_requested FROM agent_turns WHERE turn_id=? AND owner_pid=?",
                                [.text(key), .int(Int64(getpid()))]).first
        return row?.bool("cancel_requested") ?? true
    }

    /// Concurrent drainers claim different worktrees. A silent CLI must also respond to Stop.
    public func drain(executable: String? = nil) async throws {
        while let job = try claim() {
            var session = job.session
            var turn = AgentTurn()
            let firstEntry = session.entries.count - 1
            func saveUsage() throws {
                guard let worker = job.worker else { return }
                let usage = turn.usage ?? FleetUsage(tokens: nil, bytes: session.entries[firstEntry...].reduce(0) {
                    $0 + $1.text.utf8.count + $1.detail.utf8.count
                })
                try store.meterUsage(usage, worker: worker, key: job.key)
            }
            var failure: String?
            do {
                guard let binary = executable ?? session.provider.executable else {
                    throw BotRuntime.Failure("CLI unavailable: \(session.provider.name)")
                }
                session.claudeAccount = nil
                let pool = session.provider == .claude ? try accounts.candidates(retrying: job.retrying) : []
                let attempts: [ClaudeAccount?] = pool.isEmpty ? [nil] : pool.map { $0 }
                for (index, account) in attempts.enumerated() {
                    let process = AgentProcess()
                    var environment: [String: String] = [:]
                    if let account {
                        environment = ClaudeAccounts.environment(account, value: try accounts.credential(for: account, retrying: job.retrying))
                        session.claudeAccount = account.label
                    }
                    do {
                        if try cancelled(job.key) { throw CancellationError() }
                        let events = try process.run(executable: binary, session: session, directory: job.directory, prompt: job.prompt,
                                                     database: sql, turn: job.key, claudeEnvironment: environment)
                        let watcher = Task {
                            while !Task.isCancelled {
                                if (try? cancelled(job.key)) == true { process.cancel(); return }
                                try await Task.sleep(for: .milliseconds(150))
                            }
                        }
                        defer { watcher.cancel() }
                        var lastSave = Date.distantPast
                        for try await event in events {
                            try turn.apply(event, to: &session)
                            if account != nil && session.entries.count == job.session.entries.count { continue }
                            if case .delta = event, Date().timeIntervalSince(lastSave) < 0.3 { continue }
                            lastSave = Date()
                            try sql.transaction {
                                if try cancelled(job.key) { throw CancellationError() }
                                try store.writeAgentSession(session, turn: job.key)
                                try saveUsage()
                            }
                        }
                        if !turn.finished || !turn.receivedID || turn.failure != nil { throw AgentRunError.incomplete }
                        if let account, account.depleted { try accounts.setDepleted(account.id, false) }
                        break
                    } catch ClaudeAccounts.Failure.balance {
                        await process.cancelAndWait()
                        guard let account else { throw ClaudeAccounts.Failure.balance }
                        try accounts.setDepleted(account.id, true)
                        session = job.session
                        turn = AgentTurn()
                        guard index + 1 < attempts.count, try !cancelled(job.key) else {
                            throw ClaudeAccounts.Failure.balance
                        }
                    } catch {
                        await process.cancelAndWait()
                        throw error
                    }
                }
            } catch {
                if case ClaudeAccounts.Failure.balance = error, session.provider == .claude,
                   try sql.transaction({
                       guard try accounts.autoResume(), try !cancelled(job.key) else { return false }
                       try store.writeAgentSession(job.session, turn: job.key)
                       try sql.run("UPDATE agent_turns SET owner_pid=NULL,waiting_credit=1 WHERE turn_id=?", [.text(job.key)])
                       return true
                   }) { continue }
                failure = turn.failure ?? error.localizedDescription
            }
            try sql.transaction {
                let stopped = try cancelled(job.key)
                guard try sql.run("DELETE FROM agent_turns WHERE turn_id=? AND owner_pid=?",
                                  [.text(job.key), .int(Int64(getpid()))]) == 1 else { return }
                try saveUsage()
                if stopped { session.interrupt() }
                else if let failure { session.entries.append(AgentEntry(.failure, failure)) }
                session.busy = false
                try store.saveAgentSession(session)
            }
            if try !sql.query("SELECT 1 FROM fleet_workers WHERE conversation_id=? LIMIT 1",
                              [.text(session.id.uuidString)]).isEmpty {
                try store.syncFleetSessions()
                try store.startFleetChecks()
            }
        }
    }
}
