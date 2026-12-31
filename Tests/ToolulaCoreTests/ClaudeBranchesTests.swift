import XCTest
@testable import ToolulaCore

/// Plan first, context, commands, branches and taking back edits, with a scripted Claude Code.
final class ClaudeBranchesTests: XCTestCase {
    let layout = CorePathLayout(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    var store: ToolulaDatabase!
    var runtime: AgentRuntime!
    var tree: WorktreeRecord!
    let remote = UUID(), other = UUID()
    var home: URL { layout.root.appendingPathComponent("home") }

    override func setUpWithError() throws {
        store = try ToolulaDatabase(layout: layout)
        runtime = AgentRuntime(store: store)
        let project = try WorkspaceManager(store: store, layout: layout).addProject(path: layout.root.path, kind: .folder)
        tree = try XCTUnwrap(store.listWorktrees(projectId: project.id).first)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: layout.root) }

    private func cli(_ body: String) throws -> String {
        let path = layout.root.appendingPathComponent("cli")
        try ("""
        #!/usr/bin/python3 -u
        import sys,json,os
        def out(o): print(json.dumps(o), flush=True)
        open("starts","a").write(" ".join(sys.argv[1:]) + " env=" + os.environ.get("CLAUDE_CODE_ENABLE_SDK_FILE_CHECKPOINTING","") + "\\n")
        def lines():
            for line in sys.stdin:
                open("seen","a").write(line); yield json.loads(line)

        """ + body + "\n").write(to: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path)
        return path.path
    }

    private func text(_ name: String) -> String { (try? String(contentsOf: layout.root.appendingPathComponent(name), encoding: .utf8)) ?? "" }
    private func current(_ session: AgentSession) throws -> AgentSession { try XCTUnwrap(store.agentSession(id: session.id, worktreeId: tree.id)) }

