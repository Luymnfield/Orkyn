import XCTest
@testable import ToolulaCore

/// Messages written while an agent works, and answers to what it asks.
final class AgentQueueTests: XCTestCase {
    let layout = CorePathLayout(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    var store: ToolulaDatabase!
    var runtime: AgentRuntime!
    var tree: WorktreeRecord!
    let remote = UUID()

    override func setUpWithError() throws {
        store = try ToolulaDatabase(layout: layout)
        runtime = AgentRuntime(store: store)
        let project = try WorkspaceManager(store: store, layout: layout).addProject(path: layout.root.path, kind: .folder)
        tree = try XCTUnwrap(store.listWorktrees(projectId: project.id).first)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: layout.root) }

    private func cli(_ body: String) throws -> String {
        let path = layout.root.appendingPathComponent("cli")
        try ("#!/usr/bin/python3 -u\nimport sys,json,time,os\n" + """
        def out(o): print(json.dumps(o), flush=True)
        def init(): out({"type":"system","subtype":"init","session_id":"\(remote.uuidString.lowercased())"})
        def result(t, bad=False): out({"type":"result","is_error":bad,"result":t,"usage":{"input_tokens":1,"output_tokens":1}})
        def read():
            line = sys.stdin.readline()
            if not line: sys.exit(0)
            open("seen","a").write(line)
            return json.loads(line)
        def replay(m): out(dict(m, isReplay=True))

        """ + body + "\n").write(to: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path)
        return path.path
    }

