import XCTest
@testable import ToolulaCore

final class ContinuityTests: XCTestCase {
    let layout = CorePathLayout(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    var db: ToolulaDatabase!
    var runtime: AgentRuntime!
    var tree: WorktreeRecord!

    override func setUpWithError() throws {
        db = try ToolulaDatabase(layout: layout)
        runtime = AgentRuntime(store: db)
        let project = try WorkspaceManager(store: db, layout: layout).addProject(path: layout.root.path, kind: .folder)
        tree = try XCTUnwrap(db.listWorktrees(projectId: project.id).first)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: layout.root) }

    func testCrashAfterSteeringRecoversOneTurnWithoutRawToolData() throws {
        var session = try runtime.submit(AgentSession(worktreeId: tree.id, provider: .codex), prompt: "index", launch: {})
        let turn = try XCTUnwrap(session.entries.first?.id.uuidString)
        try db.db.exec("UPDATE agent_turns SET owner_pid=2147483647")
        session.entries += [.init(.assistant, "index implemented"), .init(.tool, "Edit", detail: "Index.swift\nraw-body", succeeded: true),
                            .init(.tool, "Diff", detail: "#1  UPDATE  \"UI.swift\"\n\n── #1 ──\npatch-secret", succeeded: true),
                            .init(.tool, "dangerous-command", detail: "private stdout", succeeded: false),
                            .init(.user, "test the index", detail: AgentEntry.steered), .init(.tool, "unconfirmed"),
                            .init(.terminal, "terminal-secret")]
        try db.db.transaction {
            try db.writeAgentSession(session, turn: turn)
            try db.observeProgress(session, turn: turn, state: .running)
        }
        let other = try ToolulaDatabase(layout: layout)
        XCTAssertEqual(try other.agentProgress(session: session.id).first?.state, .running)
        try AgentRuntime(store: other).recover()
        try runtime.recover()
        let history = try db.agentProgress(session: session.id)
        XCTAssertEqual(history.count, 1)
        let record = try XCTUnwrap(history.first)
        XCTAssertEqual(record.state, .interrupted)
        XCTAssertEqual(record.lastResponse, "index implemented")
        XCTAssertEqual(record.files, ["Index.swift", "#1  UPDATE  \"UI.swift\""])
        XCTAssertEqual([record.succeeded, record.failed, record.unresolved], [2,1,1])
        let json = String(decoding: try JSONEncoder().encode(record), as: UTF8.self)
        for word in ["secret","private stdout","dangerous-command","raw-body"] { XCTAssertFalse(json.contains(word)) }
        XCTAssertTrue(try runtime.active().isEmpty)
    }

    func testApprovalFreezesScopeAndClearRevokesPendingMemory() throws {
        let session = AgentSession(worktreeId: tree.id, provider: .claude)
        let first = try db.saveProjectMemory("use Swift", projectId: tree.projectId, revision: 0)
        let pending = try runtime.submit(session, prompt: "write tests", requireApproval: true, launch: {})
        XCTAssertTrue(try XCTUnwrap(runtime.reviews().first).detail.contains("use Swift"))
        XCTAssertEqual(pending.entries.first?.text, "write tests")
        XCTAssertEqual(try db.memoryForTurn(pending, submitted: false)?.text, first.text)
        let other = try ToolulaDatabase(layout: layout)
        let second = try other.saveProjectMemory("unapproved update", projectId: tree.projectId, revision: first.revision)
        XCTAssertThrowsError(try db.saveProjectMemory("stale", projectId: tree.projectId, revision: first.revision))
        XCTAssertNil(try db.memoryForTurn(pending, submitted: false))
        try runtime.decide(XCTUnwrap(runtime.reviews().first?.id), allow: false)
        XCTAssertEqual(try db.agentProgress(session: session.id).first?.state, .declined)
        let cleared = try db.saveProjectMemory("", projectId: tree.projectId, revision: second.revision)
        XCTAssertEqual(try other.memoryHistory(projectId: tree.projectId).map(\.text), [""])
        XCTAssertNil(try other.memoryForTurn(pending, submitted: true))
        XCTAssertEqual(cleared.revision, 3)
        XCTAssertThrowsError(try other.saveProjectMemory("stale", projectId: tree.projectId, revision: 0))
    }

