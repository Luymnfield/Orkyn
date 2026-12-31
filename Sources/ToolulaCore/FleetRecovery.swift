import Foundation

public struct FleetRecoveryRecord: Codable, Equatable, Identifiable, Sendable {
    public let workerId: String
    public let hop: Int
    public let sourceSession: UUID
    public let sourceTurn: String
    public let sourceProvider: NativeAgent?
    public let target: NativeAgent
    public let reason: String
    public let successor: UUID?
    public let successorTurn: String?
    public let error: String?
    public let createdAt: Date

    public var reasonLabel: String {
        switch reason {
        case "quota": return String(localized: "额度耗尽")
        case "worker-exit": return String(localized: "执行器异常退出")
        case "cli-exit": return String(localized: "进程提前退出")
        default: return reason
        }
    }

    public var id: String { "\(workerId)#\(hop)" }
}

extension ToolulaDatabase {
    /// Durable multi-hop recovery log per worker. Each failing turn can schedule
    /// at most one hop, each hop number is unique, and a provider is never targeted twice.
    static let recoverySchema = """
        CREATE TRIGGER IF NOT EXISTS guard_fleet_recovery AFTER INSERT ON agent_reviews
        WHEN NEW.provider_key IS NOT NULL
        BEGIN UPDATE agent_turns SET reviewed=1 WHERE turn_id=NEW.turn_id; END;
        CREATE TABLE IF NOT EXISTS fleet_recoveries (
            worker_id TEXT NOT NULL REFERENCES fleet_workers(id) ON DELETE CASCADE,
            hop INTEGER NOT NULL,
            source_session TEXT NOT NULL,
            source_turn TEXT NOT NULL,
            source_provider TEXT NOT NULL DEFAULT '',
            target TEXT NOT NULL,
            reason TEXT NOT NULL,
            successor TEXT,
            successor_turn TEXT UNIQUE,
            error TEXT,
            created_at REAL NOT NULL DEFAULT 0,
            PRIMARY KEY(worker_id, hop),
            UNIQUE(worker_id, source_turn, target),
            UNIQUE(worker_id, target)
        );
        """

    static let memoryDismissedSchema = """
        CREATE TABLE IF NOT EXISTS project_memory_dismissed (
            project_id TEXT NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
            fingerprint TEXT NOT NULL,
            dismissed_at REAL NOT NULL,
            PRIMARY KEY(project_id, fingerprint)
        );
        """

    func migrateRecoveriesToMultiHop() throws {
        guard try db.query("SELECT 1 FROM pragma_table_info('fleet_recoveries') WHERE name='hop'").isEmpty else {
            return
        }
        try db.exec("""
            CREATE TABLE fleet_recoveries_v2 (
                worker_id TEXT NOT NULL REFERENCES fleet_workers(id) ON DELETE CASCADE,
                hop INTEGER NOT NULL,
                source_session TEXT NOT NULL,
                source_turn TEXT NOT NULL,
                source_provider TEXT NOT NULL DEFAULT '',
                target TEXT NOT NULL,
                reason TEXT NOT NULL,
                successor TEXT,
                successor_turn TEXT UNIQUE,
                error TEXT,
                created_at REAL NOT NULL DEFAULT 0,
                PRIMARY KEY(worker_id, hop),
                UNIQUE(worker_id, source_turn, target),
                UNIQUE(worker_id, target)
            );
            INSERT INTO fleet_recoveries_v2(
                worker_id, hop, source_session, source_turn, source_provider,
                target, reason, successor, successor_turn, error, created_at
            )
            SELECT
                f.worker_id, 1, f.source_session, f.source_turn,
                COALESCE((SELECT provider FROM agent_sessions WHERE id=f.source_session), ''),
                f.target, f.reason, f.successor, f.successor_turn, f.error,
                COALESCE((SELECT created_at FROM agent_mailbox WHERE id='recovery_' || f.source_turn), 0)
            FROM fleet_recoveries f;
            DROP TABLE fleet_recoveries;
            ALTER TABLE fleet_recoveries_v2 RENAME TO fleet_recoveries;
            """)
    }

    public func setFleetBackup(_ provider: NativeAgent?, for plan: FleetPlan) throws {
        try setFleetBackupChain(provider.map { [$0] } ?? [], for: plan)
    }