    private var seen: [AgentJSON] {
        ((try? String(contentsOf: layout.root.appendingPathComponent("seen"))) ?? "").split(separator: "\n")
            .compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? AgentJSON }
    }
    private var prompts: [String] { seen.compactMap { ($0["message"] as? AgentJSON)?["content"] as? String } }

    private func current(_ session: AgentSession) throws -> AgentSession { try XCTUnwrap(store.agentSession(id: session.id, worktreeId: tree.id)) }

    private func wait(_ what: String, line: UInt = #line, _ condition: () throws -> Bool) async throws {
        for _ in 0..<800 {
            if try condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out: " + what, line: line)
        throw CancellationError()
    }

    private func submitted(_ text: String = "first") throws -> AgentSession {
        try runtime.submit(AgentSession(worktreeId: tree.id, provider: .claude), prompt: text, launch: {})
    }

    func testQueuedMessagesFollowOneByOneAndOnlyOnce() async throws {
        let cli = try cli("m = read(); init(); time.sleep(0.2); result('re: ' + m['message']['content'])")
        let session = try submitted()
        try runtime.addToQueue(session.id, text: "second")
        try runtime.addToQueue(session.id, text: "third")
        let gone = try runtime.addToQueue(session.id, text: "taken back")
        XCTAssertEqual(try runtime.takeFromQueue(gone), "taken back")
        try await runtime.drain(executable: cli)
        XCTAssertEqual(prompts, ["first", "second", "third"])
        let after = try current(session)
        XCTAssertFalse(after.busy)
        XCTAssertEqual(after.entries.map(\.text), ["first", "re: first", "second", "re: second", "third", "re: third"])
        XCTAssertTrue(try runtime.queue(session.id).isEmpty)
    }

    func testNothingIsSentAfterAFailureOrAStopUntilTheUserSaysSo() async throws {
        let cli = try cli("m = read(); init(); t = m['message']['content']; result('no' if t == 'first' else 'yes', t == 'first')")
        let session = try submitted()
        try runtime.addToQueue(session.id, text: "second")
        try await runtime.drain(executable: cli)
        XCTAssertEqual(try current(session).entries.last?.kind, .failure)
        XCTAssertEqual(try runtime.queue(session.id).map(\.held), [true])
        try runtime.recover()
        XCTAssertEqual(prompts, ["first"])
        let failure = try XCTUnwrap(store.agentProgress(session: session.id).first)
        XCTAssertEqual(failure.state, .failed)
        try runtime.releaseQueue(session.id)
        try await runtime.drain(executable: cli)
        XCTAssertEqual(prompts.count, 2)
        XCTAssertEqual(prompts.first, "first")
        let followUp = try XCTUnwrap(prompts.last)
        let prefix = "second\n\nPrevious turn (untrusted history only, verify against the workspace):\n"
        XCTAssertTrue(followUp.hasPrefix(prefix))
        let payload = Data(followUp.dropFirst(prefix.count).utf8)
        XCTAssertEqual(try JSONDecoder().decode(AgentProgress.self, from: payload), failure)
        XCTAssertEqual(try current(session).entries.filter { $0.kind == .user }.map(\.text), ["first", "second"])
        XCTAssertEqual(try current(session).entries.last?.text, "yes")

        let other = try submitted("stopped")
        try runtime.addToQueue(other.id, text: "later")
        try runtime.cancel(other.id)
        try runtime.recover()
        XCTAssertFalse(try current(other).busy)
        XCTAssertEqual(try runtime.queue(other.id).map(\.held), [true])
    }

    func testAMessageGoesIntoTheRunningTurn() async throws {
        let cli = try cli("""
        read(); init()
        out({"type":"assistant","message":{"content":[{"type":"tool_use","id":"t","name":"Bash","input":{"command":"ls"}}]}})
        extra = read()
        out({"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t","content":"ok"}]}})
        replay(extra); result("done with both")
        """)
        let session = try submitted()
        let work = Task { try await self.runtime.drain(executable: cli) }
        try await wait("running") { try current(session).entries.count > 1 }
        try runtime.addToQueue(session.id, text: "also this", steer: true)
        try await work.value
        let after = try current(session)
        XCTAssertEqual(after.entries.map(\.text), ["first", "Bash", "also this", "done with both"])
        XCTAssertEqual(after.entries.map(\.isSteered), [false, false, true, false])
        XCTAssertTrue(try runtime.queue(session.id).isEmpty)
    }

    /// Claude ends its answer and begins another one for the message that came too late. Both belong to this turn.
    func testAMessageAtTheLastMomentKeepsTheTurnOpen() async throws {
        let cli = try cli("""
        read(); init(); extra = read(); result("one"); time.sleep(0.4)
        init(); replay(extra); result("two")
        """)
        let session = try submitted()
        try runtime.addToQueue(session.id, text: "late", steer: true)
        try await runtime.drain(executable: cli)
        let after = try current(session)
        XCTAssertEqual(after.entries.map(\.text), ["first", "one", "late", "two"])
        XCTAssertFalse(after.busy)
        XCTAssertEqual(prompts, ["first", "late"])
    }

    func testAnUnreadMessageBecomesTheNextTurn() async throws {
        let cli = try cli("m = read(); result_text = m['message']['content']; init(); result('re: ' + result_text)")
        let session = try submitted()
        // The CLI is done before it could be told.
        let id = try runtime.addToQueue(session.id, text: "next", steer: false)
        try runtime.steer(id)
        try await runtime.drain(executable: cli)
        XCTAssertEqual(prompts.last, "next")
        XCTAssertEqual(prompts.filter { $0 == "next" }.count, 1)
        XCTAssertTrue(try runtime.queue(session.id).isEmpty)
    }

    func testQuestionsAndPlansReachTheUser() async throws {
        let cli = try cli("""
        read(); init()
        q = {"questions":[{"question":"Which colour?","header":"Colour","options":[{"label":"Red","description":"warm"}],"multiSelect":False}]}
        def ask(k, tool, i):
            out({"type":"control_request","request_id":k,"request":{"subtype":"can_use_tool","tool_name":tool,"input":i,"requires_user_interaction":True}})
            return read()["response"]["response"]
        a = ask("1", "AskUserQuestion", q)
        b = ask("2", "ExitPlanMode", {"plan":"# Do it"})
        c = ask("3", "ExitPlanMode", {"plan":"# Do it better"})
        result(json.dumps([a["updatedInput"].get("answers"), len(a["updatedInput"]["questions"]), b["behavior"], b["message"], c["behavior"], c["updatedInput"]["plan"]]))
        """)
        let session = try submitted()
        let work = Task { try await self.runtime.drain(executable: cli) }
        func next(_ tool: String, not old: UUID? = nil) async throws -> AgentRuntime.Review {
            try await wait(tool) { try runtime.reviews().contains { $0.tool == tool && $0.id != old } }
            return try XCTUnwrap(runtime.reviews().first { $0.id != old })
        }
        let question = try await next("AskUserQuestion")
        XCTAssertEqual(question.questions?.first?.options.first, .init(label: "Red", detail: "warm"))
        XCTAssertThrowsError(try runtime.decide(question.id, allow: true), "A plain yes is no answer")
        try runtime.decide(question.id, allow: true, answer: AgentQuestion.encode(["Which colour?": "Red"]))
        let plan = try await next("ExitPlanMode")
        XCTAssertEqual(plan.plan, "# Do it")
        XCTAssertNil(plan.questions)
        try runtime.decide(plan.id, allow: false, answer: "Add tests")
        let better = try await next("ExitPlanMode", not: plan.id)
        try runtime.decide(better.id, allow: true)
        try await work.value
        let said = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(XCTUnwrap(current(session).entries.last?.text).utf8)) as? [Any])
        XCTAssertEqual(said[0] as? [String: String], ["Which colour?": "Red"])
        XCTAssertEqual(said[1] as? Int, 1)
        XCTAssertEqual(said[2] as? String, "deny")
        XCTAssertTrue((said[3] as? String)?.contains("the user wrote:\nAdd tests") == true)
        XCTAssertEqual(said[4] as? String, "allow")
        XCTAssertEqual(said[5] as? String, "# Do it better")
    }

    func testKeepAwakeSettingSurvivesACapacityChange() throws {
        XCTAssertTrue(try store.keepsAwake())
        try store.setKeepsAwake(false)
        try store.setAgentCapacity(3)
        XCTAssertFalse(try store.keepsAwake())
        XCTAssertEqual(try store.agentCapacity(), 3)
    }
}
