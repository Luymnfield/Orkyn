import Foundation
import XCTest
@testable import ToolulaCore

final class AgentSessionTests: XCTestCase {
    func testTerminalViewportRepaintsAcrossByteBoundaries() {
        let screen = AgentTerminalScreen(rows: 4, cols: 40)
        let raw = "Loading…\u{1B}[1;1H\u{1B}[K你好\u{1B}[6GCLI\r\n\u{1B}[32mready\u{1B}[0m"
        for byte in raw.utf8 { screen.feed(Data([byte])) }
        XCTAssertEqual(screen.text, "你好 CLI\nready")
        screen.feed(Data("\u{1B}[2J\u{1B}[Hdone".utf8))
        XCTAssertEqual(screen.text, "done")
    }

    func testClaudeStreamCoalescesTextAndToolResults() throws {
        var session = AgentSession(worktreeId: "a", provider: .claude)
        var turn = AgentTurn()
        let lines = [
            #"{"type":"system","subtype":"init","session_id":"453a0877-b8f8-41ca-9834-a0fee0056dbc"}"#,
            #"{"type":"stream_event","event":{"delta":{"type":"thinking_delta","thinking":"private"}}}"#,
            #"{"type":"stream_event","event":{"delta":{"type":"text_delta","text":"Hel"}}}"#,
            #"{"type":"stream_event","event":{"delta":{"type":"text_delta","text":"lo"}}}"#,
            #"{"type":"assistant","message":{"content":[{"type":"text","text":"Hello"},{"type":"tool_use","id":"a","name":"Read","input":{"file_path":"README.md"}}]}}"#,
            #"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"a","content":"Contents"}]}}"#,
            #"{"type":"assistant","message":{"content":[{"type":"text","text":"Done"}]}}"#,
            #"{"type":"result","is_error":false,"result":"Done"}"#
        ]
        for line in lines {
            for event in NativeAgent.claude.events(line: Data(line.utf8)) { try turn.apply(event, to: &session) }
        }
        XCTAssertEqual(session.entries.map(\.text), ["Hello", "Read", "Done"])
        XCTAssertTrue(turn.finished && turn.receivedID)
        XCTAssertEqual(session.entries[1].succeeded, true)
        XCTAssertEqual(session.entries[1].detail, "README.md\nContents")
        XCTAssertThrowsError(try turn.apply(.session(UUID()), to: &session))
        XCTAssertEqual(session.remoteID?.uuidString.lowercased(), "453a0877-b8f8-41ca-9834-a0fee0056dbc")
    }

    func testCodexToolStatusAndFailure() throws {
        var session = AgentSession(worktreeId: "a", provider: .codex)
        var turn = AgentTurn()
        for line in [
            "this is not JSON",
            #"{"type":"item.completed","item":{"type":"reasoning","text":"private"}}"#,
            #"{"type":"item.started","item":{"type":"command_execution","id":"1","command":"git status"}}"#,
            #"{"type":"item.completed","item":{"type":"command_execution","id":"1","command":"git status","exit_code":1,"aggregated_output":"oops"}}"#,
            #"{"type":"item.completed","item":{"type":"file_change","id":"2","changes":[{"path":"README.md"}]}}"#,
            #"{"type":"turn.failed","error":{"message":"offline"}}"#
        ] {
            for event in NativeAgent.codex.events(line: Data(line.utf8)) { try turn.apply(event, to: &session) }
        }
        XCTAssertEqual(session.entries.map(\.detail), ["oops", "README.md"])
        XCTAssertEqual(session.entries.first?.succeeded, false)
        XCTAssertEqual(turn.failure, "offline")
        XCTAssertFalse(turn.finished)
    }

    func testRestoreInterruptedTurnInCorrectWorkspaceOnly() throws {
        let layout = CorePathLayout(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: layout.root) }
        let db = try ToolulaDatabase(layout: layout)
        let project = try WorkspaceManager(store: db, layout: layout).addProject(path: layout.root.path, kind: .folder)
        let wid = try XCTUnwrap(db.listWorktrees(projectId: project.id).first?.id)
        var session = AgentSession(worktreeId: wid, provider: .codex)
        session.remoteID = UUID()
        session.entries = [AgentEntry(.user, "Use this worktree")]
        session.busy = true
        try db.saveAgentSession(session)
        let tab = WorkspaceTab(title: "Codex", kind: .agent(sessionId: session.id))
        let pane = WorkspacePaneNode.leaf(id: UUID(), tabs: [tab], activeTabId: tab.id)
        try db.saveLayout(pane, forWorktreeId: wid)
        let reopened = try ToolulaDatabase(layout: layout)
        XCTAssertEqual(try reopened.loadLayout(forWorktreeId: wid), pane)
        XCTAssertNil(try reopened.agentSession(id: session.id, worktreeId: "unrelated"))
        XCTAssertTrue(try reopened.agentHistory(worktreeId: "unrelated").isEmpty)
        XCTAssertEqual(try reopened.agentHistory(worktreeId: wid).first?.title, "Use this worktree")
        let restored = try XCTUnwrap(reopened.agentSession(id: session.id, worktreeId: wid))
        XCTAssertEqual(restored.remoteID, session.remoteID)
        XCTAssertEqual(restored.entries.map(\.kind), [.user, .interrupted])
        XCTAssertFalse(restored.busy)
    }
}
