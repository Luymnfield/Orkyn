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
        XCTAssertEqual(try upgraded.db.userVersion, 36)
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
}
