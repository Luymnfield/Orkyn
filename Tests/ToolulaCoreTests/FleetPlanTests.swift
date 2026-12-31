import XCTest
@testable import ToolulaCore

final class FleetPlanTests: XCTestCase {
    let output = """
    {"title":"Photos","tasks":[
    {"id":3,"role":"QA","task":"Run tests","acceptance":"Duplicate file skipped","dependsOn":[2,1]},
    {"id":1,"role":"Index","task":"Scan files","acceptance":"Index persists","dependsOn":[]},
    {"id":2,"role":"UI","task":"Draw grid","acceptance":"Grid scrolls","dependsOn":[]} ]}
    """

    func testMarkdownSummaryKeepsRoleInOneCellAndOmitsPrivateLogs() throws {
        try fixture { manager, plan in
            let db = manager.store
            try manager.dispatchPlan(plan, expected: [1,2]) {}
            let report = try db.acceptanceReport(runId: plan.id)
            XCTAssertEqual(report.progressSummary, "Merged 0/3 | Recovered 0")
            var task = report.tasks[0].task
            task.role = "Dev|QA\n<a>"
            let failure = FleetCheck(id: "old", workerId: "w", turn: UUID(), test: .swift, date: Date(),
                                     state: .failed, testExit: 1, log: "secret")
            let pass = FleetCheck(id: "new", workerId: "w", turn: UUID(), test: .swift, date: Date(),
                                  state: .passed, testExit: 0)
            let item = FleetReport.Item(task: task, worker: nil, mergedCommit: "abc", summary: "private",
                                        progress: [], checkpoints: [], checks: [pass, failure])
            let updated = FleetReport(plan: plan, tasks: [item], meter: report.meter, completed: true)
            XCTAssertEqual(updated.progressSummary, "Merged 1/1 | Recovered 1")
            XCTAssertEqual(updated.markdownTable, "| Task | State |\n| --- | --- |\n| #\(task.id) Dev\\|QA \\<a\\> | merged |")
        }
    }

    func testPlanValidation() throws {
        let p = try FleetProposal.parse("```json\n" + output + "\n```")
        XCTAssertEqual(p.waves.map { $0.map(\.id) }, [[1,2], [3]])
        for bad in ["{}", "noise " + output, output + output,
                    output.replacingOccurrences(of: "Draw grid", with: "  "),
                    output.replacingOccurrences(of: "2,1", with: "2,2"),
                    output.replacingOccurrences(of: "2,1", with: "2,4"),
                    output.replacingOccurrences(of: "[]", with: "[3]"),
                    output.replacingOccurrences(of: "2,1", with: "3")] {
            XCTAssertThrowsError(try FleetProposal.parse(bad))
        }
    }

    private func fixture(_ test: (WorkspaceManager, FleetPlan) throws -> Void) throws {
        let layout = CorePathLayout(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: layout.root) }
        let db = try ToolulaDatabase(layout: layout)
        let manager = WorkspaceManager(store: db, layout: layout)
        let repo = layout.root.appendingPathComponent("Repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: false)
        for args in [["init","-b","main"], ["config","user.name","Test"], ["config","user.email","test@example.org"],
                     ["commit","--allow-empty","-m","init"]] {
            _ = try WorkspaceManager.runGit(args, cwd: repo.path)
        }
        let project = try manager.addProject(path: repo.path)
        let parent = try manager.createWorktree(name: "feature", projectSelector: "id:" + project.id, noParent: true)
        _ = try WorkspaceManager.runGit(["commit","--allow-empty","-m","feature only"], cwd: parent.path)
        let plan = FleetPlan(parentId: parent.id, goal: "Build a photo app", model: "test",
                             proposal: try FleetProposal.parse(output), provider: .codex)
        try db.saveDraft(plan, replacing: nil)
        try test(manager, plan)
    }

    func testRollbackRestoresDraftAndRemovesPreparedBranches() throws {
        try fixture { manager, plan in
            let db = manager.store
            XCTAssertThrowsError(try manager.dispatchPlan(plan, expected: [1,2]) { throw FleetPlanError.unavailable })
            XCTAssertEqual(try db.fleetPlan(parentId: plan.parentId), plan)
            XCTAssertTrue(try db.listFleetRuns().isEmpty)
            XCTAssertTrue(try AgentRuntime(store: db).active().isEmpty)
            XCTAssertEqual(try db.listWorktrees().count, 2)
            let parent = try XCTUnwrap(db.worktree(id: plan.parentId))
            XCTAssertEqual(try WorkspaceManager.runGit(["branch", "--list", "fleet-*"], cwd: parent.path), "")
        }
    }

    func testStaleDraftCannotDispatch() throws {
        try fixture { manager, plan in
            var newer = plan
            newer.provider = .gemini
            try manager.store.saveDraft(newer, replacing: plan)
            XCTAssertThrowsError(try manager.store.deleteDraft(plan))
            XCTAssertThrowsError(try manager.dispatchPlan(plan, expected: [1,2]) { XCTFail() })
            XCTAssertThrowsError(try manager.dispatchPlan(newer, expected: [3]) { XCTFail() })
            XCTAssertEqual(try manager.store.listWorktrees().count, 2)
            XCTAssertEqual(try ToolulaDatabase(layout: manager.layout).fleetPlan(parentId: plan.parentId), newer)
        }
    }

    func testApprovalAndLateMetricsDoNotReplaceNewerState() throws {
        try fixture { manager, plan in
            let db = manager.store
            try manager.dispatchPlan(plan, expected: [1,2]) {}
            let worker = try XCTUnwrap(db.listFleetWorkers().first)
            let sid = try XCTUnwrap(worker.nativeSessionID)
            let session = try XCTUnwrap(db.agentSession(id: sid, worktreeId: worker.worktreeId))
            let turn = try XCTUnwrap(session.entries.last?.id)
            let request = UUID()
            try db.db.run("""
                INSERT INTO agent_reviews(id,session_id,turn_id,provider_key,directory,tool,detail)
                VALUES (?,?,?,'1','test','shell','example')
                """, [.text(request.uuidString), .text(sid.uuidString), .text(turn.uuidString)])
            try db.syncFleetSessions()
            XCTAssertEqual(try db.worktree(id: worker.worktreeId)?.status, .blocked)
            XCTAssertEqual(try db.listFleetWorkers().first { $0.id == worker.id }?.status, .needsUser)
            try AgentRuntime(store: db).cancel(sid)
            try db.syncFleetSessions()
            var late = worker
            late.changedFileCount = 5
            try db.updateFleetDiff(late)
            let current = try XCTUnwrap(db.listFleetWorkers().first { $0.id == worker.id })
            XCTAssertEqual(current.changedFileCount, 5)
            XCTAssertEqual(current.status, .failed)
            XCTAssertThrowsError(try manager.checkFleetWorker(current, merging: true))
            XCTAssertTrue(try AgentRuntime(store: db).reviews().isEmpty)
        }
    }

