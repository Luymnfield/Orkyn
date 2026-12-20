import XCTest
@testable import ToolulaCore

final class AgentRuntimeTests: XCTestCase {
    let layout = CorePathLayout(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    var store: ToolulaDatabase!
    var runtime: AgentRuntime!
    var tree: WorktreeRecord!

    override func setUpWithError() throws {
        store = try ToolulaDatabase(layout: layout)
        runtime = AgentRuntime(store: store)
        let manager = WorkspaceManager(store: store, layout: layout)
        let project = try manager.addProject(path: layout.root.path, kind: .folder)
        tree = try XCTUnwrap(store.listWorktrees(projectId: project.id).first)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: layout.root)
    }

    func testFailedLaunchDoesNotLeavePhantomWork() throws {
        let session = AgentSession(worktreeId: tree.id, provider: .codex)
        try store.saveAgentSession(session)
        XCTAssertThrowsError(try runtime.submit(session, prompt: "review", launch: { throw CancellationError() }))
        XCTAssertTrue(try runtime.active().isEmpty)
        let restored = try XCTUnwrap(store.agentSession(id: session.id, worktreeId: tree.id))
        XCTAssertFalse(restored.busy)
        XCTAssertTrue(restored.entries.isEmpty)
    }

    func testMissingAndFastExitingCLIsReleaseTheCheckout() async throws {
        let missing = layout.root.appendingPathComponent("missing-cli").path
        for binary in [missing, "/usr/bin/false", "/usr/bin/true"] {
            let session = AgentSession(worktreeId: tree.id, provider: .claude)
            _ = try runtime.submit(session, prompt: "review", launch: {})
            try await runtime.drain(executable: binary)
            XCTAssertTrue(try runtime.active().isEmpty)
            let saved = try XCTUnwrap(store.agentSession(id: session.id, worktreeId: tree.id))
            XCTAssertFalse(saved.busy)
            XCTAssertEqual(saved.entries.map(\.kind), [.user, .failure])
        }
    }

    func testReopenLiveTurnRejectStaleWriterAndCancelQueue() throws {
        let session = AgentSession(worktreeId: tree.id, provider: .claude)
        _ = try runtime.submit(session, prompt: "review", launch: {})
        let other = try ToolulaDatabase(layout: layout)
        let restored = try XCTUnwrap(other.agentSession(id: session.id, worktreeId: tree.id))
        XCTAssertTrue(restored.busy)
        XCTAssertEqual(restored.entries.map(\.kind), [.user])
        XCTAssertEqual(try runtime.active().first?.state, .queued)
        XCTAssertThrowsError(try AgentRuntime(store: other).submit(session, prompt: "duplicate", launch: {}))
        XCTAssertThrowsError(try other.saveAgentSession(session))
        try runtime.cancel(session.id)
        let stopped = try XCTUnwrap(other.agentSession(id: session.id, worktreeId: tree.id))
        XCTAssertFalse(stopped.busy)
        XCTAssertEqual(stopped.entries.map(\.kind), [.user, .interrupted])
        XCTAssertThrowsError(try runtime.submit(session, prompt: "stale", launch: {}))
    }

    func testRecoveryNeverReplaysClaimedWork() throws {
        let session = AgentSession(worktreeId: tree.id, provider: .codex)
        _ = try runtime.submit(session, prompt: "do once", launch: {})
        try store.db.exec("UPDATE agent_turns SET owner_pid=2147483647")
        try runtime.recover()
        try runtime.recover()
        XCTAssertTrue(try runtime.active().isEmpty)
        let restored = try XCTUnwrap(store.agentSession(id: session.id, worktreeId: tree.id))
        XCTAssertFalse(restored.busy)
        XCTAssertEqual(restored.entries.map(\.kind), [.user, .interrupted])
    }

    func testGeminiStreamReportsToolsAndPreservesSession() throws {
        var session = AgentSession(worktreeId: tree.id, provider: .gemini)
        var turn = AgentTurn()
        let id = UUID()
        let lines = [
            "{\"type\":\"init\",\"session_id\":\"\(id.uuidString)\"}",
            #"{"type":"message","role":"user","content":"echo"}"#,
            #"{"type":"message","role":"assistant","content":"Hel","delta":true}"#,
            #"{"type":"message","role":"assistant","content":"lo","delta":true}"#,
            #"{"type":"tool_use","tool_name":"read_file","tool_id":"1","parameters":{"file_path":"README.md"}}"#,
            #"{"type":"tool_result","tool_id":"1","status":"success","output":"Notes"}"#,
            #"{"type":"result","status":"success"}"#
        ]
        for line in lines {
            for event in NativeAgent.gemini.events(line: Data(line.utf8)) {
                try turn.apply(event, to: &session)
            }
        }
        XCTAssertEqual(session.entries.map(\.text), ["Hello", "read_file"])
        XCTAssertEqual(session.entries.last?.detail, "README.md\nNotes")
        XCTAssertTrue(turn.finished && turn.receivedID)
        XCTAssertEqual(session.remoteID, id)
        XCTAssertThrowsError(try turn.apply(.session(UUID()), to: &session))
    }
}

