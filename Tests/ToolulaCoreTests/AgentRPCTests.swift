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

    func testCodexTakesAMessageIntoTheRunningTurnOnly() throws {
        try start(.codex)
        let session = try XCTUnwrap(db.db.query("SELECT session_id FROM agent_turns").first?.string("session_id").flatMap(UUID.init(uuidString:)))
        let first = try runtime.addToQueue(session, text: "also this", steer: true)
        channel.unread[first] = "also this"
        XCTAssertTrue(try rpc.steer(first, "also this"))
        let frame = try reply(), params = try XCTUnwrap(frame["params"] as? AgentJSON)
        XCTAssertEqual(frame["method"] as? String, "turn/steer")
        XCTAssertEqual(params["expectedTurnId"] as? String, "turn")
        XCTAssertEqual(try receive(["id": frame["id"]!, "result": ["turnId": "turn"]]), [.steered(first, "also this")])
        // Refused because the turn is ending: it waits for the next turn.
        let second = try runtime.addToQueue(session, text: "too late", steer: true)
        channel.unread[second] = "too late"
        XCTAssertTrue(try rpc.steer(second, "too late"))
        XCTAssertEqual(try receive(["id": reply()["id"]!, "error": ["message": "no active turn"]]), [])
        XCTAssertEqual(try runtime.queue(session).last?.steer, false)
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

    func testAntigravitySetsModelAndEffortBeforeThePromptAndReportsQuota() throws {
        var session = AgentSession(worktreeId: tree.id, provider: .antigravity)
        session.model = "gemini-x"
        session.effort = "max"
        channel = AgentPermissionChannel(sql: db.db, turn: "t", directory: tree.path, writer: try FileHandle(forWritingTo: output))
        rpc = try AgentRPC(session: session, prompt: "go", channel: channel)
        try receive(["id": 1, "result": ["protocolVersion": 1]])
        XCTAssertEqual(try reply()["method"] as? String, "session/new")
        let options: [AgentJSON] = [["id": "model", "category": "model", "currentValue": "old"], ["id": "thought_level", "category": "thought_level", "currentValue": "high"]]
        try receive(["id": 2, "result": ["sessionId": remote, "configOptions": options] as AgentJSON])
        XCTAssertEqual((try reply()["params"] as? AgentJSON)?["value"] as? String, "gemini-x")
        try receive(["id": 3, "result": AgentJSON()])
        XCTAssertEqual((try reply()["params"] as? AgentJSON)?["configId"] as? String, "thought_level")
        // This model has no such effort. It keeps its own instead of failing the turn.
        XCTAssertEqual(try receive(["id": 4, "error": ["code": -32602, "message": "not offered"] as AgentJSON]), [])
        XCTAssertEqual(try reply()["method"] as? String, "session/prompt")
        let update: AgentJSON = ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "\n⚠ Individual quota reached. Resets in 45m."]]
        try receive(["method": "session/update", "params": ["sessionId": remote, "update": update] as AgentJSON])
        XCTAssertEqual(try receive(["id": 5, "result": ["stopReason": "end_turn"]]), [.error("⚠ Individual quota reached. Resets in 45m.")])
    }

    func testAntigravityDoesNotRunWithAnotherModel() throws {
        var session = AgentSession(worktreeId: tree.id, provider: .antigravity)
        session.model = "gone"
        channel = AgentPermissionChannel(sql: db.db, turn: "t", directory: tree.path, writer: try FileHandle(forWritingTo: output))
        rpc = try AgentRPC(session: session, prompt: "go", channel: channel)
        try receive(["id": 1, "result": ["protocolVersion": 1]])
        try receive(["id": 2, "result": ["sessionId": remote, "configOptions": [["id": "model", "category": "model"]]] as AgentJSON])
        XCTAssertEqual(try receive(["id": 3, "error": ["message": "unknown model"]]), [.error("unknown model")])
        XCTAssertTrue(channel.closed)
    }

    func testKimiAndDeepSeekResumeInTheirOwnWay() throws {
        for (provider, abilities, method, wire) in [
            (NativeAgent.kimi, ["loadSession": true] as AgentJSON, "session/load", "session_" + remote),
            (.deepseek, ["sessionCapabilities": ["resume": AgentJSON()]], "session/resume", remote)] {
            try Data().write(to: output)
            var session = AgentSession(worktreeId: tree.id, provider: provider)
            session.remoteID = UUID(uuidString: remote)
            session.effort = "max"
            channel = AgentPermissionChannel(sql: db.db, turn: "t", directory: tree.path, writer: try FileHandle(forWritingTo: output))
            rpc = try AgentRPC(session: session, prompt: "go", channel: channel)
            try receive(["id": 1, "result": ["protocolVersion": 1, "agentCapabilities": abilities] as AgentJSON])
            XCTAssertEqual(try reply()["method"] as? String, method)
            XCTAssertEqual((try reply()["params"] as? AgentJSON)?["sessionId"] as? String, wire)
            // The effort is already right, so the prompt follows at once.
            let options: [AgentJSON] = [["id": "thinking", "category": "thought_level", "currentValue": "max"]]
            XCTAssertEqual(try receive(["id": 2, "result": ["configOptions": options]]), [.session(UUID(uuidString: remote)!)])
            XCTAssertEqual(try reply()["method"] as? String, "session/prompt")
            let update: AgentJSON = ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "hi"]]
            XCTAssertEqual(try receive(["method": "session/update", "params": ["sessionId": wire, "update": update] as AgentJSON]), [.delta("hi")])
        }
    }

    func testKimiAndDeepSeekModelLists() {
        let kimi = AgentCatalog.kimi(#"{"models":{"kimi-code/a":{"displayName":"A","supportEfforts":["low","max"],"defaultEffort":"max"}}}"#)
        XCTAssertEqual(kimi, [AgentModel(id: "kimi-code/a", name: "A", efforts: ["low", "max"], defaultEffort: "max")])
        let list: [AgentJSON] = [["category": "model", "options": [["group": "g", "name": "Account", "options": [["value": "m", "name": "M"]]] as AgentJSON]],
                                 ["category": "thought_level", "options": [["value": "off"], ["value": "high"]]]]
        XCTAssertEqual(AgentCatalog.options(list), [AgentModel(id: "m", name: "M", summary: "Account", efforts: ["off", "high"])])
    }

    func testAntigravityModelList() {
        let models = AgentCatalog.antigravity("Fetching available models...\ngemini-x-high\tGemini X (High)\ngemini-x-low\tGemini X (Low)\ngemini-y\tGemini Y\n")
        XCTAssertEqual(models.map(\.id), ["gemini-x", "gemini-y"])
        XCTAssertEqual(models.map(\.name), ["Gemini X", "Gemini Y"])
        XCTAssertEqual(models[0].efforts, ["low", "high"])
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
