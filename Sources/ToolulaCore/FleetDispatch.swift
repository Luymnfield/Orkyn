import Foundation

extension ToolulaDatabase {
    public func fleetPlan(parentId: String) throws -> FleetPlan? {
        try readPlan("parent_id=? AND run_id IS NULL", parentId)
    }

    public func fleetPlan(runId: String) throws -> FleetPlan? {
        try readPlan("run_id=?", runId)
    }

    private func readPlan(_ filter: String, _ key: String) throws -> FleetPlan? {
        guard let json = try db.query("SELECT payload FROM fleet_plans WHERE \(filter)", [.text(key)]).first?.string("payload") else { return nil }
        return try JSONDecoder().decode(FleetPlan.self, from: Data(json.utf8))
    }

    public func saveDraft(_ plan: FleetPlan, replacing previous: FleetPlan?) throws {
        try plan.budget?.validate()
        let rawChain = plan.backups ?? (plan.backup.map { [$0] } ?? [])
        guard !rawChain.contains(plan.provider),
              Set(rawChain).count == rawChain.count,
              rawChain.count <= FleetPlan.maxBackups,
              plan.backup == nil || plan.backup != plan.provider,
              try plan.proposal.validated() == plan.proposal,
              !plan.goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw FleetPlanError.malformed }
        let payload = String(decoding: try JSONEncoder().encode(plan), as: UTF8.self)
        try db.transaction {
            guard try fleetPlan(parentId: plan.parentId) == previous else { throw FleetPlanError.stale }
            try db.run("DELETE FROM fleet_plans WHERE parent_id=? AND run_id IS NULL", [.text(plan.parentId)])
            try db.run("INSERT INTO fleet_plans(id,parent_id,payload) VALUES(?,?,?)",
                       [.text(plan.id), .text(plan.parentId), .text(payload)])
        }
    }

    public func deleteDraft(_ plan: FleetPlan) throws {
        try db.transaction {
            guard try fleetPlan(parentId: plan.parentId) == plan else { throw FleetPlanError.stale }
            try db.run("DELETE FROM fleet_plans WHERE id=? AND run_id IS NULL", [.text(plan.id)])
        }
    }
}

extension FleetWorkerRecord {
    public var nativeSessionID: UUID? {
        runner == .pelorusLocal ? nil : conversationId
    }
}

extension WorkspaceManager {
    public func dispatchPlan(_ plan: FleetPlan, expected: [Int], ticket: String? = nil) throws {
        guard plan.provider.executable != nil else { throw FleetPlanError.unavailable }
        try dispatchPlan(plan, expected: expected, ticket: ticket) {
            for _ in 0..<min(try store.agentCapacity(), expected.count) {
                _ = try BotRuntime.launchHelper(action: "agent-drain")
            }
        }
    }

