import XCTest
@testable import ToolulaCore
@testable import ToolulaAI

final class AgentControllerTests: XCTestCase {
    private var layout: CorePathLayout!
    private var db: ToolulaDatabase!
    private var worktree: WorktreeRecord!

    override func setUpWithError() throws {
        layout = CorePathLayout(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        db = try ToolulaDatabase(layout: layout)
        let project = try WorkspaceManager(store: db, layout: layout).addProject(path: layout.root.path, kind: .folder)
        worktree = try XCTUnwrap(db.listWorktrees(projectId: project.id).first)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: layout.root)
    }

    private func fixture(_ script: String) throws -> String {
        let path = layout.root.appendingPathComponent("test cli")
        try ("#!/bin/sh\nset -eu\n" + script).write(to: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path)
        return path.path
    }

    @MainActor private func waitUntil(line: UInt = #line, _ predicate: () -> Bool) async throws {
        for _ in 0..<250 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw WaitError.timeout(line)
    }

    private enum WaitError: Error { case timeout(UInt) }

    @MainActor func testApprovalsAreBoundToOneRequestEvenAcrossStopsAndStaleClicks() async throws {
        let chat = ChatStore(root: layout.root)
        let a = Conversation(model: "local"), b = Conversation(model: "local")
        chat.conversations = [a, b]
        let call = ToolCall(id: "same-tool-id", name: "test", arguments: "{}")
        let one = Task { await chat.askApproval(a.id, call, "A") }
        let two = Task { await chat.askApproval(b.id, call, "B") }
        defer { one.cancel(); two.cancel() }
        try await waitUntil { chat.approvals.count == 2 }
        let first = try XCTUnwrap(chat.approval(for: a.id))
        let second = try XCTUnwrap(chat.approval(for: b.id))
        XCTAssertNotEqual(first.mailboxID, second.mailboxID)
        chat.answerApproval(second.id, true)
        chat.answerApproval(second.id, false)
        XCTAssertEqual(chat.approvals.map(\.id), [first.id])
        chat.stop(a.id)
        let allowed = await two.value
        let rejected = await one.value
        XCTAssertTrue(allowed)
        XCTAssertFalse(rejected)
        let next = Task { await chat.askApproval(a.id, call, "C") }
        defer { next.cancel() }
        try await waitUntil { chat.approvals.count == 1 }
        chat.answerApproval(first.id, true, always: true)
        XCTAssertFalse(chat.conversations[0].autoApprove)
        next.cancel()
        let cancelled = await next.value
        XCTAssertFalse(cancelled)
        XCTAssertTrue(chat.approvals.isEmpty)
    }