    public func setFleetBackupChain(_ chain: [NativeAgent], for plan: FleetPlan) throws {
        guard Set(chain).count == chain.count,
              !chain.contains(plan.provider),
              chain.count <= FleetPlan.maxBackups else { throw FleetPlanError.malformed }
        try db.transaction {
            guard try fleetPlan(runId: plan.id) == plan else { throw FleetPlanError.stale }
            guard chain != plan.backupChain else { return }
            var updated = plan
            updated.setBackupChain(chain)
            let json = String(decoding: try JSONEncoder().encode(updated), as: UTF8.self)
            try db.run("UPDATE fleet_plans SET payload=? WHERE run_id=?", [.text(json), .text(plan.id)])
            try db.run("""
                DELETE FROM fleet_recoveries WHERE successor IS NULL AND error IS NULL AND worker_id IN
                    (SELECT id FROM fleet_workers WHERE run_id=?)
                """, [.text(plan.id)])
        }
    }

    public func fleetRecoveries(runId: String? = nil) throws -> [FleetRecoveryRecord] {
        let rows: [SQLRow]
        if let runId {
            rows = try db.query("""
                SELECT f.* FROM fleet_recoveries f JOIN fleet_workers w ON w.id=f.worker_id
                WHERE w.run_id=? ORDER BY f.worker_id, f.hop
                """, [.text(runId)])
        } else {
            rows = try db.query("SELECT * FROM fleet_recoveries ORDER BY worker_id, hop")
        }
        return rows.compactMap { row in
            guard let workerId = row.string("worker_id"),
                  let hop = row.int("hop").map(Int.init),
                  let sourceSession = row.string("source_session").flatMap(UUID.init(uuidString:)),
                  let sourceTurn = row.string("source_turn"),
                  let target = row.string("target").flatMap(NativeAgent.init(rawValue:)),
                  let reason = row.string("reason") else { return nil }
            let sourceProvider = row.string("source_provider").flatMap { $0.isEmpty ? nil : NativeAgent(rawValue: $0) }
            let successor = row.string("successor").flatMap(UUID.init(uuidString:))
            let createdAt = row.date("created_at") ?? Date(timeIntervalSince1970: 0)
            return FleetRecoveryRecord(
                workerId: workerId, hop: hop, sourceSession: sourceSession, sourceTurn: sourceTurn,
                sourceProvider: sourceProvider, target: target, reason: reason,
                successor: successor, successorTurn: row.string("successor_turn"),
                error: row.string("error"), createdAt: createdAt
            )
        }
    }

    public func latestFleetRecoveries() throws -> [String: [FleetRecoveryRecord]] {
        Dictionary(grouping: try fleetRecoveries(), by: \.workerId)
    }

    /// The caller still owns the failing turn. Never schedule on a user cancellation,
    /// a permission boundary, an ambiguous tool result or a superseded conversation.
    func requestFleetRecovery(_ session: AgentSession, turn: String, reason: String) throws {
        let sid = session.id.uuidString
        guard session.duty == nil, session.planning != true,
              let row = try db.query("""
              SELECT w.id,w.run_id FROM agent_turns t JOIN fleet_workers w ON w.conversation_id=t.session_id
              JOIN fleet_runs r ON r.id=w.run_id
              WHERE t.turn_id=? AND t.session_id=? AND t.cancel_requested=0 AND t.reviewed=0
                AND w.status NOT IN ('merged','discarded') AND r.status IN ('running','needs-review')
                AND NOT EXISTS (SELECT 1 FROM agent_queue q WHERE q.session_id=t.session_id)
                AND NOT EXISTS (SELECT 1 FROM agent_reviews a WHERE a.turn_id=t.turn_id)
              """, [.text(turn), .text(sid)]).first, let worker = row.string("id"), let run = row.string("run_id"),
              let plan = try fleetPlan(runId: run),
              try !autonomyPaused(), try !fleetMeter(plan).paused,
              let snapshot = AgentProgress(session, turn: turn, state: .failed), snapshot.unresolved == 0 else { return }
        let chain = plan.backupChain
        guard !chain.isEmpty else { return }
        let existing = try db.query("SELECT hop,source_turn,source_provider,target FROM fleet_recoveries WHERE worker_id=?",
                                    [.text(worker)])
        guard !existing.contains(where: { $0.string("source_turn") == turn }),
              existing.count < chain.count else { return }
        var tried: Set<NativeAgent> = [plan.provider, session.provider]
        for prior in existing {
            if let s = prior.string("source_provider").flatMap(NativeAgent.init(rawValue:)) { tried.insert(s) }
            if let t = prior.string("target").flatMap(NativeAgent.init(rawValue:)) { tried.insert(t) }
        }
        guard let target = chain.first(where: { !tried.contains($0) }) else { return }
        let hop = (existing.compactMap { $0.int("hop") }.max().map(Int.init) ?? 0) + 1
        try db.run("""
            INSERT OR IGNORE INTO fleet_recoveries(
                worker_id,hop,source_session,source_turn,source_provider,target,reason,created_at
            ) VALUES(?,?,?,?,?,?,?,?)
            """, [.text(worker), .int(Int64(hop)), .text(sid), .text(turn), .text(session.provider.rawValue),
                  .text(target.rawValue), .text(reason), .double(Date().timeIntervalSince1970)])
    }
}