    func testReadySetUsesOnlyMergedDependenciesInThisRun() throws {
        try fixture { manager, plan in
            try manager.dispatchPlan(plan, expected: [1,2]) {}
            var workers = try manager.store.listFleetWorkers()
            workers[0].status = .merged
            workers[1].status = .inReview
            XCTAssertEqual(plan.ready(workers).count, 0)
            workers[1].status = .discarded
            XCTAssertEqual(plan.ready(workers).count, 0)
            workers[1].status = .merged
            XCTAssertEqual(plan.ready(workers).map(\.id), [3])
            workers[1].runId = "other"
            XCTAssertFalse(plan.ready(workers).contains { $0.id == 3 })
        }
    }

    func testAtomicBatchAndCancellation() throws {
        try fixture { manager, plan in
            let db = manager.store
            var launches = 0
            try manager.dispatchPlan(plan, expected: [1,2]) { launches += 1 }
            XCTAssertEqual(launches, 1)
            XCTAssertNil(try db.fleetPlan(parentId: plan.parentId))
            XCTAssertEqual(try db.fleetPlan(runId: plan.id), plan)
            let runtime = AgentRuntime(store: db)
            let workers = try db.listFleetWorkers(runId: plan.id)
            XCTAssertEqual(Set(workers.map(\.worktreeId)).count, 2)
            XCTAssertEqual(try runtime.active().count, 2)
            let parent = try XCTUnwrap(db.worktree(id: plan.parentId))
            for w in workers {
                let tree = try XCTUnwrap(db.worktree(id: w.worktreeId))
                XCTAssertEqual(tree.baseRef, try WorkspaceManager.runGit(["rev-parse","HEAD"], cwd: parent.path).trimmingCharacters(in: .newlines))
                let id = try XCTUnwrap(w.nativeSessionID)
                let session = try XCTUnwrap(db.agentSession(id: id, worktreeId: tree.id))
                XCTAssertTrue(session.entries.first?.text.contains(w.role == "UI" ? "Grid scrolls" : "Index persists") == true)
                XCTAssertNotNil(try db.loadLayout(forWorktreeId: tree.id))
                XCTAssertThrowsError(try manager.checkFleetWorker(w, merging: true))
                try runtime.cancel(id)
            }
            try db.syncFleetSessions()
            XCTAssertTrue(try db.listFleetWorkers().allSatisfy { $0.status == .failed })
            XCTAssertTrue(plan.ready(try db.listFleetWorkers()).isEmpty)
            XCTAssertThrowsError(try manager.dispatchPlan(plan, expected: [1,2]) { XCTFail() })
        }
    }
}

extension FleetPlanTests {
    /// Finish scripted turns in the real SQLite queue. Only the model and
    /// helper launch are faked. Merging and subsequent checkouts use Git.
    private func started(_ manager: WorkspaceManager, _ original: FleetPlan, automatic: Bool) throws -> FleetPlan {
        let db = manager.store
        var plan = original
        if automatic {
            plan.autoAdvance = true
            try db.saveDraft(plan, replacing: original)
        }
        try manager.dispatchPlan(plan, expected: [1,2]) {}
        for worker in try db.listFleetWorkers() {
            let sid = try XCTUnwrap(worker.nativeSessionID)
            var session = try XCTUnwrap(db.agentSession(id: sid, worktreeId: worker.worktreeId))
            session.entries.append(AgentEntry(.tool, "private-tool-output"))
            session.entries.append(AgentEntry(.assistant, "Report for " + worker.role))
            session.busy = false
            try db.db.run("DELETE FROM agent_turns WHERE session_id=?", [.text(sid.uuidString)])
            try db.saveAgentSession(session)
            let tree = try XCTUnwrap(db.worktree(id: worker.worktreeId))
            try Data(worker.role.utf8).write(to: URL(fileURLWithPath: tree.path).appendingPathComponent(worker.role))
        }
        try db.syncFleetSessions()
        return plan
    }

    func testDirectedNotesAndApprovedHandoffs() throws {
        try fixture { manager, original in
            let db = manager.store
            let plan = try started(manager, original, automatic: true)
            let ws = try db.listFleetWorkers().sorted { $0.id < $1.id }
            let a = try XCTUnwrap(db.worktree(id: ws[0].worktreeId))
            let b = try XCTUnwrap(db.worktree(id: ws[1].worktreeId))
            let parent = try XCTUnwrap(db.worktree(id: plan.parentId))
            XCTAssertThrowsError(try manager.messageTask(2, body: "outside", cwd: parent.path))
            for invalid in [0,1,4] {
                XCTAssertThrowsError(try manager.messageTask(invalid, body: "bad", cwd: a.path))
            }
            XCTAssertThrowsError(try manager.messageTask(2, body: String(repeating: "a", count: 4097), cwd: a.path))
            _ = try manager.messageTask(2, body: "only UI", cwd: a.path)
            _ = try manager.messageTask(3, body: "for QA", cwd: a.path)
            XCTAssertTrue(try manager.taskInbox(cwd: a.path).isEmpty)
            XCTAssertEqual(try manager.taskInbox(cwd: b.path).map(\.body), ["only UI"])
            _ = try manager.adoptFleetWorker(ws[0], remove: true)
            try manager.resumeFleet(runId: nil) { _, _, _ in XCTFail("Missing prerequisite") }
            _ = try manager.adoptFleetWorker(ws[1])
            let reopened = WorkspaceManager(store: try ToolulaDatabase(layout: manager.layout), layout: manager.layout)
            var count = 0
            try reopened.resumeFleet(runId: nil) { p, ready, ticket in
                count += 1
                XCTAssertEqual(ready, [3])
                try manager.resumeFleet(runId: nil) { _, _, _ in XCTFail("Double dispatch") }
                try reopened.dispatchPlan(p, expected: ready, ticket: ticket) {}
            }
            XCTAssertEqual(count, 1)
            XCTAssertTrue(try db.fleetAdvanceErrors().isEmpty)
            let qa = try XCTUnwrap(db.listFleetWorkers().first { $0.id == plan.workerId(3) })
            let prompt = try XCTUnwrap(db.agentSession(id: XCTUnwrap(qa.nativeSessionID), worktreeId: qa.worktreeId)?.entries.first?.text)
            for s in ["Report for UI", "Report for Index", "for QA"] { XCTAssertTrue(prompt.contains(s)) }
            for s in ["private-tool-output", "only UI"] { XCTAssertFalse(prompt.contains(s)) }
            try manager.resumeFleet(runId: nil) { _, _, _ in XCTFail("Repeated launch") }
        }
    }