    @MainActor func testChatTerminalChatRoundTripForAllProviders() async throws {
        for provider in NativeAgent.allCases {
            let id = UUID()
            let cli = try fixture("""
            printf '%s\\n' "$*" >> args-\(provider.rawValue)
            if [ -t 0 ]; then
              echo Ready
              read -r input
              printf '%s' "$input" > tty-\(provider.rawValue)
              exit 0
            fi
            IFS= read -r line
            if [ "$1" = --print ]; then
              printf '%s' "$line" > prompt-claude
              echo '{"type":"system","subtype":"init","session_id":"\(id)"}'
              printf '%s' '{"type":"result","is_error":false,"result":"Hello"}'
            else
              echo '{"id":1,"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true}}}'
              if [ "$1" = app-server ]; then IFS= read -r initialized; fi
              IFS= read -r start
              printf '%s' "$start" > start-\(provider.rawValue)
              echo '{"id":2,"result":{"thread":{"id":"\(id)"},"sessionId":"\(provider.wireID(id))"}}'
              IFS= read -r prompt
              printf '%s' "$prompt" > prompt-\(provider.rawValue)
              if [ "$1" = app-server ]; then
                echo '{"id":3,"result":{"turn":{"id":"t"}}}'
                echo '{"method":"item/completed","params":{"threadId":"\(id)","turnId":"t","item":{"id":"x","type":"agentMessage","text":"Hello"}}}'
                echo '{"method":"turn/completed","params":{"threadId":"\(id)","turn":{"id":"t","status":"completed"}}}'
              else
                echo '{"method":"session/update","params":{"sessionId":"\(provider.wireID(id))","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Hello"}}}}'
                echo '{"id":3,"result":{"stopReason":"end_turn"}}'
              fi
            fi
            """)
            let session = AgentSession(worktreeId: worktree.id, provider: provider)
            let controller = AgentController(session: session, database: db, directory: worktree.path, executable: cli)
            let prompt = "中文\n$(touch injected) ' & ;"
            controller.draft = prompt
            controller.send()
            try await waitUntil { !controller.session.busy }
            XCTAssertEqual(controller.session.entries.last?.text, "Hello")
            XCTAssertEqual(controller.session.remoteID, id)
            XCTAssertFalse(FileManager.default.fileExists(atPath: layout.root.appendingPathComponent("injected").path))
            let sent = try Data(contentsOf: layout.root.appendingPathComponent("prompt-" + provider.rawValue))
            if provider == .claude {
                let frame = try XCTUnwrap(try JSONSerialization.jsonObject(with: sent) as? [String: Any])
                XCTAssertEqual((frame["message"] as? [String: String])?["content"], prompt)
            } else {
                let frame = try XCTUnwrap(try JSONSerialization.jsonObject(with: sent) as? [String: Any])
                let params = try XCTUnwrap(frame["params"] as? [String: Any])
                let content = params[provider == .codex ? "input" : "prompt"] as? [[String: String]]
                XCTAssertEqual(content?.first?["text"], prompt)
            }
            controller.openTerminal()
            let tty = try XCTUnwrap(controller.terminal)
            try await waitUntil { tty.fullText().contains("Ready") }
            controller.draft = "queued"
            controller.send()
            XCTAssertEqual(controller.draft, "queued")
            tty.write("continue", enter: true)
            try await waitUntil { !controller.session.busy }
            XCTAssertEqual(try String(contentsOf: layout.root.appendingPathComponent("tty-" + provider.rawValue)), "continue")
            let reopened = try XCTUnwrap(db.agentSession(id: session.id, worktreeId: worktree.id))
            XCTAssertEqual(reopened.entries.last?.kind, .terminal)
            let next = AgentController(session: reopened, database: db, directory: worktree.path, executable: cli)
            next.draft = "again"
            next.send()
            try await waitUntil { !next.session.busy }
            XCTAssertEqual(next.session.entries.map(\.kind), [.user, .assistant, .terminal, .user, .assistant])
            let args = try String(contentsOf: layout.root.appendingPathComponent("args-" + provider.rawValue))
            let sid = id.uuidString.lowercased()
            if provider != .claude {
                let start = try Data(contentsOf: layout.root.appendingPathComponent("start-" + provider.rawValue))
                let request = try XCTUnwrap(try JSONSerialization.jsonObject(with: start) as? [String: Any])
                let params = try XCTUnwrap(request["params"] as? [String: Any])
                XCTAssertEqual(params[provider == .codex ? "threadId" : "sessionId"] as? String, provider.wireID(id))
                XCTAssertEqual(request["method"] as? String, provider == .codex ? "thread/resume" : "session/load")
            }
            let expected = provider.takesOptions
                ? [provider.arguments(resuming: nil).joined(separator: " "), provider.terminalArguments(resuming: id).joined(separator: " "), provider.arguments(resuming: nil).joined(separator: " ")]
                : provider == .gemini
                ? ["--approval-mode=default --acp", "--resume \(sid)", "--approval-mode=default --acp"]
                : provider == .codex
                ? ["app-server --listen stdio://", "resume --no-alt-screen --no-daemon \(sid)", "app-server --listen stdio://"]
                : ["--print --output-format stream-json --verbose --include-partial-messages --input-format stream-json --permission-prompt-tool stdio --replay-user-messages", "--resume \(sid)",
                   "--print --output-format stream-json --verbose --include-partial-messages --input-format stream-json --permission-prompt-tool stdio --replay-user-messages --resume \(sid)"]
            XCTAssertEqual(args.components(separatedBy: "\n").dropLast(), expected[...])
        }
    }

