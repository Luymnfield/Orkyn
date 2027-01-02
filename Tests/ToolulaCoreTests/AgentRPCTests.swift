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

    func testPlansArriveOverBothProtocols() throws {
        try start(.codex)
        let codex: AgentJSON = ["threadId": remote, "turnId": "turn", "plan": [["step": "A", "status": "completed"], ["step": "B", "status": "inProgress"]]]
        XCTAssertEqual(try receive(["method": "turn/plan/updated", "params": codex]), [.steps([AgentStep("A", .done), AgentStep("B", .active)])])
    }

    func testAcpPlan() throws {
        try start(.gemini)
        try receive(["id": 2, "result": AgentJSON()])
        let update: AgentJSON = ["sessionUpdate": "plan", "entries": [["content": "A", "priority": "high", "status": "in_progress"]]]
        XCTAssertEqual(try receive(["method": "session/update", "params": ["sessionId": remote, "update": update] as AgentJSON]), [.steps([AgentStep("A", .active)])])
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

    private func begin(_ provider: NativeAgent, _ change: (inout AgentSession) -> Void = { _ in }) throws {
        try Data().write(to: output)
        var session = AgentSession(worktreeId: tree.id, provider: provider)
        change(&session)
        channel = AgentPermissionChannel(sql: db.db, turn: "t", directory: tree.path, writer: try FileHandle(forWritingTo: output))
        rpc = try AgentRPC(session: session, prompt: "go", channel: channel)
    }

    func testOpenCodeKeepsItsOwnSessionName() throws {
        let name = "ses_d5927f25dffeUklRDndCHq7Yj8"
        let id = try XCTUnwrap(NativeAgent.opencode.sessionID(name))
        XCTAssertEqual(id, NativeAgent.opencode.sessionID(name))
        XCTAssertNotEqual(id, NativeAgent.opencode.sessionID(name + "x"))
        XCTAssertNil(NativeAgent.grok.sessionID(name))
        try begin(.opencode)
        try receive(["id": 1, "result": ["protocolVersion": 1, "agentCapabilities": ["loadSession": true]] as AgentJSON])
        let events = try receive(["id": 2, "result": ["sessionId": name]])
        XCTAssertEqual(events, [.session(id, name: name)])
        XCTAssertEqual(rpc.name, name)   // The next turn of a running CLI reports it again.
        XCTAssertEqual((try reply()["params"] as? AgentJSON)?["sessionId"] as? String, name)
        let update: AgentJSON = ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "hi"]]
        XCTAssertEqual(try receive(["method": "session/update", "params": ["sessionId": "ses_other", "update": update] as AgentJSON]), [])
        XCTAssertEqual(try receive(["method": "session/update", "params": ["sessionId": name, "update": update] as AgentJSON]), [.delta("hi")])

        // Saved and opened again, also in a terminal.
        var session = AgentSession(worktreeId: tree.id, provider: .opencode)
        session.entries.append(AgentEntry(.user, "go"))
        var turn = AgentTurn()
        for event in events { try turn.apply(event, to: &session) }
        for (title, state) in [("bash", "pending"), ("swift test", "in_progress"), ("swift test", "completed")] {
            let call: AgentJSON = ["sessionUpdate": "tool_call_update", "toolCallId": "c", "title": title, "status": state]
            for event in try receive(["method": "session/update", "params": ["sessionId": name, "update": call] as AgentJSON]) { try turn.apply(event, to: &session) }
        }
        XCTAssertEqual(session.entries.filter { $0.kind == .tool }.map(\.text), ["swift test"])
        XCTAssertEqual(session.entries.last?.succeeded, true)
        session = try JSONDecoder().decode(AgentSession.self, from: JSONEncoder().encode(session))
        XCTAssertEqual(session.remoteName, name)
        XCTAssertEqual(NativeAgent.opencode.terminalArguments(resuming: id, named: session.remoteName), ["--session", name])
        try begin(.opencode) { $0.remoteID = session.remoteID; $0.remoteName = session.remoteName }
        try receive(["id": 1, "result": ["protocolVersion": 1, "agentCapabilities": ["loadSession": true]] as AgentJSON])
        XCTAssertEqual(try reply()["method"] as? String, "session/load")
        XCTAssertEqual((try reply()["params"] as? AgentJSON)?["sessionId"] as? String, name)
        XCTAssertEqual(try receive(["id": 2, "result": AgentJSON()]), [.session(id, name: name)])
    }

    func testGrokUsesTheSavedLoginBeforeItOpensAConversation() throws {
        let saved: [AgentJSON] = [["id": "grok.com"], ["id": "cached_token"]]
        XCTAssertEqual(NativeAgent.grok.login(offered: saved, [:]), "cached_token")
        XCTAssertEqual(NativeAgent.grok.login(offered: saved, ["XAI_API_KEY": "k"]), "xai.api_key")
        XCTAssertNil(NativeAgent.grok.login(offered: [["id": "grok.com"]], [:]))
        XCTAssertNil(NativeAgent.copilot.login(offered: saved, [:]))
        try begin(.grok)
        try receive(["id": 1, "result": ["protocolVersion": 1, "authMethods": saved] as AgentJSON])
        XCTAssertEqual(try reply()["method"] as? String, "authenticate")
        try receive(["id": 2, "result": AgentJSON()])
        XCTAssertEqual(try reply()["method"] as? String, "session/new")
        XCTAssertEqual(try receive(["id": 3, "result": ["sessionId": remote]]), [.session(UUID(uuidString: remote)!)])
        XCTAssertEqual(try reply()["method"] as? String, "session/prompt")
        // The reason stands behind a general message.
        XCTAssertEqual(try receive(["id": 4, "error": ["code": -32603, "message": "Internal error", "data": ["message": "No credit"]] as AgentJSON]), [.error("No credit")])
    }

    func testCopilotAsksBeforeItActsAndTellsHowToSignIn() throws {
        try begin(.copilot) { $0.model = "m" }
        try receive(["id": 1, "result": ["protocolVersion": 1]])
        let options: [AgentJSON] = [["id": "allow_all", "category": "permissions", "currentValue": "on"], ["id": "model", "category": "model", "currentValue": "m"]]
        try receive(["id": 2, "result": ["sessionId": remote, "configOptions": options] as AgentJSON])
        var sent = try XCTUnwrap(try reply()["params"] as? AgentJSON)
        XCTAssertEqual([sent["configId"] as? String, sent["value"] as? String], ["allow_all", "off"])
        try receive(["id": 3, "result": ["configOptions": options]])
        // It may name a current model that it does not use yet.
        sent = try XCTUnwrap(try reply()["params"] as? AgentJSON)
        XCTAssertEqual([sent["configId"] as? String, sent["value"] as? String], ["model", "m"])
        try receive(["id": 4, "result": AgentJSON()])
        XCTAssertEqual(try reply()["method"] as? String, "session/prompt")

        // Approving everything must not stay on unnoticed.
        try begin(.copilot)
        try receive(["id": 1, "result": ["protocolVersion": 1]])
        try receive(["id": 2, "result": ["sessionId": remote, "configOptions": options] as AgentJSON])
        XCTAssertEqual(try receive(["id": 3, "error": ["message": "managed"]]), [.error("managed")])

        try begin(.copilot)
        try receive(["id": 1, "result": ["protocolVersion": 1]])
        guard case .error(let text)? = try receive(["id": 2, "error": ["code": -32000, "message": "Authentication required"] as AgentJSON]).first else { return XCTFail("no error") }
        XCTAssertTrue(text.contains("copilot login"))
    }

    func testMuseLeavesEveryDecisionToTheUser() throws {
        var environment = ["PATH": "/bin"]
        NativeAgent.muse.prepare(&environment)
        XCTAssertEqual(environment["MUSE_DISABLE_APPROVAL_JUDGE"], "1")
        try begin(.muse)
        try receive(["id": 1, "result": ["protocolVersion": 1]])
        let options: [AgentJSON] = [["id": "mode", "category": "mode", "currentValue": "allowAll"]]
        try receive(["id": 2, "result": ["sessionId": remote, "configOptions": options] as AgentJSON])
        let sent = try XCTUnwrap(try reply()["params"] as? AgentJSON)
        XCTAssertEqual([sent["configId"] as? String, sent["value"] as? String], ["mode", "promptUnmatched"])
        // Refused, for example by a company's rules: do not start with more freedom than the user knows.
        XCTAssertEqual(try receive(["id": 3, "error": ["message": "managed"]]), [.error("managed")])

        try begin(.muse)
        try receive(["id": 1, "result": ["protocolVersion": 1]])
        guard case .error(let text)? = try receive(["id": 2, "error": ["code": -32000, "message": "log in"] as AgentJSON]).first else { return XCTFail("no error") }
        XCTAssertTrue(text.contains("muse login"))
    }

    /// The installed program in its own offline mode, which needs no login and costs nothing.
    func testRealMuseAnswersAndContinues() async throws {
        guard let muse = NativeAgent.muse.executable else { throw XCTSkip("Muse Code is not installed.") }
        let wrapper = layout.root.appendingPathComponent("muse-echo"), data = layout.root.path
        try "#!/bin/sh\nexport XDG_DATA_HOME='\(data)/d' XDG_CONFIG_HOME='\(data)/c'\nexec '\(muse)' \"$@\" --provider echo\n".write(to: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)
        var session = AgentSession(worktreeId: tree.id, provider: .muse), ids: [UUID] = []
        for prompt in ["one", "two"] {
            var text = "", done = false
            for try await event in try AgentProcess().run(executable: wrapper.path, session: session, directory: tree.path, prompt: prompt, database: db.db, turn: UUID().uuidString) {
                switch event {
                case .session(let id, _): ids.append(id); session.remoteID = id
                case .delta(let part), .message(let part): text += part
                case .done: done = true
                case .error(let problem): XCTFail(problem)
                default: break
                }
            }
            XCTAssertTrue(done)
            XCTAssertEqual(text, "echo: " + prompt, "the second turn must not repeat the history")
        }
        XCTAssertEqual(Set(ids).count, 1)
    }

    func testNewAgentsStartWithApprovals() {
        var environment = ["COPILOT_ALLOW_ALL": "1", "COPILOT_ASSISTED_APPROVAL": "1", "PATH": "/bin"]
        NativeAgent.copilot.prepare(&environment)
        XCTAssertEqual(environment, ["PATH": "/bin"])
        NativeAgent.opencode.prepare(&environment)
        XCTAssertEqual(environment["OPENCODE_PERMISSION"], #"{"bash":"ask","edit":"ask"}"#)
        XCTAssertFalse(NativeAgent.grok.arguments(resuming: nil, interactive: true).contains("--always-approve"))
        XCTAssertEqual(NativeAgent.copilot.arguments(resuming: nil, interactive: true), ["--acp"])
    }

    func testNewAgentsModelLists() throws {
        let text = """
        opencode/a-free
        {
          "name": "A Free",
          "api": { "url": "https://opencode.ai/v1" },
          "variants": {
            "high": { "x": "y" },
            "low": {}
          }
        }
        openrouter/z-ai/b
        {
          "name": "B",
          "variants": {}
        }
        """
        XCTAssertEqual(AgentCatalog.opencode(text), [AgentModel(id: "opencode/a-free", name: "A Free", summary: "opencode", efforts: ["low", "high"]),
                                                     AgentModel(id: "openrouter/z-ai/b", name: "B", summary: "openrouter")])
        XCTAssertTrue(AgentCatalog.opencode("").isEmpty)
        let efforts: [AgentJSON] = [["id": "high", "value": "high", "default": true], ["id": "low", "value": "low"]]
        let state: AgentJSON = ["availableModels": [["modelId": "g", "name": "G", "_meta": ["supportsReasoningEffort": true, "reasoningEfforts": efforts] as AgentJSON], ["modelId": "h"]] as [AgentJSON]]
        XCTAssertEqual(AgentCatalog.grok(state), [AgentModel(id: "g", name: "G", efforts: ["low", "high"], defaultEffort: "high"), AgentModel(id: "h", name: "h")])
    }

    /// The model list needs a conversation in Copilot's history. Only that one may go again.
    func testOnlyTheCopilotSessionOfTheModelListIsRemoved() throws {
        let home = layout.root.appendingPathComponent("copilot"), mine = UUID().uuidString, other = UUID().uuidString
        func session(_ id: String) -> URL { home.appendingPathComponent("session-state/" + id) }
        for (id, folder) in [(mine, "/tmp/orkyn-models-1"), (other, "/Users/me/project")] {
            try FileManager.default.createDirectory(at: session(id), withIntermediateDirectories: true)
            try "id: \(id)\ncwd: \(folder)\n".write(to: session(id).appendingPathComponent("workspace.yaml"), atomically: true, encoding: .utf8)
        }
        for id in [mine, other, "../session-state"] { AgentCatalog.forgetCopilot(id, folder: "orkyn-models-1", home: home) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: session(mine).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: session(other).path))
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
