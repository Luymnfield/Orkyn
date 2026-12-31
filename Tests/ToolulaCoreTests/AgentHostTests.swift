import XCTest
@testable import ToolulaCore

/// One CLI serves several turns, and is replaced whenever it could give a wrong answer.
final class AgentHostTests: XCTestCase {
    let layout = CorePathLayout(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    var store: ToolulaDatabase!
    var runtime: AgentRuntime!
    var tree: WorktreeRecord!

    override func setUpWithError() throws {
        store = try ToolulaDatabase(layout: layout)
        runtime = AgentRuntime(store: store)
        let project = try WorkspaceManager(store: store, layout: layout).addProject(path: layout.root.path, kind: .folder)
        tree = try XCTUnwrap(store.listWorktrees(projectId: project.id).first)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: layout.root) }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.withLock { value } }
        func set() { lock.withLock { value = true } }
    }

    private func fixture(_ body: String) throws -> String {
        let path = layout.root.appendingPathComponent("cli")
        try ("#!/bin/sh\necho \"$*\" >> starts\n" + body).write(to: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path)
        return path.path
    }

    private var starts: [String] {
        ((try? String(contentsOf: layout.root.appendingPathComponent("starts"))) ?? "").split(separator: "\n").map(String.init)
    }

    private func wait(_ what: String, line: UInt = #line, _ condition: () throws -> Bool) async throws {
        for _ in 0..<400 {
            if try condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out: " + what, line: line)
        throw CancellationError()
    }

    private func ask(_ prompt: String, _ session: AgentSession, line: UInt = #line) async throws -> AgentSession {
        _ = try runtime.submit(session, prompt: prompt, launch: {})
        try await wait(prompt, line: line) { try store.agentSession(id: session.id, worktreeId: tree.id)?.busy == false }
        return try XCTUnwrap(store.agentSession(id: session.id, worktreeId: tree.id))
    }

    private func hosting(_ session: AgentSession, _ cli: String, _ body: () async throws -> Void) async throws {
        let stop = Flag(), runtime = runtime!, id = session.id, worktree = tree.id
        let host = Task { try await runtime.host(id, worktree: worktree, executable: cli, retired: { stop.isSet }) }
        do { try await body() } catch { stop.set(); AgentSignal.post(id); _ = try? await host.value; throw error }
        stop.set()
        AgentSignal.post(id)
        try await host.value
    }

    private func claude(_ id: UUID, _ extra: String = "") -> String {
        """
        n=0
        while IFS= read -r line; do
          n=$((n+1))
          echo '{"type":"system","subtype":"init","session_id":"\(id)"}'
          echo "{\\"type\\":\\"result\\",\\"is_error\\":false,\\"result\\":\\"$$ answer $n\\"}"
          \(extra)
        done
        """
    }

    func testClaudeStartsBeforeTheMessageAndServesEveryTurn() async throws {
        let remote = UUID(), cli = try fixture(claude(remote))
        var session = AgentSession(worktreeId: tree.id, provider: .claude)
        try store.saveAgentSession(session)
        try await hosting(session, cli) {
            try await wait("warm") { starts.count == 1 }
            session = try await ask("one", session)
            session = try await ask("two", session)
            XCTAssertEqual(session.entries.map(\.kind), [.user, .assistant, .user, .assistant])
            XCTAssertTrue(session.entries[1].text.hasSuffix("answer 1"))
            XCTAssertTrue(session.entries[3].text.hasSuffix("answer 2"))
            XCTAssertEqual(starts.count, 1)
            session = try runtime.setModel("opus", effort: "xhigh", for: session)
            AgentSignal.post(session.id)
            try await wait("restart") { starts.count == 2 }
            XCTAssertTrue(starts[1].hasSuffix("--resume \(remote.uuidString.lowercased()) --model opus --effort xhigh"), starts[1])
            session = try await ask("three", session)
            XCTAssertTrue(session.entries.last?.text.hasSuffix("answer 1") == true)
            XCTAssertEqual(starts.count, 2)
        }
    }

    func testOutputOfASelfStartedTurnNeverBecomesTheNextAnswer() async throws {
        let remote = UUID()
        let cli = try fixture(claude(remote, #"echo '{"type":"result","is_error":false,"result":"stray"}'"#))
        var session = AgentSession(worktreeId: tree.id, provider: .claude)
        try store.saveAgentSession(session)
        try await hosting(session, cli) {
            session = try await ask("one", session)
            try await Task.sleep(for: .milliseconds(50))
            session = try await ask("two", session)
            XCTAssertFalse(session.entries.contains { $0.text == "stray" })
            XCTAssertTrue(session.entries.last?.text.hasSuffix("answer 1") == true)
        }
    }

    func testLateChildResultDoesNotOverwriteMainAnswer() async throws {
        let remote = UUID()
        let cli = try fixture("""
        IFS= read -r line
        echo '{"type":"system","subtype":"init","session_id":"\(remote)"}'
        echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"a","name":"Agent"}]}}'
        echo '{"type":"system","subtype":"background_tasks_changed","tasks":[{"task_id":"a"}]}'
        echo '{"type":"result","is_error":false,"result":"main answer"}'
        echo '{"type":"assistant","parent_tool_use_id":"a","message":{"content":[{"type":"tool_use","name":"Read","id":"b"}]}}'
        echo '{"type":"user","parent_tool_use_id":"a","message":{"content":[{"type":"tool_result","tool_use_id":"b","content":"ok"}]}}'
        echo '{"type":"system","subtype":"task_notification","tool_use_id":"a","status":"completed","summary":"child answer","usage":{"total_tokens":51}}'
        echo '{"type":"result","is_error":false,"result":"stray"}'
        echo '{"type":"system","subtype":"background_tasks_changed","tasks":[]}'
        """)
        let session = AgentSession(worktreeId: tree.id, provider: .claude)
        try store.saveAgentSession(session)
        try await hosting(session, cli) {
            let saved = try await ask("go", session)
            let parent = try XCTUnwrap(saved.entries.first { $0.text == "Agent" })
            XCTAssertEqual(parent.childState, .completed)
            XCTAssertEqual(parent.childTokens, 51)
            XCTAssertEqual(parent.childResponse, "child answer")
            XCTAssertEqual(saved.entries.first { $0.text == "Read" }?.parentTool, parent.id)
            XCTAssertEqual(saved.entries.filter { $0.kind == .assistant }.map(\.text), ["main answer"])
        }
    }

    func testBackgroundTasksEndTheProcessWithTheTurn() async throws {
        let remote = UUID()
        let cli = try fixture("""
        IFS= read -r line
        echo '{"type":"system","subtype":"init","session_id":"\(remote)"}'
        echo '{"type":"system","subtype":"background_tasks_changed","tasks":[{"task_id":"a"}]}'
        echo '{"type":"result","is_error":false,"result":"started"}'
        while IFS= read -r line; do echo reused >> reused; done
        """)
        var session = AgentSession(worktreeId: tree.id, provider: .claude)
        try store.saveAgentSession(session)
        try await hosting(session, cli) {
            session = try await ask("one", session)
            session = try await ask("two", session)
            XCTAssertEqual(session.entries.map(\.text), ["one", "started", "two", "started"])
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: layout.root.appendingPathComponent("reused").path))
    }

    func testCodexKeepsItsThreadOpenAndSendsTheEffort() async throws {
        let remote = UUID()
        let cli = try fixture("""
        while IFS= read -r line; do
          echo "$line" >> frames
          id=$(printf '%s' "$line" | sed -n 's/.*"id":\\([0-9]*\\).*/\\1/p')
          case "$line" in
            *turn*start*)
              echo "{\\"id\\":$id,\\"result\\":{\\"turn\\":{\\"id\\":\\"t$id\\"}}}"
              echo "{\\"method\\":\\"item/completed\\",\\"params\\":{\\"threadId\\":\\"\(remote)\\",\\"turnId\\":\\"t$id\\",\\"item\\":{\\"id\\":\\"x\\",\\"type\\":\\"agentMessage\\",\\"text\\":\\"answer $id\\"}}}"
              echo "{\\"method\\":\\"turn/completed\\",\\"params\\":{\\"threadId\\":\\"\(remote)\\",\\"turn\\":{\\"id\\":\\"t$id\\",\\"status\\":\\"completed\\"}}}";;
            *thread*start*) echo "{\\"id\\":$id,\\"result\\":{\\"thread\\":{\\"id\\":\\"\(remote)\\"}}}";;
            *clientInfo*) echo "{\\"id\\":$id,\\"result\\":{}}";;
          esac
        done
        """)
        var session = AgentSession(worktreeId: tree.id, provider: .codex)
        session.effort = "high"
        try store.saveAgentSession(session)
        try await hosting(session, cli) {
            session = try await ask("one", session)
            session = try await ask("two", session)
        }
        XCTAssertEqual(session.entries.map(\.text), ["one", "answer 3", "two", "answer 4"])
        XCTAssertEqual(session.remoteID, remote)
        XCTAssertEqual(starts.count, 1)
        let frames = try String(contentsOf: layout.root.appendingPathComponent("frames")).split(separator: "\n")
        XCTAssertEqual(frames.filter { $0.contains("\"effort\":\"high\"") }.count, 2)
    }

    func testApprovalKeepsTheCLIFromStartingEarly() async throws {
        let cli = try fixture(claude(UUID()))
        var session = AgentSession(worktreeId: tree.id, provider: .claude)
        session.requireApproval = true
        try store.saveAgentSession(session)
        try await hosting(session, cli) { try await Task.sleep(for: .milliseconds(200)) }
        XCTAssertTrue(starts.isEmpty)
    }

    func testPreparedConversationsStayOutOfHistoryUntilUsed() throws {
        var unused = AgentSession(worktreeId: tree.id, provider: .claude), used = unused
        unused.prepared = true
        used = AgentSession(worktreeId: tree.id, provider: .claude)
        used.prepared = true
        try store.saveAgentSession(unused)
        try store.saveAgentSession(used)
        XCTAssertTrue(try store.agentHistory(worktreeId: tree.id).isEmpty)
        _ = try runtime.submit(used, prompt: "go", launch: {})
        try store.discardPreparedAgentSessions()
        XCTAssertEqual(try store.agentHistory(worktreeId: tree.id).map(\.id), [used.id])
        XCTAssertNil(try store.agentSession(id: unused.id, worktreeId: tree.id))
    }

    func testCatalogReadsTheCLIsOwnList() {
        let claude = AgentCatalog.claude(["models": [
            ["value": "default", "displayName": "Default", "description": "Opus", "supportedEffortLevels": ["low", "max"]],
            ["value": "haiku", "resolvedModel": "claude-haiku-5-5", "displayName": "Haiku 5.5"]
        ] as [AgentJSON]])
        XCTAssertEqual(claude.map(\.id), ["", "haiku"])
        XCTAssertEqual(claude[0].efforts, ["low", "max"])
        XCTAssertEqual(claude[1].resolved, "claude-haiku-5-5")
        let codex = AgentCatalog.codex(["data": [
            ["model": "a", "displayName": "A", "hidden": false, "defaultReasoningEffort": "low",
             "supportedReasoningEfforts": [["reasoningEffort": "low"], ["reasoningEffort": "ultra"]]],
            ["model": "b", "hidden": true]
        ] as [AgentJSON]])
        XCTAssertEqual(codex, [AgentModel(id: "a", name: "A", efforts: ["low", "ultra"], defaultEffort: "low")])
    }
}

extension AgentHostTests {
    func testPauseSurvivesReopenAndSuspendsOnlyCurrentTurn() async throws {
        let session = AgentSession(worktreeId: tree.id, provider: .claude)
        let request = try runtime.submit(session, prompt: "run", launch: {})
        let turn = try XCTUnwrap(request.entries.last?.id)
        let script = try fixture("""
            read -r line
            echo '{"type":"system","subtype":"init","session_id":"\(UUID())"}'
            while [ ! -e go ]; do sleep .05; done
            echo '{"type":"result","is_error":false,"result":"resumed"}'
            """)
        try runtime.setPaused(true, session: session.id, turn: turn)
        let other = AgentRuntime(store: try ToolulaDatabase(layout: layout))
        XCTAssertEqual(try other.active().first?.manuallyPaused, true)
        try await other.drain(executable: script)
        XCTAssertTrue(starts.isEmpty)
        XCTAssertThrowsError(try other.setPaused(false, session: session.id, turn: UUID(), launch: {}))
        try other.setPaused(false, session: session.id, turn: turn, launch: {})
        let job = Task { try await other.drain(executable: script) }
        defer { job.cancel() }
        try await wait("launched") { !self.starts.isEmpty }
        try runtime.setPaused(true, session: session.id, turn: turn)
        try await Task.sleep(for: .milliseconds(500))
        try Data().write(to: layout.root.appendingPathComponent("go"))
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(try other.active().first?.turnID, turn)
        try runtime.setPaused(false, session: session.id, turn: turn, launch: {})
        try await job.value
        XCTAssertTrue(try other.active().isEmpty)
        XCTAssertEqual(starts.count, 1)
        XCTAssertEqual(try store.agentSession(id: session.id, worktreeId: tree.id)?.entries.last?.text, "resumed")
    }

    func testFailureRetryRequiresMatchingTurnAndPreservesApproval() async throws {
        let session = AgentSession(worktreeId: tree.id, provider: .claude)
        let submitted = try runtime.submit(session, prompt: "retry me", launch: {})
        let turn = try XCTUnwrap(submitted.entries.last?.id.uuidString)
        try await runtime.drain(executable: fixture("read line; exit 23"))
        let failed = try XCTUnwrap(store.agentSession(id: session.id, worktreeId: tree.id))
        _ = try runtime.setConfirmation(true, for: failed)
        XCTAssertThrowsError(try runtime.retryFailed(session: session.id, tree: tree.id, turn: "old", launch: {}))
        try runtime.retryFailed(session: session.id, tree: tree.id, turn: turn, launch: {})
        XCTAssertEqual(try runtime.active().first?.state, .awaitingApproval)
        XCTAssertThrowsError(try runtime.retryFailed(session: session.id, tree: tree.id, turn: turn, launch: {}))
        XCTAssertEqual(starts.count, 1)
    }
}