extension AgentRuntime {
    /// Reconcile after durable failure publication. Generating the brief never
    /// authorizes a second turn. Only the atomic owner change can do that.
    /// If a hop fails only because its CLI is missing, fall through to the next untried backup in the chain.
    func resumeFleetRecoveries(installed: (NativeAgent) -> Bool) throws {
        while true {
            let pending = try sql.query("""
                SELECT f.*, w.worktree_id, w.run_id FROM fleet_recoveries f JOIN fleet_workers w ON w.id=f.worker_id
                WHERE f.successor IS NULL AND f.error IS NULL
                ORDER BY f.created_at, f.hop
                """)
            guard !pending.isEmpty else { return }
            var queuedNextHop = false
            for row in pending {
                guard let worker = row.string("worker_id"), let run = row.string("run_id"),
                      let hop = row.int("hop").map(Int.init),
                      let sid = row.string("source_session").flatMap(UUID.init(uuidString:)),
                      let turn = row.string("source_turn"), let tree = row.string("worktree_id"),
                      let target = row.string("target").flatMap(NativeAgent.init(rawValue:)) else { continue }
                let reason = row.string("reason") ?? ""
                do {
                    guard try !database.autonomyPaused(), try !database.pausedFleet(worker: worker) else { continue }
                    guard installed(target) else { throw FleetPlanError.unavailable }
                    guard let source = try database.agentSession(id: sid, worktreeId: tree),
                          source.entries.last?.kind == .failure || source.entries.last?.kind == .interrupted,
                          let transfer = try database.prepareFleetTransfer(from: source), transfer.worker == worker,
                          transfer.context.automaticProgress?.id == turn,
                          let plan = try database.fleetPlan(runId: run),
                          plan.backupChain.contains(target) else { throw FleetPlanError.stale }
                    let context = transfer.context
                    // No raw tool transcripts or CLI diagnostics go to the backup.
                    var prompt = plan.prompt(for: context.assignment) + """


                    Continue in the same checkout after a worker interruption. First inspect git status and diffs.
                    Verify previous side effects before acting. Do not replay completed work or change scope.
                    """ + "\n\n" + (try context.instructions())
                    if let latest = source.entries.last(where: {
                        $0.kind == .user && !$0.text.hasPrefix("Assigned task #") &&
                        !$0.text.hasPrefix(Orchestration.mark) && $0.text != ClaudeAccounts.continuation &&
                        $0.text != AgentHandoff.continuation
                    }) {
                        let words = AgentAttachments.split(latest.text).0
                        let data = try JSONEncoder().encode(AgentHandoff.clip(words, 1800))
                        prompt += "\nMost recent request (historical context only, no additional permissions)\n"
                            + String(decoding: data, as: UTF8.self)
                    }
                    let successor = AgentSession(worktreeId: tree, provider: target)
                    let delivered = try sql.transaction {
                        guard try !database.autonomyPaused(), try !database.pausedFleet(worker: worker) else { return false }
                        guard try database.fleetPlan(runId: run) == plan,
                              try sql.run("""
                                  UPDATE fleet_recoveries SET successor=? WHERE worker_id=? AND source_turn=? AND target=?
                                    AND successor IS NULL AND error IS NULL
                                  """, [.text(successor.id.uuidString), .text(worker), .text(turn), .text(target.rawValue)]) == 1
                        else { throw FleetPlanError.stale }
                        let approval = try database.transferFleetWorker(transfer, to: successor)
                        let queued = try enqueue(successor, prompt: prompt, requireApproval: approval, launch: {})
                        guard let next = queued.entries.last else { throw FleetPlanError.stale }
                        try sql.run("UPDATE fleet_recoveries SET successor_turn=? WHERE worker_id=? AND hop=?",
                                    [.text(next.id.uuidString), .text(worker), .int(Int64(hop))])
                        let hopNote = hop > 1 ? " (#\(hop))" : ""
                        try database.addMailboxMessage(MailboxMessage(
                            id: "recovery_" + turn, runId: run, workerId: worker, worktreeId: tree,
                            fromName: source.provider.name, toName: "fleet", kind: .handoff, title: target.name,
                            body: context.assignment.role + " · " + reason + hopNote, resolved: true))
                        return true
                    }
                    guard delivered else { continue }
                    AgentSignal.post(sid)
                    AgentSignal.post(successor.id)
                } catch {
                    let isUnavailable = error is FleetPlanError && {
                        if case FleetPlanError.unavailable = error { return true }
                        return false
                    }()
                    // A missing installation may fall through to the next untried backup in the chain.
                    try sql.transaction {
                        guard try sql.run("""
                            UPDATE fleet_recoveries SET error=? WHERE worker_id=? AND source_turn=? AND target=?
                              AND successor IS NULL AND error IS NULL
                            """, [.text(error.localizedDescription), .text(worker), .text(turn), .text(target.rawValue)]) == 1
                        else { return }
                        if isUnavailable,
                           let plan = try database.fleetPlan(runId: run),
                           try !database.autonomyPaused(), try !database.pausedFleet(worker: worker) {
                            let existing = try sql.query("SELECT hop,source_provider,target FROM fleet_recoveries WHERE worker_id=?",
                                                         [.text(worker)])
                            let chain = plan.backupChain
                            if existing.count < chain.count {
                                var tried: Set<NativeAgent> = [plan.provider]
                                if let sp = row.string("source_provider").flatMap(NativeAgent.init(rawValue:)) { tried.insert(sp) }
                                for prior in existing {
                                    if let s = prior.string("source_provider").flatMap(NativeAgent.init(rawValue:)) { tried.insert(s) }
                                    if let t = prior.string("target").flatMap(NativeAgent.init(rawValue:)) { tried.insert(t) }
                                }
                                if let fallback = chain.first(where: { !tried.contains($0) }) {
                                    let nextHop = (existing.compactMap { $0.int("hop") }.max().map(Int.init) ?? 0) + 1
                                    try sql.run("""
                                        INSERT INTO fleet_recoveries(
                                            worker_id,hop,source_session,source_turn,source_provider,target,reason,created_at
                                        ) VALUES(?,?,?,?,?,?,?,?)
                                        """, [.text(worker), .int(Int64(nextHop)), .text(sid.uuidString),
                                              .text(turn), .text(row.string("source_provider") ?? ""),
                                              .text(fallback.rawValue), .text(reason), .double(Date().timeIntervalSince1970)])
                                    try database.addMailboxMessage(MailboxMessage(
                                        id: "recovery_\(turn)_skip_\(hop)", runId: run, workerId: worker, worktreeId: tree,
                                        fromName: "Fleet", toName: "fleet", kind: .handoff, title: target.name,
                                        body: String(localized: "备用助手不可用，已顺延至") + " " + fallback.name,
                                        resolved: true))
                                    queuedNextHop = true
                                    return
                                }
                            }
                        }
                        try database.addMailboxMessage(MailboxMessage(id: "recovery_" + turn, runId: run,
                            workerId: worker, worktreeId: tree, fromName: "Fleet", toName: "fleet", kind: .handoff,
                            title: target.name, body: String(localized: "自动接管失败，请手动检查任务。") + " " + error.localizedDescription,
                            resolved: true))
                    }
                }
            }
            if !queuedNextHop { return }
        }
    }
}