extension AgentRuntimeTests {
    func testPreflightPersistsAcrossClientsAndCannotApproveTheNextTurn() throws {
        let session = AgentSession(worktreeId: tree.id, provider: .codex)
        _ = try runtime.submit(session, prompt: "first", requireApproval: true, launch: { XCTFail() })
        let second = try ToolulaDatabase(layout: layout)
        let client = AgentRuntime(store: second)
        let item = try XCTUnwrap(client.reviews().first)
        XCTAssertEqual(item.detail, "first")
        XCTAssertTrue(try XCTUnwrap(second.agentSession(id: session.id, worktreeId: tree.id)).busy)
        XCTAssertEqual(try client.active().first?.state, .awaitingApproval)
        XCTAssertThrowsError(try store.saveAgentSession(session))
        XCTAssertThrowsError(try client.decide(item.id, allow: true, launch: { throw CancellationError() }))
        XCTAssertEqual(try runtime.reviews(), [item])
        try client.decide(item.id, allow: false)
        let reopened = try XCTUnwrap(store.agentSession(id: session.id, worktreeId: tree.id))
        XCTAssertFalse(reopened.busy)
        XCTAssertEqual(reopened.entries.last?.kind, .interrupted)
        _ = try runtime.submit(reopened, prompt: "next", launch: { XCTFail() })
        let new = try XCTUnwrap(client.reviews().first)
        XCTAssertNotEqual(new.id, item.id)
        XCTAssertThrowsError(try client.decide(item.id, allow: true, launch: { XCTFail() }))
        try client.decide(new.id, allow: true, launch: {})
        XCTAssertThrowsError(try runtime.decide(new.id, allow: true, launch: { XCTFail() }))
        XCTAssertTrue(try client.reviews().isEmpty)
        XCTAssertEqual(try runtime.active().first?.state, .queued)
        try runtime.cancel(session.id)
    }

    func testPendingApprovalDoesNotUseCapacityAndCanBeCancelled() throws {
        let session = AgentSession(worktreeId: tree.id, provider: .gemini)
        _ = try runtime.submit(session, prompt: "pending", requireApproval: true, launch: { XCTFail() })
        let item = try XCTUnwrap(runtime.reviews().first)
        XCTAssertTrue(try store.db.query("SELECT * FROM agent_turns").isEmpty)
        try runtime.cancel(session.id)
        XCTAssertTrue(try runtime.reviews().isEmpty)
        XCTAssertTrue(try runtime.active().isEmpty)
        XCTAssertThrowsError(try runtime.decide(item.id, allow: true, launch: { XCTFail() }))
    }

    func testClaudePromptPresentationAndInteractiveQuestions() {
        let info = ClaudePermissionPresentation(tool: "Bash", request: [
            "title": "\u{1B}[31mBuild\u{1B}[0m", "description": "  \u{1B}]0;hidden\u{7}Run tests ",
            "blocked_path": "/checkout", "matched_ask_rule": ["source": "project", "tool_name": "Bash"]
        ])
        XCTAssertEqual(info.context, "Build\nRun tests\n/checkout\nproject · Bash")
        XCTAssertFalse(info.personOnly)
        XCTAssertTrue(ClaudePermissionPresentation(tool: "AskUserQuestion", request: [:]).personOnly)
        XCTAssertTrue(ClaudePermissionPresentation(tool: "ExitPlanMode", request: [:]).personOnly)
        XCTAssertTrue(ClaudePermissionPresentation(tool: "mcp", request: ["requires_user_interaction": true]).personOnly)
    }

    func testWithdrawnAndInterruptedClaudeRequestsExpire() throws {
        let session = AgentSession(worktreeId: tree.id, provider: .claude)
        let submitted = try runtime.submit(session, prompt: "check", launch: {})
        let turn = try XCTUnwrap(submitted.entries.last?.id.uuidString)
        try store.db.run("UPDATE agent_turns SET owner_pid=?", [.int(Int64(getpid()))])
        let channel = AgentPermissionChannel(sql: store.db, turn: turn, directory: tree.path, writer: .nullDevice)
        for key in ["a", "b"] {
            try channel.receiveClaude(Data("""
            {"type":"control_request","request_id":"\(key)","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"echo \(key)"}}}
            """.utf8))
        }
        let items = try runtime.reviews()
        XCTAssertEqual(items.count, 2)
        try channel.receiveClaude(Data(#"{"type":"control_cancel_request","request_id":"a"}"#.utf8))
        XCTAssertEqual(try runtime.reviews().map(\.id), [items[1].id])
        XCTAssertThrowsError(try runtime.decide(items[0].id, allow: true))
        try store.db.exec("UPDATE agent_turns SET owner_pid=2147483647")
        try runtime.recover()
        XCTAssertTrue(try runtime.reviews().isEmpty)
        XCTAssertThrowsError(try runtime.decide(items[1].id, allow: true))
    }
}