    @MainActor func testStopAndIncompleteStreamAreNotSilentlyRetried() async throws {
        let cli = try fixture("read -r input\necho started > marker\nexec sleep 20\n")
        let session = AgentSession(worktreeId: worktree.id, provider: .codex)
        let controller = AgentController(session: session, database: db, directory: worktree.path, executable: cli)
        controller.draft = "run"
        controller.send()
        try await waitUntil { FileManager.default.fileExists(atPath: self.layout.root.appendingPathComponent("marker").path) }
        controller.stop()
        try await waitUntil { !controller.session.busy }
        XCTAssertEqual(controller.session.entries.map(\.kind), [.user, .interrupted])
        _ = try fixture("read -r input\necho 'invalid'\n")
        controller.draft = "retry"
        controller.send()
        try await waitUntil { !controller.session.busy }
        XCTAssertEqual(controller.session.entries.last?.kind, .failure)
        XCTAssertNil(controller.session.remoteID)
        controller.openTerminal()
        XCTAssertNil(controller.terminal)
    }
}

extension AgentControllerTests {
    @MainActor func testPreflightSettingSurvivesReopeningAndDoesNotLaunchBeforeApproval() async throws {
        let session = AgentSession(worktreeId: worktree.id, provider: .gemini)
        let cli = try fixture("echo unexpected > started")
        let first = AgentController(session: session, database: db, directory: worktree.path, executable: cli)
        first.requireApproval = true
        let restored = try XCTUnwrap(db.agentSession(id: session.id, worktreeId: worktree.id))
        let second = AgentController(session: restored, database: db, directory: worktree.path, executable: cli)
        XCTAssertTrue(second.requireApproval)
        second.draft = "verify"
        second.send()
        XCTAssertTrue(second.awaitingApproval)
        let client = AgentRuntime(store: try ToolulaDatabase(layout: layout))
        let request = try XCTUnwrap(client.reviews().first)
        try client.decide(request.id, allow: false)
        try await waitUntil { !second.session.busy }
        XCTAssertFalse(second.awaitingApproval)
        XCTAssertEqual(second.session.entries.last?.detail, "declined")
        XCTAssertFalse(FileManager.default.fileExists(atPath: layout.root.appendingPathComponent("started").path))
    }
}

extension AgentControllerTests {
    @MainActor func testReviewOnlySimplifiesLocalCommandsWithoutAdditionalArguments() throws {
        func display(_ provider: String, _ detail: [String: Any]) throws -> String? {
            let input: [String: Any] = [
                "id": UUID().uuidString, "sessionId": UUID().uuidString, "provider": provider,
                "tool": provider == "codex" ? "Shell" : "execute", "directory": "/var/demo", "context": "",
                "detail": String(decoding: try JSONSerialization.data(withJSONObject: detail), as: UTF8.self)
            ]
            let item = try JSONDecoder().decode(AgentRuntime.Review.self, from: JSONSerialization.data(withJSONObject: input))
            return NeedsYouView.command(for: item)
        }
        XCTAssertEqual(try display("codex", ["command": "ls", "environmentId": "local"]), "ls")
        XCTAssertNil(try display("codex", ["command": "ls", "environmentId": "remote"]))
        XCTAssertNil(try display("codex", ["command": "ls", "networkApprovalContext": ["host": "example.org"]]))
        func content(_ path: String) -> [[String: Any]] {
            [["type": "content", "content": ["type": "text", "text": "[current working directory \(path)]"]]]
        }
        XCTAssertEqual(try display("gemini", ["title": "ls", "content": content("/private/var/demo")]), "ls")
        XCTAssertNil(try display("gemini", ["title": "ls", "content": content("/var/other")]))
        XCTAssertNil(try display("gemini", ["title": "ls", "rawInput": ["command": "pwd"]]))
        XCTAssertNil(try display("gemini", ["title": "first\nsecond"]))
    }
}