    /// Confirm only the exact tasks the user reviewed. The Git base is the selected
    /// parent's committed HEAD, including accepted prerequisites, never origin/main.
    func dispatchPlan(_ plan: FleetPlan, expected: [Int], ticket: String? = nil, launch: () throws -> Void) throws {
        guard let parent = try store.worktree(id: plan.parentId),
              try store.project(id: parent.projectId)?.kind == .git,
              let branch = parent.branch, branch != "HEAD",
              Self.currentBranch(at: URL(fileURLWithPath: parent.path)) == branch else { throw FleetPlanError.noGit }
        guard try plan.proposal.validated() == plan.proposal,
              let runner = AgentRunnerKind(rawValue: plan.provider.rawValue) else { throw FleetPlanError.malformed }
        func checkedBatch() throws -> [FleetProposal.Assignment] {
            if let ticket { try store.verifyTicket(ticket, run: plan.id) }
            let active = try store.fleetPlan(runId: plan.id)
            guard try (active ?? store.fleetPlan(parentId: plan.parentId)) == plan else { throw FleetPlanError.stale }
            if try store.fleetMeter(plan).paused { throw FleetBudgetError.paused }
            let ready = plan.ready(try store.listFleetWorkers(runId: plan.id))
            guard !ready.isEmpty else { throw FleetPlanError.noReady }
            guard ready.map(\.id) == expected else { throw FleetPlanError.stale }
            return ready
        }
        let batch = try checkedBatch()
        func head() throws -> String {
            try Self.runGit(["rev-parse", "--verify", "HEAD"], cwd: parent.path).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let base = try head()
        for dependency in Set(batch.flatMap(\.dependsOn)) {
            if let receipt = try store.receipt(for: plan.workerId(dependency)) {
                guard (try? Self.runGit(["merge-base", "--is-ancestor", receipt.head, base], cwd: parent.path)) != nil else {
                    throw WorkspaceError.gitFailed(String(localized: "当前分支缺少已采纳的提交，请检查分支历史。"))
                }
            } else if ticket != nil {
                // Older runs have no verified merge receipt. Keep continuation manual.
                throw FleetPlanError.noReady
            }
        }
        var children: [WorktreeRecord] = []
        do {
            // Prepare without holding the SQLite writer lock while Git checks out files.
            for task in batch {
                let name = "fleet-\(plan.id.suffix(8))-\(task.id)-\(UUID().uuidString.prefix(6))"
                let child = try createWorktree(name: name, projectSelector: "id:\(parent.projectId)",
                                               parentSelector: "id:\(parent.id)", baseBranch: base, comment: task.role)
                children.append(child)
            }
            try store.db.transaction {
                _ = try checkedBatch()
                guard try head() == base, Self.currentBranch(at: URL(fileURLWithPath: parent.path)) == branch
                    else { throw FleetPlanError.stale }
                let run = FleetRunRecord(id: plan.id, title: plan.proposal.title, prompt: plan.goal, projectId: parent.projectId,
                                         parentWorktreeId: parent.id, strategy: .parallelTasks)
                try store.upsertFleetRun(run)
                try store.db.run("UPDATE fleet_plans SET run_id=id WHERE id=?", [.text(plan.id)])
                let runtime = AgentRuntime(store: store)
                for (task, var child) in zip(batch, children) {
                    let session = AgentSession(worktreeId: child.id, provider: plan.provider)
                    let worker = FleetWorkerRecord(id: plan.workerId(task.id), runId: run.id, name: child.name,
                                                   role: task.role, runner: runner, worktreeId: child.id, branch: child.branch,
                                                   conversationId: session.id, status: .queued, summary: task.task)
                    child.displayName = task.role
                    child.status = .working
                    try store.upsertWorktree(child)
                    try store.upsertFleetWorker(worker)
                    let tab = WorkspaceTab(title: task.role, kind: .agent(sessionId: session.id))
                    try store.saveLayout(.leaf(id: UUID(), tabs: [tab], activeTabId: tab.id), forWorktreeId: child.id)
                    _ = try runtime.enqueue(session, prompt: try taskPrompt(plan, task: task), launch: {})
                }
                try store.db.run("DELETE FROM fleet_advances WHERE run_id=?", [.text(plan.id)])
                try launch()
            }
        } catch {
            // Never force-remove a checkout that someone may have edited.
            for child in children {
                do {
                    try removeWorktree(selector: "id:\(child.id)")
                    if let branch = child.branch {
                        _ = try Self.runGit(["update-ref", "-d", "refs/heads/" + branch, base], cwd: parent.path)
                    }
                } catch { continue }
            }
            throw error
        }
    }
}

extension WorkspaceManager {
    public func checkFleetWorker(_ worker: FleetWorkerRecord, merging: Bool, target: String? = nil) throws {
        guard let id = worker.nativeSessionID else { return }
        guard try store.listFleetWorkers(runId: worker.runId).first(where: { $0.id == worker.id })?.nativeSessionID == id
        else { throw FleetPlanError.stale }
        guard let session = try store.agentSession(id: id, worktreeId: worker.worktreeId), !session.busy else {
            throw FleetPlanError.busy
        }
        if merging {
            guard let plan = try store.fleetPlan(runId: worker.runId),
                  let parent = try store.worktree(id: plan.parentId),
                  let child = try store.worktree(id: worker.worktreeId), child.parentWorktreeId == parent.id,
                  Self.currentBranch(at: URL(fileURLWithPath: child.path)) == worker.branch,
                  Self.currentBranch(at: URL(fileURLWithPath: parent.path)) == parent.branch,
                  session.entries.last?.kind != .failure, session.entries.last?.kind != .interrupted else {
                throw FleetPlanError.noReady
            }
            if let target, try resolveWorktree(target).id != parent.id { throw FleetPlanError.stale }
        }
    }
}

extension ToolulaDatabase {
    public func updateFleetDiff(_ worker: FleetWorkerRecord) throws {
        try db.run("""
            UPDATE fleet_workers SET changed_file_count=?,additions=?,deletions=?
            WHERE id=? AND status NOT IN ('merged','discarded')
            """, [.int(Int64(worker.changedFileCount)), .int(Int64(worker.additions)),
                  .int(Int64(worker.deletions)), .text(worker.id)])
    }

