import XCTest
@testable import ToolulaCore

final class AgentRPCTests: XCTestCase {
    let layout = CorePathLayout(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    private var db: ToolulaDatabase!
    private var runtime: AgentRuntime!
    private var tree: WorktreeRecord!
    private var rpc: AgentRPC!
    private var channel: AgentPermissionChannel!
    private let remote = UUID().uuidString.lowercased()
    private var output: URL { layout.root.appendingPathComponent("frames") }

    override func setUpWithError() throws {
        db = try ToolulaDatabase(layout: layout)
        runtime = AgentRuntime(store: db)
        let project = try WorkspaceManager(store: db, layout: layout).addProject(path: layout.root.path, kind: .folder)
        tree = try XCTUnwrap(db.listWorktrees(projectId: project.id).first)
        try Data().write(to: output)
    }

    override func tearDownWithError() throws {
        rpc = nil
        channel = nil
        runtime = nil
        db = nil
        try FileManager.default.removeItem(at: layout.root)
    }

    private func start(_ provider: NativeAgent) throws {
        var session = AgentSession(worktreeId: tree.id, provider: provider)
        session.remoteID = UUID(uuidString: remote)
        let submitted = try runtime.submit(session, prompt: "go", launch: {})
        try db.db.run("UPDATE agent_turns SET owner_pid=?", [.int(Int64(getpid()))])
        let turn = try XCTUnwrap(submitted.entries.last?.id.uuidString)
        channel = AgentPermissionChannel(sql: db.db, turn: turn, directory: tree.path, writer: try FileHandle(forWritingTo: output))
        rpc = try AgentRPC(session: submitted, prompt: "go", channel: channel)
        try receive(["id": 1, "result": ["protocolVersion": 1]])
        if provider == .codex {
            try receive(["id": 2, "result": ["thread": ["id": remote]]])
            try receive(["id": 3, "result": ["turn": ["id": "turn"]]])
        }
    }

    @discardableResult
    private func receive(_ frame: AgentJSON) throws -> [AgentEvent] {
        try rpc.receive(JSONSerialization.data(withJSONObject: frame))
    }

    private func reply() throws -> AgentJSON {
        let line = try XCTUnwrap(try Data(contentsOf: output).split(separator: 10).last)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(line)) as? AgentJSON)
    }

    func testCodexRejectsStaleAndWithdrawnRequestsAndDoesNotPersistRules() throws {
        try start(.codex)
        var params: AgentJSON = ["threadId": remote, "turnId": "old", "command": "ls", "itemId": "cmd",
                                 "availableDecisions": ["accept", "acceptForSession", "decline"]]
        func ask(_ id: Any) throws {
            try receive(["method": "item/commandExecution/requestApproval", "params": params, "id": id])
        }
        try ask(0)
        XCTAssertTrue(try runtime.reviews().isEmpty)
        params["turnId"] = "turn"
        try ask(0)
        let first = try XCTUnwrap(runtime.reviews().first)
        try receive(["method": "serverRequest/resolved", "params": ["threadId": remote, "requestId": 0] as AgentJSON])
        XCTAssertThrowsError(try runtime.decide(first.id, allow: true))
        try ask("0")
        let current = try XCTUnwrap(runtime.reviews().first)
        try runtime.decide(current.id, allow: true)
        try channel.sendDecisions()
        let frame = try reply()
        XCTAssertEqual(frame["id"] as? String, "0")
        XCTAssertEqual(frame["result"] as? [String: String], ["decision": "accept"])
        XCTAssertTrue(try runtime.reviews().isEmpty)
    }

    func testCodexPermissionGrantIsScopedToCurrentTurn() throws {
        try start(.codex)
        let params: AgentJSON = ["threadId": remote, "turnId": "turn", "itemId": "1",
                                 "permissions": ["network": ["enabled": true]]]
        try receive(["method": "item/permissions/requestApproval", "params": params, "id": 1])
        try runtime.decide(XCTUnwrap(runtime.reviews().first).id, allow: true)
        try channel.sendDecisions()
        let grant = try XCTUnwrap(try reply()["result"] as? AgentJSON)
        XCTAssertEqual(grant["scope"] as? String, "turn")
        XCTAssertEqual(grant["permissions"] as? [String: [String: Bool]], ["network": ["enabled": true]])
    }

    func testCodexFileReviewListsAllTargetsBeforePatches() throws {
        try start(.codex)
        let files: [AgentJSON] = [
            ["path": "one", "kind": ["type": "update", "move_path": "new"], "diff": "+line\n\nMoved to: new"],
            ["path": "two", "kind": ["type": "delete"], "diff": "-line"]
        ]
        let item: AgentJSON = ["id": "file1", "type": "fileChange", "changes": files]
        let params: AgentJSON = ["threadId": remote, "turnId": "turn", "item": item]
        try receive(["method": "item/started", "params": params])
        try receive(["method": "item/fileChange/requestApproval", "id": 9,
                     "params": ["threadId": remote, "turnId": "turn", "itemId": "file1"]])
        let review = try XCTUnwrap(runtime.reviews().first)
        XCTAssertEqual(review.detail, "#1  UPDATE  \"one\" → \"new\"\n#2  DELETE  \"two\"\n\n── #1 ──\n+line\n\nMoved to: new\n\n── #2 ──\n-line")
        try runtime.decide(review.id, allow: false)
        try channel.sendDecisions()
        XCTAssertEqual(try reply()["result"] as? [String: String], ["decision": "decline"])
    }

    func testGeminiSuppressesHistoryAndSelectsOnlyTheOfferedSingleUseID() throws {
        try start(.gemini)
        let update: AgentJSON = ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "old"]]
        let frame: AgentJSON = ["method": "session/update", "params": ["sessionId": remote, "update": update] as AgentJSON]
        XCTAssertEqual(try receive(frame), [])
        try receive(["id": 2, "result": AgentJSON()])
        XCTAssertEqual(try receive(frame), [.delta("old")])
        var params: AgentJSON = ["sessionId": remote, "toolCall": ["toolCallId": "run", "title": "test"]]
        let always = ["kind": "allow_always", "optionId": "yes", "name": "Allow once"]
        params["options"] = [always]
        try receive(["method": "session/request_permission", "id": 0, "params": params])
        XCTAssertTrue(try runtime.reviews().isEmpty)
        params["options"] = [always, ["kind": "allow_once", "optionId": "confirmed"]]
        try receive(["method": "session/request_permission", "id": 1, "params": params])
        let review = try XCTUnwrap(runtime.reviews().first)
        try runtime.decide(review.id, allow: true)
        try channel.sendDecisions()
        let result = try XCTUnwrap(try reply()["result"] as? AgentJSON)
        XCTAssertEqual(result["outcome"] as? [String: String], ["outcome": "selected", "optionId": "confirmed"])
    }

    func testGeminiWithdrawnAndDuplicateOptionIDsFailClosed() throws {
        try start(.gemini)
        try receive(["id": 2, "result": AgentJSON()])
        let once = ["kind": "allow_once", "optionId": "same"]
        var params: AgentJSON = ["sessionId": remote, "toolCall": ["toolCallId": "run", "title": "test"],
                                 "options": [once, ["kind": "allow_always", "optionId": "same"]]]
        try receive(["method": "session/request_permission", "id": 0, "params": params])
        XCTAssertTrue(try runtime.reviews().isEmpty)
        params["options"] = [once]
        try receive(["method": "session/request_permission", "id": 1, "params": params])
        let request = try XCTUnwrap(runtime.reviews().first)
        try receive(["method": "$/cancelRequest", "params": ["id": 1]])
        XCTAssertThrowsError(try runtime.decide(request.id, allow: true))
    }

    func testTerminalAndBackgroundCannotClaimSameConversation() throws {
        var session = AgentSession(worktreeId: tree.id, provider: .codex)
        session.remoteID = UUID()
        try db.saveAgentSession(session)
        var terminal = try runtime.reserveTerminal(session)
        let other = AgentRuntime(store: try ToolulaDatabase(layout: layout))
        XCTAssertThrowsError(try other.reserveTerminal(session))
        XCTAssertThrowsError(try other.submit(session, prompt: "conflict", launch: { XCTFail() }))
        terminal.releaseTerminal()
        try db.saveAgentSession(terminal)
        _ = try other.submit(session, prompt: "new", launch: {})
        XCTAssertThrowsError(try runtime.reserveTerminal(session))
    }
}