    func testMigrationProjectIsolationHistoryAndDutyExclusion() throws {
        let sid = AgentSession(worktreeId: tree.id, provider: .codex)
        try db.saveAgentSession(sid)
        try db.db.exec("DROP TABLE project_memory; DROP TABLE agent_progress; PRAGMA user_version=35")
        let upgraded = try ToolulaDatabase(layout: layout)
        XCTAssertEqual(try upgraded.db.userVersion, 39)
        XCTAssertNotNil(try upgraded.agentSession(id: sid.id, worktreeId: tree.id))
        for i in 0..<24 {
            _ = try upgraded.saveProjectMemory("rule-\(i)", projectId: tree.projectId, revision: i)
        }
        XCTAssertEqual(try db.memoryHistory(projectId: tree.projectId).count, 20)
        XCTAssertEqual(try db.memoryForTurn(sid, submitted: true)?.text, "rule-23")
        let other = layout.root.appendingPathComponent("Second")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        let project = try WorkspaceManager(store: db, layout: layout).addProject(path: other.path, kind: .folder)
        let another = try XCTUnwrap(db.listWorktrees(projectId: project.id).first)
        XCTAssertNil(try db.memoryForTurn(AgentSession(worktreeId: another.id, provider: .claude), submitted: true))
        var restricted = sid
        restricted.duty = AgentDuty(position: "p", title: "duty", readable: nil, web: false, usd: 1, workspace: nil)
        XCTAssertNil(try db.memoryForTurn(restricted, submitted: true))
        for invalid in [String(repeating: "a", count: 4097), "a\0b"] {
            XCTAssertThrowsError(try db.saveProjectMemory(invalid, projectId: tree.projectId, revision: 24))
        }
    }

    func testMemoryReachesActualProcessAndProgressStaysOutOfTranscript() async throws {
        try db.saveProjectMemory("shared-index-protocol", projectId: tree.projectId, revision: 0)
        let cli = layout.root.appendingPathComponent("test-cli")
        try """
        #!/bin/sh
        set -eu
        IFS= read -r line
        echo "$line" | grep -q 'shared-index-protocol'
        echo '{"type":"system","subtype":"init","session_id":"\(UUID().uuidString)"}'
        echo '{"type":"result","is_error":false,"result":"Confirmed memory"}'
        """.write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        let active = try runtime.submit(AgentSession(worktreeId: tree.id, provider: .claude), prompt: "verify", launch: {})
        try await runtime.drain(executable: cli.path)
        let session = try XCTUnwrap(db.agentSession(id: active.id, worktreeId: tree.id))
        XCTAssertEqual(session.entries.map(\.text), ["verify", "Confirmed memory"])
        let record = try XCTUnwrap(db.agentProgress(session: active.id).first)
        XCTAssertEqual(record.state, .returned)
        XCTAssertEqual(record.lastResponse, "Confirmed memory")
        _ = try runtime.submit(session, prompt: "stop", launch: {})
        try runtime.cancel(active.id)
        XCTAssertEqual(try db.agentProgress(session: active.id).map(\.state), [.cancelled, .returned])
    }