    /// Read live runtime state under the same lock as Fleet updates. A delayed
    /// transcript must never overwrite a merge or resurrect a discarded task.
    public func syncFleetSessions() throws {
        let open = try db.query("""
            SELECT p.run_id FROM fleet_plans p JOIN fleet_runs r ON r.id=p.run_id
            WHERE r.status IN ('running','needs-review')
            """)
        guard !open.isEmpty else { return }
        try db.transaction {
            let active = try AgentRuntime(store: self).active()
            for row in open {
                guard let id = row.string("run_id"), let plan = try fleetPlan(runId: id) else { continue }
                var workers = try listFleetWorkers(runId: id)
                for i in workers.indices {
                    var w = workers[i]
                    guard w.status != .merged, w.status != .discarded, let sid = w.nativeSessionID,
                          let session = try agentSession(id: sid, worktreeId: w.worktreeId) else { continue }
                    switch active.first(where: { $0.id == sid })?.state {
                    case .queued, .waitingCredit: w.status = .queued
                    case .awaitingApproval: w.status = .needsUser
                    case .running, .stopping: w.status = .running
                    case nil:
                        if session.busy { w.status = .running }
                        else if session.entries.last?.kind == .failure || session.entries.last?.kind == .interrupted {
                            w.status = .failed
                        } else { w.status = .inReview }
                    }
                    if let last = session.entries.last, last.kind != .user {
                        w.summary = last.kind == .interrupted ? String(localized: "任务已中断") : String(last.text.suffix(360))
                    }
                    if w.status == .inReview && plan.checks != nil {
                        try scheduleCheck(w, plan: plan, session: session)
                    }
                    guard w != workers[i] else { continue }
                    if workers[i].status != w.status, var tree = try worktree(id: w.worktreeId) {
                        tree.status = w.status == .inReview ? .inReview :
                            (w.status == .needsUser || w.status == .failed ? .blocked : .working)
                        tree.unread = tree.status != .working
                        try upsertWorktree(tree)
                    }
                    w.updatedAt = Date()
                    try upsertFleetWorker(w)
                    workers[i] = w
                }
                let complete = workers.count == plan.proposal.tasks.count && workers.allSatisfy { $0.status == .merged }
                let busy = workers.contains { $0.status == .running || $0.status == .queued }
                let state: FleetRunStatus = complete ? .completed : busy ? .running : .needsReview
                try db.run("UPDATE fleet_runs SET status=?,updated_at=? WHERE id=? AND status<>? AND status<>'archived'",
                           [.text(state.rawValue), .double(Date().timeIntervalSince1970), .text(id), .text(state.rawValue)])
            }
        }
    }
}