    func testLegacyPlanAndPausePreventDispatch() throws {
        try fixture { manager, original in
            let db = manager.store
            let plan = try started(manager, original, automatic: false)
            for worker in try db.listFleetWorkers() { _ = try manager.adoptFleetWorker(worker) }
            try manager.resumeFleet(runId: nil) { _, _, _ in XCTFail("Legacy plan advanced") }
            try db.setAutomatic(true, for: plan)
            try manager.resumeFleet(runId: nil) { p, ready, ticket in
                try db.setAutomatic(false, for: p)
                XCTAssertThrowsError(try manager.dispatchPlan(p, expected: ready, ticket: ticket) { XCTFail() })
            }
            XCTAssertFalse(try XCTUnwrap(db.fleetPlan(runId: plan.id)).automatic)
            XCTAssertTrue(try db.fleetAdvanceErrors().isEmpty)
            XCTAssertEqual(try db.listFleetWorkers().count, 2)
        }
    }

    func testFailedLaunchPausesAndExplicitRetryReclaimsDeadOwner() throws {
        try fixture { manager, original in
            let db = manager.store
            let plan = try started(manager, original, automatic: true)
            for worker in try db.listFleetWorkers() { _ = try manager.adoptFleetWorker(worker) }
            try manager.resumeFleet(runId: plan.id) { _, _, _ in throw FleetPlanError.unavailable }
            XCTAssertNotNil(try db.fleetAdvanceErrors()[plan.id])
            try manager.resumeFleet(runId: nil) { _, _, _ in XCTFail("Unrequested retry") }
            try db.setAutomatic(true, for: plan)
            try db.db.run("UPDATE fleet_advances SET owner_pid=2147483647")
            try manager.resumeFleet(runId: nil) { p, ids, ticket in
                try manager.dispatchPlan(p, expected: ids, ticket: ticket) {}
            }
            XCTAssertEqual(try db.listFleetWorkers().count, 3)
            XCTAssertTrue(try db.fleetAdvanceErrors().isEmpty)
        }
    }

    func testParentHistoryChangeBlocksContinuation() throws {
        try fixture { manager, original in
            let db = manager.store
            let plan = try started(manager, original, automatic: true)
            let parent = try XCTUnwrap(db.worktree(id: plan.parentId))
            for worker in try db.listFleetWorkers() { _ = try manager.adoptFleetWorker(worker) }
            // The test repository is disposable. Simulate the parent moving to an earlier commit.
            _ = try WorkspaceManager.runGit(["reset", "--keep", "HEAD~1"], cwd: parent.path)
            try manager.resumeFleet(runId: nil) { p, ready, ticket in
                try manager.dispatchPlan(p, expected: ready, ticket: ticket) { XCTFail() }
            }
            XCTAssertNotNil(try db.fleetAdvanceErrors()[plan.id])
            XCTAssertEqual(try db.listFleetWorkers().count, 2)
        }
    }
}

extension FleetPlanTests {
    private func checkedFixture(repair: Bool = false, review: Bool = false, _ test: (WorkspaceManager, FleetPlan, FleetWorkerRecord, URL, URL) throws -> Void) throws {
        try fixture { manager, original in
            var selected = original
            var policy = FleetCheckPolicy()
            policy.test = .python
            policy.repair = repair
            policy.review = review
            selected.checks = policy
            try manager.store.saveDraft(selected, replacing: original)
            let plan = try started(manager, selected, automatic: false)
            let db = manager.store
            let worker = try XCTUnwrap(db.listFleetWorkers().first { $0.role == "UI" })
            let folder = URL(fileURLWithPath: try XCTUnwrap(db.worktree(id: worker.worktreeId)).path)
            let parent = URL(fileURLWithPath: try XCTUnwrap(db.worktree(id: plan.parentId)).path)
            try test(manager, plan, worker, folder, parent)
        }
    }

    private func writeTest(_ folder: URL, expression: String) throws {
        try Data("""
        import unittest
        from pathlib import Path
        class Integration(unittest.TestCase):
            def test_input(self):
                Path('artifact').write_text('test output')
                self.assertTrue(\(expression))
        """.utf8).write(to: folder.appendingPathComponent("test_check.py"))
    }

    func testIntegrationUsesBothBranchesAndRejectsLateEdits() throws {
        try checkedFixture { manager, plan, worker, folder, parent in
            let db = manager.store
            try Data("parent".utf8).write(to: parent.appendingPathComponent("other"))
            _ = try WorkspaceManager.runGit(["add","other"], cwd: parent.path)
            _ = try WorkspaceManager.runGit(["commit","-m","other"], cwd: parent.path)
            try writeTest(folder, expression: "Path('other').is_file() and Path('UI').is_file()")
            _ = try WorkspaceManager.runGit(["add","UI"], cwd: folder.path)
            try Data("later".utf8).write(to: folder.appendingPathComponent("UI"))
            let before = try WorkspaceManager.runGit(["status","--porcelain"], cwd: folder.path)
            try manager.runFleetChecks()
            let check = try XCTUnwrap(db.checkHistory(workerId: worker.id).first)
            XCTAssertEqual(check.state, .passed, check.detail + check.log)
            XCTAssertEqual(check.testExit, 0)
            XCTAssertEqual(try WorkspaceManager.runGit(["status","--porcelain"], cwd: folder.path), before)
            XCTAssertFalse(FileManager.default.fileExists(atPath: parent.appendingPathComponent("artifact").path))
            try Data("new".utf8).write(to: folder.appendingPathComponent("UI"))
            XCTAssertThrowsError(try manager.adoptFleetWorker(worker))
            try db.recheck(worker.id)
            try manager.runFleetChecks()
            _ = try manager.adoptFleetWorker(worker)
            XCTAssertEqual(try String(contentsOf: parent.appendingPathComponent("UI")), "new")
            let report = try db.acceptanceReport(runId: plan.id)
            XCTAssertEqual(report.tasks.first { $0.worker?.id == worker.id }?.checks.count, 2)
            XCTAssertFalse(report.completed)
        }
    }

    func testConflictStopsBeforeTestsAndDoesNotMutateParent() throws {
        try checkedFixture { manager, _, worker, folder, parent in
            try Data("conflict".utf8).write(to: parent.appendingPathComponent("UI"))
            _ = try WorkspaceManager.runGit(["add","UI"], cwd: parent.path)
            _ = try WorkspaceManager.runGit(["commit","-m","conflict"], cwd: parent.path)
            try writeTest(folder, expression: "True")
            try manager.runFleetChecks()
            let check = try XCTUnwrap(manager.store.checkHistory(workerId: worker.id).first)
            XCTAssertEqual(check.state, .conflict, check.detail)
            XCTAssertTrue(check.detail.contains("UI"))
            XCTAssertNil(check.testExit)
            XCTAssertThrowsError(try manager.adoptFleetWorker(worker))
            XCTAssertEqual(try WorkspaceManager.runGit(["status","--porcelain"], cwd: parent.path), "")
            XCTAssertEqual(try String(contentsOf: parent.appendingPathComponent("UI")), "conflict")
        }
    }