    private func record(_ rows: [AgentJSON]) throws {
        let folder = home.appendingPathComponent(".claude/projects/-tmp-x")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let data = try rows.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }.joined(separator: "\n")
        try data.write(to: folder.appendingPathComponent(remote.uuidString.lowercased() + ".jsonl"), atomically: true, encoding: .utf8)
    }

    private func talk() throws -> AgentSession {
        var session = AgentSession(worktreeId: tree.id, provider: .claude)
        session.remoteID = remote
        session.model = "haiku"
        session.entries = [AgentEntry(.user, "one"), AgentEntry(.assistant, "a"), AgentEntry(.user, "again"), AgentEntry(.assistant, "b"),
                           AgentEntry(.user, "again"), AgentEntry(.assistant, "c")]
        try store.saveAgentSession(session)
        return session
    }

    private func said(_ id: String, _ parent: String?, _ text: String, _ extra: AgentJSON = [:]) -> AgentJSON {
        var row: AgentJSON = ["type": "user", "uuid": id, "message": ["role": "user", "content": text] as AgentJSON]
        if let parent { row["parentUuid"] = parent }
        return row.merging(extra) { $1 }
    }

    // MARK: Events

    func testContextFollowsTheMainModelOnly() throws {
        var session = AgentSession(worktreeId: "w", provider: .claude), turn = AgentTurn()
        func feed(_ json: String) throws { for event in NativeAgent.claude.events(line: Data(json.utf8)) { try turn.apply(event, to: &session) } }
        try feed(#"{"type":"assistant","message":{"model":"claude-opus","usage":{"input_tokens":10,"cache_read_input_tokens":900,"cache_creation_input_tokens":80,"output_tokens":10},"content":[{"type":"text","text":"x"}]}}"#)
        XCTAssertEqual(session.context, AgentContext(used: 1000, limit: nil))
        XCTAssertNil(session.context?.level, "no percentage without the limit")
        try feed(#"{"type":"assistant","parent_tool_use_id":"t1","message":{"model":"claude-haiku","usage":{"input_tokens":5},"content":[]}}"#)
        XCTAssertEqual(session.context?.used, 1000)
        try feed(#"{"type":"result","is_error":false,"result":"x","modelUsage":{"claude-opus[1m]":{"contextWindow":4000},"claude-haiku":{"contextWindow":9000}}}"#)
        XCTAssertEqual(session.context?.level, 0.25)
        XCTAssertTrue(turn.finished)
        try feed(#"{"type":"system","subtype":"compact_boundary","compact_metadata":{"pre_tokens":1000,"post_tokens":100}}"#)
        XCTAssertEqual(session.context, AgentContext(used: 100, limit: 4000))
        XCTAssertEqual(session.entries.last?.compaction?.before, 1000)
        XCTAssertEqual([999, 23_100, 999_600, 1_000_000, 1_500_000].map(AgentContext.short), ["999", "23k", "1M", "1M", "1.5M"])
    }

    func testCodexReportsItsContext() throws {
        var session = AgentSession(worktreeId: "w", provider: .codex), turn = AgentTurn()
        try turn.apply(.context(used: 50, limits: ["": 200]), to: &session)
        XCTAssertEqual(session.context?.level, 0.25)
    }

    // MARK: Plan and branch turns

    func testPlanEndsWhenTheUserAgreesAndMessagesAreAnchored() async throws {
        let binary = try cli("""
        for m in lines():
            if m["type"] != "user": continue
            out({"type":"system","subtype":"init","session_id":"\(remote.uuidString.lowercased())"})
            out({"type":"system","subtype":"status","permissionMode":"default"})
            out({"type":"result","is_error":False,"result":"ok"})
        """)
        var session = AgentSession(worktreeId: tree.id, provider: .claude)
        try store.saveAgentSession(session)
        session = try runtime.setPlanning(true, for: session)
        session = try runtime.submit(session, prompt: "go", launch: {})
        try await runtime.drain(executable: binary)
        let after = try current(session)
        XCTAssertNil(after.planning)
        XCTAssertEqual(after.remoteID, remote)
        XCTAssertTrue(text("starts").contains("--permission-mode plan"), text("starts"))
        XCTAssertTrue(text("starts").contains("env=1"))
        XCTAssertTrue(text("seen").lowercased().contains(session.entries[0].id.uuidString.lowercased()))
        session = try runtime.submit(after, prompt: "next", launch: {})
        try await runtime.drain(executable: binary)
        XCTAssertFalse(text("starts").split(separator: "\n").last?.contains("--permission-mode") ?? true)
        XCTAssertThrowsError(try runtime.setPlanning(true, for: AgentSession(worktreeId: tree.id, provider: .codex)))
    }

    func testBranchLeavesTheOriginalAndGetsItsOwnID() async throws {
        let session = try talk()
        try record([said("u1", nil, "one"), ["type": "assistant", "uuid": "a1"], said("side", "a1", "again", ["isSidechain": true]),
                    said("u2", "a1", "again"), ["type": "assistant", "uuid": "a2"], said("u3", "a2", "again"), ["type": "assistant", "uuid": "a3"]])
        // Found by their words, and the same words in the right order.
        XCTAssertEqual(try ClaudeBranch.find(session.entries[2], in: session, home: home)?.message, "u2")
        let branch = try runtime.branch(session, before: session.entries[4].id, home: home)
        XCTAssertEqual(branch.fork, "a2")
        XCTAssertEqual(branch.entries.map(\.text), ["one", "a", "again", "b"])
        XCTAssertEqual(branch.model, "haiku")
        XCTAssertNil(branch.ownRemoteID)
        XCTAssertThrowsError(try runtime.reserveTerminal(branch), "a terminal would write into the original")
        XCTAssertFalse(try store.agentHistory(worktreeId: tree.id).contains { $0.id == branch.id }, "not listed before it is used")

        let binary = try cli("""
        for m in lines():
            if m["type"] != "user": continue
            out({"type":"system","subtype":"init","session_id":"\(other.uuidString.lowercased())"})
            out({"type":"result","is_error":False,"result":"ok"})
        """)
        _ = try runtime.submit(branch, prompt: "different", launch: {})
        try await runtime.drain(executable: binary)
        let after = try current(branch)
        XCTAssertEqual(after.remoteID, other)
        XCTAssertNil(after.fork)
        XCTAssertEqual(after.entries.last?.text, "ok")
        XCTAssertTrue(after.title.hasPrefix("↳ "))
        XCTAssertTrue(text("starts").contains("--resume \(remote.uuidString.lowercased())"))
        XCTAssertTrue(text("starts").contains("--fork-session --resume-session-at a2"), text("starts"))
        XCTAssertEqual(try current(session).entries.count, 6)
        XCTAssertEqual(try current(session).remoteID, remote)
    }

    func testBranchBeforeTheFirstMessageStartsOver() throws {
        let session = try talk()
        let branch = try runtime.branch(session, before: session.entries[0].id, home: home)
        XCTAssertTrue(branch.entries.isEmpty)
        XCTAssertNil(branch.remoteID)
        XCTAssertNil(branch.fork)
        // Without the record there is nothing to go on from.
        XCTAssertThrowsError(try runtime.branch(session, before: session.entries[2].id, home: home))
        XCTAssertThrowsError(try runtime.branch(session, before: session.entries[1].id, home: home), "not a message of the user")
        XCTAssertFalse(AgentRuntime.branches(session, at: AgentEntry(.user, "/compact")))
    }

    // MARK: Taking back edits

    func testRewindKeepsPresentVersionsAndRunsOnlyWhatWasShown() throws {
        let session = try talk()
        try record([said("u1", nil, "one"), said(session.entries[4].id.uuidString.lowercased(), "a2", "again")])
        let file = layout.root.appendingPathComponent("a.txt"), missing = layout.root.appendingPathComponent("gone.txt")
        try "edited".write(to: file, atomically: true, encoding: .utf8)
        let binary = try cli("""
        for m in lines():
            r = m["request"]; a = {"commands": []}
            if r["subtype"] == "rewind_files":
                a = {"canRewind": True, "filesChanged": ["\(file.path)", "\(missing.path)"], "insertions": 2, "deletions": 1}
                if not r.get("dry_run"): open("a.txt","w").write("before")
            out({"type":"control_response","response":{"subtype":"success","request_id":m["request_id"],"response":a}})
        """)
        let id = session.entries[4].id
        let plan = try XCTUnwrap(runtime.rewindPreview(session, to: id, home: home, executable: binary))
        XCTAssertEqual(plan.files.count, 2)
        XCTAssertEqual(text("a.txt"), "edited", "looking changes nothing")
        XCTAssertThrowsError(try runtime.rewind(session, to: id, expecting: .init(files: [], insertions: 0, deletions: 0), home: home, executable: binary))
        XCTAssertEqual(text("a.txt"), "edited")

        let kept = layout.root.appendingPathComponent("kept")
        try runtime.rewind(session, to: id, expecting: plan, home: home, executable: binary) { try FileManager.default.moveItem(at: $0, to: kept) }
        XCTAssertEqual(text("a.txt"), "before")
        XCTAssertEqual(text("kept/a.txt"), "edited")
        XCTAssertTrue(try store.db.query("SELECT 1 FROM git_operations").isEmpty)
        struct Full: Error {}
        try "edited".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try runtime.rewind(session, to: id, expecting: plan, home: home, executable: binary) { _ in throw Full() })
        XCTAssertEqual(text("a.txt"), "edited", "nothing is changed without a copy")
        let branch = try runtime.branch(session, before: id, restored: ["a.txt"], home: home)
        XCTAssertEqual(branch.entries.last?.restoredFiles, ["a.txt"])
    }

    func testRewindWaitsForOtherAgentsInTheFolder() throws {
        let session = try talk()
        try record([said("u1", nil, "one")])
        _ = try runtime.submit(AgentSession(worktreeId: tree.id, provider: .codex), prompt: "x", launch: {})
        XCTAssertThrowsError(try runtime.rewind(session, to: session.entries[0].id, expecting: .init(files: [], insertions: 0, deletions: 0), home: home, executable: "/usr/bin/false"))
    }

    // MARK: Commands

    func testCommandsAndShare() throws {
        let binary = try cli("""
        for m in lines():
            s = m["request"]["subtype"]
            a = {"commands": [{"name":"compact","description":"Shorten\\nit"},{"name":"clear"},{"name":"__x"},{"name":"docs","description":"Write docs (user)","descriptionEnding":" (user)","argumentHint":"[topic]"}]}
            if s == "get_context_usage": a = {"totalTokens": 300, "maxTokens": 1000, "categories": [{"id":"messages","tokens":120},{"id":"skills","tokens":180}]}
            out({"type":"noise"})
            out({"type":"control_response","response":{"subtype":"success","request_id":m["request_id"],"response":a}})
        """)
        XCTAssertEqual(try ClaudeControl.commands(in: layout.root.path, executable: binary),
                       [.init(name: "compact", detail: "Shorten it"), .init(name: "docs", detail: "Write docs", hint: "[topic]")])
        let share = try XCTUnwrap(ClaudeControl.share(talk(), directory: layout.root.path, executable: binary))
        XCTAssertEqual([share.conversation, share.overhead], [120, 180])
        XCTAssertEqual(share.context.level, 0.3)
        XCTAssertFalse(text("starts").split(separator: "\n").contains { !$0.contains("--no-session-persistence") }, "looking leaves no trace")
        XCTAssertThrowsError(try ClaudeControl.commands(in: layout.root.path, executable: "/usr/bin/true"))
    }

    func testCommandSearch() {
        XCTAssertEqual(AgentCommands.query(in: "/com", caret: 4), "com")
        XCTAssertEqual(AgentCommands.query(in: "/ rest", caret: 1), "")
        XCTAssertNil(AgentCommands.query(in: "/com now", caret: 8))
        XCTAssertNil(AgentCommands.query(in: "see /com", caret: 8))
        XCTAssertNil(AgentCommands.query(in: "/usr/bin", caret: 8), "a path")
        let list = ["reload-plugins", "explain", "plan", "ig-plan", "docs"].map { ClaudeControl.Command(name: $0, detail: $0 == "docs" ? "Plan a page" : "") }
        XCTAssertEqual(AgentCommands.search("pl", in: list).map(\.name), ["plan", "reload-plugins", "ig-plan", "explain", "docs"])
        XCTAssertEqual(AgentCommands.search("", in: list).count, 5)
    }
}

extension ClaudeBranchesTests {
    func testAsyncLaunchAndFinalTaskStatusAreIndependent() throws {
        var session = AgentSession(worktreeId: tree.id, provider: .claude)
        var turn = AgentTurn()
        func feed(_ line: String) throws {
            for event in NativeAgent.claude.events(line: Data(line.utf8)) { try turn.apply(event, to: &session) }
        }
        try feed(#"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"a","name":"Agent"}]}}"#)
        try feed(#"{"type":"system","subtype":"task_started","tool_use_id":"a","prompt":"not persisted"}"#)
        try feed(#"{"type":"user","tool_use_result":{"isAsync":true},"message":{"content":[{"type":"tool_result","tool_use_id":"a","content":"launched"}]}}"#)
        XCTAssertEqual(session.entries.first?.succeeded, true)
        XCTAssertEqual(session.entries.first?.childState, .running)
        try feed(#"{"type":"system","subtype":"task_progress","tool_use_id":"a","usage":{"total_tokens":32}}"#)
        try feed(#"{"type":"system","subtype":"task_notification","tool_use_id":"a","status":"failed","summary":"missing index","usage":{"total_tokens":47}}"#)
        XCTAssertEqual(session.entries.count, 1)
        XCTAssertEqual(session.entries.first?.childState, .failed)
        XCTAssertEqual(session.entries.first?.childResponse, "missing index")
        XCTAssertEqual(session.entries.first?.childTokens, 47)
        XCTAssertNil(turn.usage)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(session), as: UTF8.self).contains("not persisted"))
    }
}
