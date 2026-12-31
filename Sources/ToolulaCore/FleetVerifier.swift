import Foundation

extension WorkspaceManager {
    private struct CheckContext {
        let session: AgentSession
        let plan: FleetPlan
        let task: FleetProposal.Assignment
        let child: WorktreeRecord
        let parent: WorktreeRecord

        func inspect<T>(_ work: (FleetSandbox, FleetSnapshot) throws -> T) throws -> T {
            try FleetSandbox.withTemporary(source: child.path, parent: parent.path) { box in
                try work(box, box.snapshot())
            }
        }
    }

    private func context(_ check: FleetCheck) throws -> CheckContext {
        guard let w = try store.listFleetWorkers().first(where: { $0.id == check.workerId }), w.status == .inReview,
              let id = w.nativeSessionID, let session = try store.agentSession(id: id, worktreeId: w.worktreeId),
              !session.busy, session.entries.last(where: { $0.kind == .user })?.id == check.turn,
              let plan = try store.fleetPlan(runId: w.runId),
              let task = plan.proposal.tasks.first(where: { plan.workerId($0.id) == w.id }),
              let child = try store.worktree(id: w.worktreeId), let parent = try store.worktree(id: plan.parentId)
        else { throw FleetCheckError.stale }
        try checkFleetWorker(w, merging: true)
        return CheckContext(session: session, plan: plan, task: task, child: child, parent: parent)
    }

    /// The detached runtime and the UI may both drain. Claims are serialized,
    /// but Git, commands and network requests never run inside the write lock.
    public func runFleetChecks() throws {
        try runFleetChecks(launch: nil)
    }

    func runFleetChecks(launch: (() throws -> Void)?) throws {
        while var check = try store.claimCheck(review: false) {
            do {
                let info = try context(check)
                try info.inspect { box, snap in
                    check.snapshot = snap
                    if let command = check.test {
                        let output = try box.test(command, snapshot: snap)
                        check.testExit = output.code
                        check.log = (output.truncated ? "…\n" : "") + output.text
                        guard try box.snapshot() == snap else { throw FleetCheckError.stale }
                        if (command == .python && output.text.contains("Ran 0 tests")) ||
                            ([.python,.pytest].contains(command) && output.code == 5) ||
                            (command == .swift && output.text.contains("no tests found")) ||
                            (command == .go && output.text.contains("[no test files]") && !output.text.contains("ok\t")) {
                            throw WorkspaceError.invalidArgument(String(localized: "没有发现可执行的测试。"))
                        }
                        if output.code != 0 {
                            check.state = .failed
                            let repair = info.plan.checks?.repair == true && ![126,127].contains(output.code)
                                && !output.text.contains("No module named pytest")
                                && (command != .pytest || output.code == 1)
                            try store.finishCheck(check, repair: repair ? try context(check).session : nil, launch: launch)
                            return
                        }
                    }
                    check.state = info.plan.checks?.review == true ? .awaitingReview : .passed
                    try store.finishCheck(check)
                }
            } catch FleetCheckError.conflict(let paths) {
                check.state = .conflict
                check.detail = paths
                try store.finishCheck(check)
            } catch {
                check.state = .error
                check.detail = error.localizedDescription
                try store.finishCheck(check)
            }
        }
    }

    /// The reviewer sees only this task, its integration diff and selected
    /// test evidence. No conversation history, filesystem access or tools.
    public func nextFleetReview() throws -> FleetReviewRequest? {
        guard var check = try store.claimCheck(review: true) else { return nil }
        do {
            let info = try context(check)
            let patch = try info.inspect { box, snap in
                guard snap == check.snapshot else { throw FleetCheckError.stale }
                return try box.diff(snap)
            }
            let input = ["goal": info.plan.goal, "role": info.task.role, "task": info.task.task,
                         "acceptance": info.task.acceptance, "diff": patch, "test": check.test?.command ?? "not selected",
                         "output": check.log]
            return FleetReviewRequest(check: check, model: info.plan.model,
                                      prompt: String(decoding: try JSONEncoder().encode(input), as: UTF8.self))
        } catch {
            check.state = .error
            check.detail = error.localizedDescription
            try store.finishCheck(check)
            return nil
        }
    }

    public func finishFleetReview(_ request: FleetReviewRequest, result: Result<FleetVerdict, Error>, usage: FleetUsage? = nil) throws {
        var check = request.check
        do {
            let verdict = try result.get()
            guard try context(check).inspect({ _, snapshot in snapshot == check.snapshot }) else { throw FleetCheckError.stale }
            check.state = verdict.approved ? .passed : .changesRequested
            check.review = verdict.summary
        } catch {
            check.state = .error
            check.detail = error.localizedDescription
        }
        try store.finishCheck(check, reviewUsage: usage)
    }

    /// Immediately before adoption, require evidence for these exact inputs.
    func approvedSnapshot(_ worker: FleetWorkerRecord) throws -> FleetSnapshot? {
        guard worker.nativeSessionID != nil, let plan = try store.fleetPlan(runId: worker.runId),
              let parent = try store.worktree(id: plan.parentId), let child = try store.worktree(id: worker.worktreeId)
        else { return nil }
        return try FleetSandbox.withTemporary(source: child.path, parent: parent.path) { box in
            let snapshot = try box.snapshot()
            if let policy = plan.checks, policy.test != nil || policy.review {
                guard let check = try store.checkHistory(workerId: worker.id).first, check.state == .passed
                else { throw FleetCheckError.blocked }
                _ = try context(check)
                guard check.snapshot == snapshot else { throw FleetCheckError.stale }
            }
            return snapshot
        }
    }
}

extension ToolulaDatabase {
    /// A short-lived helper survives the GUI quitting during a test suite.
    public func startFleetChecks() throws {
        if try !db.query("SELECT 1 FROM fleet_checks WHERE state='queued' LIMIT 1").isEmpty {
            _ = try BotRuntime.launchHelper(action: "fleet-check")
        }
    }

    public func acceptanceReport(runId: String) throws -> FleetReport {
        guard let plan = try fleetPlan(runId: runId) else { throw FleetPlanError.stale }
        let workers = try listFleetWorkers(runId: runId)
        let tasks = try plan.proposal.tasks.map { task -> FleetReport.Item in
            let worker = workers.first { $0.id == plan.workerId(task.id) }
            let receipt = try receipt(for: plan.workerId(task.id))
            return .init(task: task, worker: worker, mergedCommit: receipt?.head, summary: receipt?.summary,
                         progress: try workerProgress(plan.workerId(task.id)),
                         checkpoints: try fleetCheckpoints(workerId: plan.workerId(task.id)),
                         checks: try checkHistory(workerId: plan.workerId(task.id)))
        }
        return FleetReport(plan: plan, tasks: tasks, meter: try fleetMeter(plan), completed: tasks.allSatisfy { $0.worker?.status == .merged })
    }
}

public struct FleetReport: Codable, Sendable {
    public struct Item: Codable, Sendable {
        public let task: FleetProposal.Assignment
        public let worker: FleetWorkerRecord?
        public let mergedCommit: String?
        public let summary: String?
        public let progress: [AgentProgress]
        public let checkpoints: [FleetCheckpoint]
        public let checks: [FleetCheck]
    }
    public let plan: FleetPlan
    public let tasks: [Item]
    public let meter: FleetMeter
    public let completed: Bool
}