    func testFailureReturnsToOriginalSessionOnlyOnce() throws {
        try checkedFixture(repair: true) { manager, _, worker, folder, _ in
            let db = manager.store
            try writeTest(folder, expression: "False")
            var launches = 0
            try manager.runFleetChecks { launches += 1 }
            let sid = try XCTUnwrap(worker.nativeSessionID)
            XCTAssertEqual(launches, 1)
            XCTAssertEqual(try db.checkHistory(workerId: worker.id).first?.state, .repairing)
            let other = try XCTUnwrap(db.listFleetWorkers().first { $0.id != worker.id })
            XCTAssertEqual(try db.checkHistory(workerId: other.id).first?.state, .error)
            var session = try XCTUnwrap(db.agentSession(id: sid, worktreeId: worker.worktreeId))
            XCTAssertTrue(session.busy)
            XCTAssertTrue(session.entries.last?.text.contains("AssertionError") == true)
            XCTAssertThrowsError(try manager.adoptFleetWorker(worker))
            try db.db.run("DELETE FROM agent_turns WHERE session_id=?", [.text(sid.uuidString)])
            session.entries.append(AgentEntry(.assistant, "Attempted repair"))
            session.busy = false
            try db.saveAgentSession(session)
            try db.syncFleetSessions()
            try manager.runFleetChecks { launches += 1 }
            XCTAssertEqual(launches, 1)
            XCTAssertEqual(try db.checkHistory(workerId: worker.id).first?.state, .failed)
            XCTAssertThrowsError(try manager.adoptFleetWorker(worker))
        }
    }