    func testTimelineAggregatesRecoveryCheckpointMergeAndRemaining() throws {
        let proposal = try FleetProposal.parse(#"""
        {"title":"Photo App","tasks":[
          {"id":1,"role":"UI","task":"Build grid","acceptance":"Renders","dependsOn":[]},
          {"id":2,"role":"Index","task":"Dedupe","acceptance":"Unique","dependsOn":[1]}
        ]}
        """#)
        var plan = FleetPlan(parentId: tree.id, goal: "Photo App", model: "local", proposal: proposal, provider: .codex)
        plan.setBackupChain([.claude, .gemini])
        try db.saveDraft(plan, replacing: nil)
        let run = FleetRunRecord(id: plan.id, title: proposal.title, prompt: plan.goal, projectId: tree.projectId, parentWorktreeId: tree.id, strategy: .parallelTasks, status: .running)
        try db.upsertFleetRun(run)
        try db.db.run("UPDATE fleet_plans SET run_id=id WHERE id=?", [.text(plan.id)])
        let w1 = FleetWorkerRecord(id: plan.workerId(1), runId: run.id, name: "ui", role: "UI", runner: .codex, worktreeId: tree.id, branch: "fleet/ui", status: .merged, summary: "Done")
        let w2 = FleetWorkerRecord(id: plan.workerId(2), runId: run.id, name: "idx", role: "Index", runner: .gemini, worktreeId: tree.id, branch: "fleet/idx", status: .failed, summary: "Boom")
        try db.upsertFleetWorker(w1)
        try db.upsertFleetWorker(w2)
        try db.db.run("INSERT INTO fleet_receipts(worker_id,head,summary) VALUES(?,?,?)",
                      [.text(w1.id), .text("1234567890abcdef"), .text("Adopted grid")])
        let now = Date().timeIntervalSince1970
        try db.db.run("""
            INSERT INTO fleet_recoveries(worker_id,hop,source_session,source_turn,source_provider,target,reason,successor,successor_turn,created_at)
            VALUES(?,1,?,'t1','codex','claude','quota',?,'t2',?)
            """, [.text(w2.id), .text(UUID().uuidString), .text(UUID().uuidString), .double(now)])
        _ = try db.saveProjectMemory("use sha256", projectId: tree.projectId, revision: 0)

        let snap = try db.taskTimeline(projectId: tree.projectId)
        XCTAssertEqual(snap.remaining.count, 1)
        XCTAssertEqual(snap.remaining[0].doneCount, 1)
        XCTAssertEqual(snap.remaining[0].totalCount, 2)
        XCTAssertEqual(snap.remaining[0].pendingRoles, ["#2 Index"])
        XCTAssertTrue(snap.events.contains { $0.kind == .plan && $0.runId == run.id })
        XCTAssertTrue(snap.events.contains { $0.kind == .recovery && $0.category == .handoff })
        XCTAssertTrue(snap.events.contains { $0.kind == .merged && $0.title.contains("12345678") })
        XCTAssertTrue(snap.events.contains { $0.kind == .memory && $0.category == .quality })
    }

    func testMemoryCandidatesExtractOnlyMergedFilterSecretsAndRespectDismissal() throws {
        let proposal = try FleetProposal.parse(#"""
        {"title":"Catalog","tasks":[
          {"id":1,"role":"Index","task":"Hash dedupe","acceptance":"Unique","dependsOn":[]},
          {"id":2,"role":"WIP","task":"Draft","acceptance":"Pending","dependsOn":[]}
        ]}
        """#)
        let plan = FleetPlan(parentId: tree.id, goal: "Catalog", model: "local", proposal: proposal, provider: .codex)
        try db.saveDraft(plan, replacing: nil)
        let run = FleetRunRecord(id: plan.id, title: proposal.title, prompt: plan.goal, projectId: tree.projectId, parentWorktreeId: tree.id, strategy: .parallelTasks, status: .running)
        try db.upsertFleetRun(run)
        try db.db.run("UPDATE fleet_plans SET run_id=id WHERE id=?", [.text(plan.id)])
        let merged = FleetWorkerRecord(id: plan.workerId(1), runId: run.id, name: "idx", role: "Index", runner: .codex, worktreeId: tree.id, branch: "fleet/idx", status: .merged)
        let pending = FleetWorkerRecord(id: plan.workerId(2), runId: run.id, name: "wip", role: "WIP", runner: .codex, worktreeId: tree.id, branch: "fleet/wip", status: .inReview)
        try db.upsertFleetWorker(merged)
        try db.upsertFleetWorker(pending)
        try db.db.run("INSERT INTO fleet_receipts(worker_id,head,summary) VALUES(?,?,?)",
                      [.text(merged.id), .text("abcdef1234567890"), .text("Use content SHA-256 for deduplication.\nDo not leak sk-live-secret-token")])
        try db.db.run("INSERT INTO fleet_receipts(worker_id,head,summary) VALUES(?,?,?)",
                      [.text(pending.id), .text("9999999999999999"), .text("Unaccepted draft note")])

        let initial = try db.memoryCandidates(projectId: tree.projectId)
        XCTAssertEqual(initial.map(\.text), ["Use content SHA-256 for deduplication"])
        XCTAssertFalse(initial.contains { $0.text.contains("sk-live") || $0.text.contains("Unaccepted") })

        try db.dismissMemoryCandidate(projectId: tree.projectId, fingerprint: initial[0].id)
        XCTAssertTrue(try db.memoryCandidates(projectId: tree.projectId).isEmpty)

        // Appending enforces optimistic revision and prevents stale overwrite.
        let saved = try db.appendProjectMemory(["Use SQLite WAL mode"], projectId: tree.projectId, revision: 0)
        XCTAssertEqual(saved.revision, 1)
        XCTAssertEqual(saved.text, "- Use SQLite WAL mode")
        XCTAssertThrowsError(try db.appendProjectMemory(["stale"], projectId: tree.projectId, revision: 0))
    }
}
