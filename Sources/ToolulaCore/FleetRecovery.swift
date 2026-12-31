import Foundation

extension ToolulaDatabase {
    /// A single durable ticket per worker. Provider permission requests may disappear
    /// on process exit, so remember that boundary for the lifetime of the turn.
    static let recoverySchema = """
        CREATE TRIGGER IF NOT EXISTS guard_fleet_recovery AFTER INSERT ON agent_reviews
        WHEN NEW.provider_key IS NOT NULL
        BEGIN UPDATE agent_turns SET reviewed=1 WHERE turn_id=NEW.turn_id; END;
        CREATE TABLE IF NOT EXISTS fleet_recoveries (
            worker_id TEXT PRIMARY KEY REFERENCES fleet_workers(id) ON DELETE CASCADE,
            source_session TEXT NOT NULL, source_turn TEXT NOT NULL, target TEXT NOT NULL,
            reason TEXT NOT NULL, successor TEXT, successor_turn TEXT UNIQUE, error TEXT
        );
        """

    public func setFleetBackup(_ provider: NativeAgent?, for plan: FleetPlan) throws {
        try db.transaction {
            guard try fleetPlan(runId: plan.id) == plan, provider != plan.provider else { throw FleetPlanError.stale }
            guard provider != plan.backup else { return }
            var updated = plan
            updated.backup = provider
            let json = String(decoding: try JSONEncoder().encode(updated), as: UTF8.self)
            try db.run("UPDATE fleet_plans SET payload=? WHERE run_id=?", [.text(json), .text(plan.id)])
            try db.run("""
                DELETE FROM fleet_recoveries WHERE successor IS NULL AND worker_id IN
                    (SELECT id FROM fleet_workers WHERE run_id=?)
                """, [.text(plan.id)])
        }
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
              let plan = try fleetPlan(runId: run), let target = plan.backup, target != session.provider,
              try !autonomyPaused(), try !fleetMeter(plan).paused,
              let snapshot = AgentProgress(session, turn: turn, state: .failed), snapshot.unresolved == 0 else { return }
        try db.run("""
            INSERT OR IGNORE INTO fleet_recoveries(worker_id,source_session,source_turn,target,reason) VALUES(?,?,?,?,?)
            """, [.text(worker), .text(sid), .text(turn), .text(target.rawValue), .text(reason)])
    }
}

extension AgentRuntime {
    /// Reconcile after durable failure publication. Generating the brief never
    /// authorizes a second turn. Only the atomic owner change can do that.
    func resumeFleetRecoveries(installed: (NativeAgent) -> Bool) throws {
        let pending = try sql.query("""
            SELECT f.*, w.worktree_id, w.run_id FROM fleet_recoveries f JOIN fleet_workers w ON w.id=f.worker_id
            WHERE f.successor IS NULL AND f.error IS NULL
            """)
        for row in pending {
            guard let worker = row.string("worker_id"), let run = row.string("run_id"),
                  let sid = row.string("source_session").flatMap(UUID.init(uuidString:)),
                  let turn = row.string("source_turn"), let tree = row.string("worktree_id"),
                  let target = row.string("target").flatMap(NativeAgent.init(rawValue:)) else { continue }
            do {
                guard try !database.autonomyPaused(), try !database.pausedFleet(worker: worker) else { continue }
                guard installed(target) else { throw FleetPlanError.unavailable }
                guard let source = try database.agentSession(id: sid, worktreeId: tree),
                      source.entries.last?.kind == .failure || source.entries.last?.kind == .interrupted,
                      let transfer = try database.prepareFleetTransfer(from: source), transfer.worker == worker,
                      transfer.context.automaticProgress?.id == turn,
                      let plan = try database.fleetPlan(runId: run), plan.backup == target else { throw FleetPlanError.stale }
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
                    try sql.run("UPDATE fleet_recoveries SET successor_turn=? WHERE worker_id=?",
                                [.text(next.id.uuidString), .text(worker)])
                    try database.addMailboxMessage(MailboxMessage(id: "recovery_" + turn, runId: run, workerId: worker, worktreeId: tree,
                        fromName: source.provider.name, toName: "fleet", kind: .handoff, title: target.name,
                        body: context.assignment.role + " · " + (row.string("reason") ?? ""), resolved: true))
                    return true
                }
                guard delivered else { continue }
                AgentSignal.post(sid)
                AgentSignal.post(successor.id)
            } catch {
                // A missing installation or changed checkout needs manual attention.
                try sql.transaction {
                    guard try sql.run("""
                        UPDATE fleet_recoveries SET error=? WHERE worker_id=? AND source_turn=?
                          AND successor IS NULL AND error IS NULL
                        """, [.text(error.localizedDescription), .text(worker), .text(turn)]) == 1 else { return }
                    try database.addMailboxMessage(MailboxMessage(id: "recovery_" + turn, runId: run,
                        workerId: worker, worktreeId: tree, fromName: "Fleet", toName: "fleet", kind: .handoff,
                        title: target.name, body: String(localized: "自动接管失败，请手动检查任务。") + " " + error.localizedDescription,
                        resolved: true))
                }
            }
        }
    }
}