    func testIndependentReviewRejectsStaleAndMalformedDecisions() throws {
        try checkedFixture(review: true) { manager, _, worker, folder, _ in
            try writeTest(folder, expression: "True")
            try manager.runFleetChecks()
            let request = try XCTUnwrap(manager.nextFleetReview())
            XCTAssertTrue(request.prompt.contains("test_check.py"))
            XCTAssertFalse(request.prompt.contains("private-tool-output"))
            XCTAssertThrowsError(try FleetVerdict.parse("looks good"))
            let approval = try FleetVerdict.parse(#"{"approved":true,"summary":"Reviewed"}"#)
            try Data("changed".utf8).write(to: folder.appendingPathComponent("late.txt"))
            try manager.finishFleetReview(request, result: .success(approval))
            XCTAssertEqual(try manager.store.checkHistory(workerId: worker.id).first?.state, .error)
            try manager.store.recheck(worker.id)
            try manager.runFleetChecks()
            let next = try XCTUnwrap(manager.nextFleetReview())
            try manager.finishFleetReview(next, result: .success(FleetVerdict.parse(#"{"approved":false,"summary":"Fix this"}"#)))
            XCTAssertEqual(try manager.store.checkHistory(workerId: worker.id).first?.state, .changesRequested)
            XCTAssertThrowsError(try manager.adoptFleetWorker(worker))
        }
    }
}

extension FleetPlanTests {
    func testProviderUsageAndResumedCodexTotals() throws {
        let claude = NativeAgent.claude.events(line: Data(#"{"type":"result","usage":{"input_tokens":4,"cache_creation_input_tokens":3,"cache_read_input_tokens":2,"output_tokens":5},"total_cost_usd":0.04}"#.utf8))
        XCTAssertEqual(claude.first, .usage(FleetUsage(tokens: 14, bytes: 0, reportedUSD: 0.04)))
        let gemini = NativeAgent.gemini.events(line: Data(#"{"type":"result","status":"success","stats":{"total_tokens":25}}"#.utf8))
        XCTAssertEqual(gemini.first, .usage(FleetUsage(tokens: 25, bytes: 0)))
        var session = AgentSession(worktreeId: "test", provider: .codex)
        var first = AgentTurn()
        for value in [52, 70, 70, 65] {
            try first.apply(.usage(FleetUsage(tokens: value, bytes: 0), threadTotal: true), to: &session)
        }
        XCTAssertEqual(first.usage?.tokens, 70)
        var resumed = AgentTurn()
        var restored = try JSONDecoder().decode(AgentSession.self, from: JSONEncoder().encode(session))
        for value in [70, 80, 110] {
            try resumed.apply(.usage(FleetUsage(tokens: value, bytes: 0), threadTotal: true), to: &restored)
        }
        XCTAssertEqual(resumed.usage?.tokens, 40)
    }

    func testBudgetIncludesPlanningAndNeverPublishesBlockedDraft() throws {
        XCTAssertThrowsError(try FleetBudget(tokens: 0).validate())
        XCTAssertThrowsError(try FleetBudget(usd: 2).validate())
        XCTAssertThrowsError(try FleetBudget(usdPerMillion: .infinity).validate())
        try fixture { manager, original in
            var plan = original
            plan.planningUsage = FleetUsage(tokens: 100, bytes: 0)
            plan.budget = FleetBudget(tokens: 100)
            try manager.store.saveDraft(plan, replacing: original)
            XCTAssertThrowsError(try manager.dispatchPlan(plan, expected: [1,2]) { XCTFail() }) {
                XCTAssertTrue($0 is FleetBudgetError)
            }
            XCTAssertTrue(try manager.store.listFleetWorkers().isEmpty)
            XCTAssertEqual(try manager.store.listWorktrees().count, 2)
        }
    }

    func testBudgetReplaysOnceAndSurvivesReopening() throws {
        try fixture { manager, original in
            let db = manager.store
            var plan = original
            plan.budget = FleetBudget(usd: 0.011, usdPerMillion: 10)
            try db.saveDraft(plan, replacing: original)
            try manager.dispatchPlan(plan, expected: [1,2]) {}
            for n in [12, 100, 100] {
                try db.meterUsage(FleetUsage(tokens: n, bytes: 0), worker: plan.workerId(1), key: "turn")
            }
            try db.meterUsage(FleetUsage(tokens: 500, bytes: 0, reportedUSD: 0.01), worker: plan.workerId(2), key: "turn")
            let copy = try ToolulaDatabase(layout: manager.layout)
            let meter = try copy.acceptanceReport(runId: plan.id).meter
            XCTAssertEqual(meter.total.requests, 2)
            XCTAssertEqual(meter.total.tokens, 600)
            XCTAssertEqual(meter.total.usd, 0.011)
            XCTAssertTrue(meter.paused)
            XCTAssertTrue(try copy.pausedFleet(worker: plan.workerId(1)))
            try copy.setBudget(FleetBudget(tokens: 700), for: plan)
            XCTAssertThrowsError(try db.setBudget(FleetBudget(), for: plan))
            XCTAssertFalse(try db.pausedFleet(worker: plan.workerId(1)))
            try db.meterUsage(FleetUsage(tokens: nil, bytes: 300), worker: plan.workerId(1), key: "repair")
            let updated = try db.acceptanceReport(runId: plan.id).meter
            XCTAssertEqual(updated.total.unpricedTokens, 200)
            XCTAssertEqual(updated.total.estimatedTokens, 100)
            XCTAssertTrue(updated.paused)
        }
    }

    func testBudgetDefersReviewUntilRaised() throws {
        try checkedFixture(review: true) { manager, plan, worker, folder, _ in
            let db = manager.store
            try writeTest(folder, expression: "True")
            try db.meterUsage(FleetUsage(tokens: 200, bytes: 0), worker: worker.id, key: "turn")
            try db.setBudget(FleetBudget(tokens: 200), for: plan)
            try manager.runFleetChecks()
            XCTAssertNil(try manager.nextFleetReview())
            XCTAssertEqual(try db.checkHistory(workerId: worker.id).first?.state, .awaitingReview)
            try db.setBudget(FleetBudget(tokens: 300), for: XCTUnwrap(db.fleetPlan(runId: plan.id)))
            let request = try XCTUnwrap(manager.nextFleetReview())
            try manager.finishFleetReview(request, result: .failure(FleetCheckError.invalidReview),
                                          usage: FleetUsage(tokens: 100, bytes: 0))
            let meter = try db.acceptanceReport(runId: plan.id).meter
            XCTAssertEqual(meter.reviews[worker.id]?.tokens, 100)
            XCTAssertTrue(meter.paused)
        }
    }
}

extension FleetPlanTests {
    func testCheckpointSurvivesInterruptionAndGuardsAgainstStaleWriters() throws {
        try fixture { manager, plan in
            let db = manager.store
            try db.db.exec("DROP TABLE fleet_checkpoints")
            try db.db.setUserVersion(34)
            let other = WorkspaceManager(store: try ToolulaDatabase(layout: manager.layout), layout: manager.layout)
            XCTAssertEqual(try other.store.db.userVersion, 39)
            try manager.dispatchPlan(plan, expected: [1,2]) {}
            let workers = try db.listFleetWorkers().sorted { $0.id < $1.id }
            let root = try XCTUnwrap(db.worktree(id: plan.parentId))
            let a = try XCTUnwrap(db.worktree(id: workers[0].worktreeId))
            let b = try XCTUnwrap(db.worktree(id: workers[1].worktreeId))
            XCTAssertThrowsError(try manager.taskContext(cwd: root.path))
            XCTAssertThrowsError(try manager.checkpointTask(revision: 0, done: "x", verification: "n/a", next: " ", cwd: a.path))
            XCTAssertThrowsError(try manager.checkpointTask(revision: 0, done: "x", verification: "n/a",
                                                           next: String(repeating: "图", count: 342), cwd: a.path))
            XCTAssertEqual(try manager.taskContext(cwd: a.path).revision, 0)
            let initial = try manager.checkpointTask(revision: 0, done: "index schema", verification: "failed",
                                                     next: "repair index", blocker: "missing id", cwd: a.path)
            XCTAssertEqual(initial.revision, 1)
            XCTAssertTrue(plan.ready(try db.listFleetWorkers()).isEmpty)
            try AgentRuntime(store: db).cancel(XCTUnwrap(workers[0].nativeSessionID))
            try db.syncFleetSessions()
            let context = try other.taskContext(cwd: a.path)
            XCTAssertEqual(context.current.status, .failed)
            XCTAssertEqual(context.current.lastCheckpoint?.next, "repair index")
            XCTAssertEqual(context.assignment.acceptance, "Index persists")
            XCTAssertFalse(try other.taskContext(cwd: b.path).instructions().contains("missing id"))
            let sid = try XCTUnwrap(workers[0].nativeSessionID)
            let session = try XCTUnwrap(db.agentSession(id: sid, worktreeId: a.id))
            let brief = AgentHandoff.brief(session, directory: a.path, to: .claude, git: nil, fleet: context)
            XCTAssertTrue(brief.contains("建议下一步 · repair index"))
            XCTAssertTrue(brief.contains("阻塞 · missing id"))
            _ = try other.checkpointTask(revision: 1, done: "added id", verification: "passed", next: "review", cwd: a.path)
            XCTAssertThrowsError(try manager.checkpointTask(revision: 1, done: "old", verification: "old", next: "repeat", cwd: a.path))
            XCTAssertEqual(try db.latestFleetCheckpoints()[workers[0].id]?.revision, 2)
            XCTAssertNil(try manager.taskContext(cwd: a.path).current.lastCheckpoint?.blocker)
            XCTAssertEqual(try db.acceptanceReport(runId: plan.id).tasks[0].checkpoints.map(\.revision), [2,1])
            var discarded = workers[0]
            discarded.status = .discarded
            try db.upsertFleetWorker(discarded)
            XCTAssertThrowsError(try other.checkpointTask(revision: 2, done: "x", verification: "n/a", next: "x", cwd: a.path))
        }
    }

    func testTransitiveHandoffPreservesReceiptsWithoutForwardingOtherInboxes() throws {
        try fixture { manager, original in
            let db = manager.store
            var plan = original
            plan.proposal.tasks[1].dependsOn = [1]
            plan.proposal.tasks[2].dependsOn = [2]
            try db.saveDraft(plan, replacing: original)
            for number in 1...3 {
                try manager.dispatchPlan(plan, expected: [number]) {}
                let worker = try XCTUnwrap(db.listFleetWorkers().first { $0.id == plan.workerId(number) })
                let tree = try XCTUnwrap(db.worktree(id: worker.worktreeId))
                let id = try XCTUnwrap(worker.nativeSessionID)
                var session = try XCTUnwrap(db.agentSession(id: id, worktreeId: tree.id))
                if number == 3 {
                    let prompt = try XCTUnwrap(session.entries.first?.text)
                    XCTAssertTrue(prompt.contains("schema v1"))
                    XCTAssertTrue(prompt.contains("UI v2"))
                    XCTAssertFalse(prompt.contains("only-for-ui"))
                    let context = try manager.taskContext(cwd: tree.path)
                    XCTAssertEqual(context.prerequisites.map(\.task), [1,2])
                    XCTAssertTrue(context.prerequisites.allSatisfy { $0.mergedCommit != nil })
                    return
                }
                if number == 1 { _ = try manager.messageTask(2, body: "only-for-ui", cwd: tree.path) }
                _ = try manager.checkpointTask(revision: 0, done: number == 1 ? "schema v1" : "UI v2",
                                               verification: "pending", next: "check QA", cwd: tree.path)
                session.entries.append(AgentEntry(.assistant, "Ready for review"))
                session.busy = false
                try db.db.run("DELETE FROM agent_turns WHERE session_id=?", [.text(id.uuidString)])
                try db.saveAgentSession(session)
                try Data(worker.role.utf8).write(to: URL(fileURLWithPath: tree.path).appendingPathComponent(worker.role))
                try db.syncFleetSessions()
                let reviewed = try XCTUnwrap(db.listFleetWorkers().first { $0.id == worker.id })
                _ = try manager.adoptFleetWorker(reviewed)
                XCTAssertThrowsError(try manager.checkpointTask(revision: 1, done: "late", verification: "n/a", next: "late", cwd: tree.path))
            }
        }
    }
}

extension FleetPlanTests {
    func testManualTransferClaimsWorkerOnlyOnSuccessfulFirstSend() throws {
        try fixture { manager, original in
            let plan = try started(manager, original, automatic: false)
            let db = manager.store
            let runtime = AgentRuntime(store: db)
            func owner() throws -> FleetWorkerRecord {
                try XCTUnwrap(db.listFleetWorkers().first { $0.id == plan.workerId(1) })
            }
            let worker = try owner()
            let tree = try XCTUnwrap(db.worktree(id: worker.worktreeId))
            let sid = try XCTUnwrap(worker.nativeSessionID)
            let old = try XCTUnwrap(db.agentSession(id: sid, worktreeId: tree.id))
            let obsolete = try XCTUnwrap(db.prepareFleetTransfer(from: old))
            _ = try manager.checkpointTask(revision: 0, done: "index", verification: "pending", next: "check id", cwd: tree.path)
            let transfer = try XCTUnwrap(db.prepareFleetTransfer(from: old))
            let new = AgentSession(worktreeId: tree.id, provider: .claude)
            try db.saveAgentSession(new)
            XCTAssertThrowsError(try runtime.submit(new, prompt: "stale", takingOver: obsolete, launch: {}))
            XCTAssertThrowsError(try runtime.submit(new, prompt: "fail", takingOver: transfer, launch: { throw FleetPlanError.unavailable }))
            XCTAssertEqual(try owner(), worker)
            XCTAssertEqual(try db.agentSession(id: sid, worktreeId: tree.id)?.entries.last?.id, old.entries.last?.id)
            let approved = try runtime.setConfirmation(true, for: old)
            let ready = try XCTUnwrap(db.prepareFleetTransfer(from: approved))
            let brief = AgentHandoff.brief(approved, directory: tree.path, to: .claude, fleet: ready.context)
            let submitted = try runtime.submit(new, prompt: brief, takingOver: ready, launch: { XCTFail() })
            XCTAssertTrue(submitted.busy)
            XCTAssertEqual(try runtime.active().first?.state, .awaitingApproval)
            XCTAssertEqual(try owner().nativeSessionID, new.id)
            XCTAssertEqual(try owner().runner, .claudeCode)
            let marker = try XCTUnwrap(db.agentSession(id: sid, worktreeId: tree.id)?.entries.last)
            XCTAssertEqual(AgentRelay.relayed(marker)?.1, new.id)
            XCTAssertEqual(try manager.taskContext(cwd: tree.path).current.lastCheckpoint?.next, "check id")
            XCTAssertThrowsError(try manager.checkFleetWorker(worker, merging: false))
            XCTAssertThrowsError(try runtime.submit(AgentSession(worktreeId: tree.id, provider: .gemini),
                                                    prompt: "double", takingOver: ready, launch: {}))
            // The recipient gets notes sent after the draft was made, including after approval.
            let peer = try XCTUnwrap(db.listFleetWorkers().first { $0.id == plan.workerId(2) })
            let peerTree = try XCTUnwrap(db.worktree(id: peer.worktreeId))
            _ = try manager.messageTask(1, body: "late-note", cwd: peerTree.path)
            try runtime.decide(XCTUnwrap(runtime.reviews().first?.id), allow: true, launch: {})
            let cli = manager.layout.root.appendingPathComponent("scripted-claude")
            try """
            #!/bin/sh
            set -eu
            IFS= read -r line
            echo "$line" | grep -q late-note
            echo "$line" | grep -q 'check id'
            echo '{"type":"system","subtype":"init","session_id":"\(UUID().uuidString)"}'
            echo '{"type":"result","is_error":false,"result":"Confirmed index"}'
            """.write(to: cli, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
            let drained = expectation(description: "replacement turn finished")
            Task {
                defer { drained.fulfill() }
                do { try await runtime.drain(executable: cli.path) }
                catch { XCTFail(error.localizedDescription) }
            }
            wait(for: [drained], timeout: 15)
            try db.syncFleetSessions()
            XCTAssertEqual(try owner().status, .inReview)
            XCTAssertEqual(try owner().id, worker.id)
            _ = try manager.adoptFleetWorker(owner())
            XCTAssertEqual(try db.receipt(for: worker.id)?.summary, "Confirmed index")
        }
    }

    private func crash(_ db: ToolulaDatabase, _ id: UUID) throws {
        XCTAssertEqual(try db.db.run("UPDATE agent_turns SET owner_pid=2147483647 WHERE session_id=?",
                                     [.text(id.uuidString)]), 1)
    }

    func testRecoveryKeepsWorkspaceProgressApprovalAndLateNotes() throws {
        try fixture { manager, original in
            let plan = try started(manager, original, automatic: false)
            let db = manager.store
            let runtime = AgentRuntime(store: db)
            XCTAssertNil(try db.fleetPlan(runId: plan.id)?.backup)
            XCTAssertThrowsError(try db.setFleetBackup(.codex, for: plan))
            try db.setFleetBackup(.claude, for: plan)
            XCTAssertThrowsError(try db.setFleetBackup(.gemini, for: plan))
            func owner() throws -> FleetWorkerRecord {
                try XCTUnwrap(db.listFleetWorkers().first { $0.id == plan.workerId(1) })
            }
            let worker = try owner()
            let tree = try XCTUnwrap(db.worktree(id: worker.worktreeId))
            let sid = try XCTUnwrap(worker.nativeSessionID)
            let old = try XCTUnwrap(db.agentSession(id: sid, worktreeId: tree.id))
            _ = try db.saveProjectMemory("team-convention", projectId: tree.projectId, revision: 0)
            _ = try manager.checkpointTask(revision: 0, done: "indexed", verification: "pending", next: "check id", cwd: tree.path)
            var running = try runtime.submit(old, prompt: "keep names stable", requireApproval: true, launch: {})
            try runtime.decide(XCTUnwrap(runtime.reviews().first?.id), allow: true, launch: {})
            let turn = try XCTUnwrap(running.entries.last?.id.uuidString)
            running.entries += [.init(.assistant, "index landed"), .init(.tool, "Edit", detail: "Index.swift\nprivate-patch", succeeded: true)]
            try db.writeAgentSession(running, turn: turn)
            try crash(db, sid)
            try runtime.recover(installed: { $0 == .claude })
            let reopened = try ToolulaDatabase(layout: manager.layout)
            try AgentRuntime(store: reopened).recover(installed: { _ in true })
            let next = try XCTUnwrap(owner().nativeSessionID)
            XCTAssertNotEqual(next, sid)
            XCTAssertEqual(try owner().worktreeId, tree.id)
            XCTAssertEqual(try owner().runner, .claudeCode)
            let marker = try XCTUnwrap(db.agentSession(id: sid, worktreeId: tree.id)?.entries.last)
            XCTAssertEqual(AgentRelay.relayed(marker)?.1, next)
            XCTAssertEqual(try runtime.active().map(\.state), [.awaitingApproval])
            let request = try XCTUnwrap(runtime.reviews().first)
            XCTAssertEqual(request.sessionId, next)
            XCTAssertTrue(request.detail.contains("index landed"))
            XCTAssertFalse(request.detail.contains("private-patch"))
            XCTAssertEqual(try db.listMailboxMessages(runId: plan.id).filter { $0.id.hasPrefix("recovery_") }.count, 1)
            let peer = try XCTUnwrap(db.listFleetWorkers().first { $0.id == plan.workerId(2) })
            let peerTree = try XCTUnwrap(db.worktree(id: peer.worktreeId))
            _ = try manager.messageTask(1, body: "late-note", cwd: peerTree.path)
            try runtime.decide(request.id, allow: true, launch: {})
            let cli = manager.layout.root.appendingPathComponent("scripted-backup")
            try """
            #!/bin/sh
            set -eu
            test -f Index
            IFS= read -r line
            for key in 'late-note' 'index landed' 'keep names stable' 'check id' 'team-convention' 'Index persists' 'Index.swift'; do
              echo "$line" | grep -q "$key"
            done
            if echo "$line" | grep -q 'private-patch'; then exit 1; fi
            echo '{"type":"system","subtype":"init","session_id":"\(UUID().uuidString)"}'
            echo '{"type":"result","is_error":false,"result":"Confirmed recovery"}'
            """.write(to: cli, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
            let drained = expectation(description: "backup finished")
            Task {
                defer { drained.fulfill() }
                do { try await runtime.drain(executable: cli.path) }
                catch { XCTFail(error.localizedDescription) }
            }
            wait(for: [drained], timeout: 15)
            try db.syncFleetSessions()
            XCTAssertEqual(try owner().status, .inReview)
            XCTAssertEqual(try db.workerProgress(worker.id).map(\.state), [.returned, .interrupted])
            _ = try manager.adoptFleetWorker(owner())
            XCTAssertEqual(try db.receipt(for: worker.id)?.summary, "Confirmed recovery")
        }
    }

    func testRecoveryOneAutomaticTransferPerWorkerEvenIfBackupChanges() throws {
        try fixture { manager, original in
            let db = manager.store
            var plan = original
            plan.backup = .claude
            try db.saveDraft(plan, replacing: original)
            try manager.dispatchPlan(plan, expected: [1,2]) {}
            let runtime = AgentRuntime(store: db)
            func first() throws -> UUID {
                try XCTUnwrap(db.listFleetWorkers().first { $0.id == plan.workerId(1) }?.nativeSessionID)
            }
            let source = try first()
            try crash(db, source)
            // A second helper sees the same durable ticket before the first can claim it.
            let competitor = AgentRuntime(store: try ToolulaDatabase(layout: manager.layout))
            var raced = false
            try runtime.recover(installed: { _ in
                raced = true
                do { try competitor.recover(installed: { _ in true }) }
                catch { XCTFail(error.localizedDescription) }
                return true
            })
            XCTAssertTrue(raced)
            XCTAssertEqual(try runtime.active().count, 2)
            XCTAssertEqual(try db.listMailboxMessages(runId: plan.id).filter { $0.id.hasPrefix("recovery_") }.count, 1)
            let replacement = try first()
            XCTAssertNotEqual(replacement, source)
            try db.setFleetBackup(.gemini, for: plan)
            try crash(db, replacement)
            try runtime.recover(installed: { _ in true })
            XCTAssertEqual(try first(), replacement)
            XCTAssertEqual(try db.agentProgress(session: replacement).first?.state, .interrupted)
            XCTAssertEqual(try db.db.query("SELECT * FROM fleet_recoveries").count, 1)
        }
    }

    func testRecoveryGuardsAndUnavailableBackupPreserveOwnership() throws {
        try fixture { manager, original in
            let db = manager.store
            var plan = try started(manager, original, automatic: false)
            let runtime = AgentRuntime(store: db)
            let worker = try XCTUnwrap(db.listFleetWorkers().first)
            let sid = try XCTUnwrap(worker.nativeSessionID)
            for reason in ["disabled", "paused", "cancel", "review", "unknown", "declined", "queued", "budget", "missing"] {
                if reason == "paused" {
                    try db.setFleetBackup(.claude, for: plan)
                    plan.backup = .claude
                    try db.setAutonomyPaused(true)
                }
                let session = try XCTUnwrap(db.agentSession(id: sid, worktreeId: worker.worktreeId))
                var running = try runtime.submit(session, prompt: reason, requireApproval: reason == "declined", launch: {})
                let turn = try XCTUnwrap(running.entries.last?.id.uuidString)
                let queued = reason == "queued" ? try runtime.addToQueue(sid, text: "hold this") : nil
                if reason == "declined" {
                    try runtime.decide(XCTUnwrap(runtime.reviews().first?.id), allow: false)
                } else {
                    if reason == "review" {
                        try db.db.run("""
                            INSERT INTO agent_reviews(id,session_id,turn_id,provider_key,directory,tool,detail)
                            VALUES ('test',?,?,'gate','','Edit','')
                            """, [.text(sid.uuidString), .text(turn)])
                        try db.db.run("DELETE FROM agent_reviews WHERE id='test'")
                    }
                    if reason == "unknown" {
                        running.entries.append(.init(.tool, "Edit", detail: "Pending.swift"))
                        try db.writeAgentSession(running, turn: turn)
                    }
                    if reason == "budget" {
                        var budget = FleetBudget()
                        budget.tokens = 1
                        try db.setBudget(budget, for: plan)
                        plan.budget = budget
                        try db.meterUsage(FleetUsage(tokens: 2, bytes: 0), worker: worker.id, key: "usage")
                    }
                    try crash(db, sid)
                    if reason == "cancel" { try runtime.cancel(sid) }
                }
                try runtime.recover(installed: { _ in reason != "missing" })
                XCTAssertEqual(try db.listFleetWorkers().first { $0.id == worker.id }?.nativeSessionID, sid, reason)
                XCTAssertEqual(try db.db.query("SELECT * FROM fleet_recoveries").count, reason == "missing" ? 1 : 0, reason)
                if let queued {
                    XCTAssertEqual(try runtime.queue(sid).map(\.held), [true])
                    XCTAssertEqual(try runtime.takeFromQueue(queued), "hold this")
                }
                if reason == "paused" { try db.setAutonomyPaused(false) }
                if reason == "budget" { try db.setBudget(FleetBudget(), for: plan) }
            }
            XCTAssertNotNil(try db.db.query("SELECT error FROM fleet_recoveries").first?.string("error"))
            XCTAssertEqual(try db.listMailboxMessages(runId: plan.id).filter { $0.id.hasPrefix("recovery_") }.count, 1)
        }
    }

    func testMultiHopRecoveryChainAdvancesSkipsUnavailableAndStopsAtExhaustion() throws {
        try fixture { manager, original in
            let db = manager.store
            var plan = original
            plan.setBackupChain([.claude, .gemini, .opencode])
            try db.saveDraft(plan, replacing: original)
            XCTAssertEqual(plan.backup, .claude)
            XCTAssertEqual(plan.backupChain, [.claude, .gemini, .opencode])
            XCTAssertThrowsError(try db.setFleetBackupChain([.claude, .claude], for: plan))
            XCTAssertThrowsError(try db.setFleetBackupChain([.codex], for: plan))
            try manager.dispatchPlan(plan, expected: [1, 2]) {}
            let runtime = AgentRuntime(store: db)
            func owner() throws -> FleetWorkerRecord {
                try XCTUnwrap(db.listFleetWorkers().first { $0.id == plan.workerId(1) })
            }
            let first = try XCTUnwrap(try owner().nativeSessionID)
            try crash(db, first)
            // Claude is unavailable -> falls straight through to Gemini inside one recover().
            try runtime.recover(installed: { $0 != .claude })
            let second = try XCTUnwrap(try owner().nativeSessionID)
            XCTAssertNotEqual(second, first)
            XCTAssertEqual(try owner().runner, .gemini)
            let hopsAfterFirst = try db.fleetRecoveries(runId: plan.id)
            XCTAssertEqual(hopsAfterFirst.map(\.hop), [1, 2])
            XCTAssertEqual(hopsAfterFirst[0].target, .claude)
            XCTAssertNotNil(hopsAfterFirst[0].error)
            XCTAssertEqual(hopsAfterFirst[1].target, .gemini)
            XCTAssertEqual(hopsAfterFirst[1].successor, second)

            // Gemini fails -> advances to OpenCode (hop 3) with concurrent competitor racing.
            try crash(db, second)
            let competitor = AgentRuntime(store: try ToolulaDatabase(layout: manager.layout))
            try runtime.recover(installed: { _ in
                do { try competitor.recover(installed: { _ in true }) }
                catch { XCTFail(error.localizedDescription) }
                return true
            })
            let third = try XCTUnwrap(try owner().nativeSessionID)
            XCTAssertNotEqual(third, second)
            XCTAssertEqual(try owner().runner, .custom)
            XCTAssertEqual(try owner().modelId, NativeAgent.opencode.name)
            let hopsAfterSecond = try db.fleetRecoveries(runId: plan.id)
            XCTAssertEqual(hopsAfterSecond.count, 3)
            XCTAssertEqual(hopsAfterSecond[2].sourceProvider, .gemini)
            XCTAssertEqual(hopsAfterSecond[2].target, .opencode)
            XCTAssertEqual(hopsAfterSecond[2].successor, third)

            // OpenCode fails -> chain exhausted (3 == chain.count), no loop back to Codex.
            try crash(db, third)
            try runtime.recover(installed: { _ in true })
            XCTAssertEqual(try owner().nativeSessionID, third)
            XCTAssertEqual(try db.fleetRecoveries(runId: plan.id).count, 3)
        }
    }

    func testSchemaUpgradeFrom37PreservesRecoveryRowAndTimestamp() throws {
        try fixture { manager, original in
            let db = manager.store
            let plan = try started(manager, original, automatic: false)
            let worker = try XCTUnwrap(db.listFleetWorkers().first { $0.id == plan.workerId(1) })
            let sid = try XCTUnwrap(worker.nativeSessionID)
            let successor = UUID()
            let when = Date(timeIntervalSince1970: 1_766_000_000)
            try db.addMailboxMessage(MailboxMessage(
                id: "recovery_turn-legacy", runId: plan.id, workerId: worker.id, worktreeId: worker.worktreeId,
                fromName: "Codex", toName: "fleet", kind: .handoff, title: "Claude Code",
                body: "quota", resolved: true, createdAt: when
            ))
            try db.db.exec("""
                DROP TABLE IF EXISTS project_memory_dismissed;
                DROP TABLE fleet_recoveries;
                CREATE TABLE fleet_recoveries (
                    worker_id TEXT PRIMARY KEY REFERENCES fleet_workers(id) ON DELETE CASCADE,
                    source_session TEXT NOT NULL, source_turn TEXT NOT NULL, target TEXT NOT NULL,
                    reason TEXT NOT NULL, successor TEXT, successor_turn TEXT UNIQUE, error TEXT
                );
                """)
            try db.db.run("""
                INSERT INTO fleet_recoveries(worker_id,source_session,source_turn,target,reason,successor,successor_turn,error)
                VALUES(?,?,?,?,?,?,?,NULL)
                """, [.text(worker.id), .text(sid.uuidString), .text("turn-legacy"), .text("claude"),
                      .text("quota"), .text(successor.uuidString), .text("next-turn")])
            try db.db.setUserVersion(37)
            let upgraded = try ToolulaDatabase(layout: manager.layout)
            XCTAssertEqual(try upgraded.db.userVersion, 39)
            let rows = try upgraded.fleetRecoveries(runId: plan.id)
            XCTAssertEqual(rows.count, 1)
            XCTAssertEqual(rows[0].hop, 1)
            XCTAssertEqual(rows[0].sourceProvider, .codex)
            XCTAssertEqual(rows[0].target, .claude)
            XCTAssertEqual(rows[0].successor, successor)
            XCTAssertEqual(rows[0].createdAt.timeIntervalSince1970, when.timeIntervalSince1970, accuracy: 0.01)
        }
    }
}
