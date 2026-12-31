import XCTest
import ToolulaCore
@testable import ToolulaAI

final class WorkbenchParityTests: XCTestCase {
    func testChatHistoryOnlyRestoresChatsFromThisWorktree() {
        var history = ClosedChats()
        let leaf = UUID()
        let a = WorkspaceTab(title: "A", kind: .agent(sessionId: UUID()))
        let b = WorkspaceTab(title: "B", kind: .chat(conversationId: UUID()))
        let term = WorkspaceTab(title: "zsh", kind: .terminal(handle: "123"))
        history.record([a, b, term], leaf: leaf, worktree: "one")
        history.record([a], leaf: leaf, worktree: "one")
        history.record([b], leaf: leaf, worktree: "two")
        XCTAssertEqual(history.pop(in: "one")?.tab.id, a.id)
        XCTAssertEqual(history.pop(in: "one")?.tab.id, b.id)
        XCTAssertNil(history.pop(in: "one"))
        XCTAssertEqual(history.pop(in: "two")?.leaf, leaf)
        let layout = WorkspacePaneNode.leaf(id: leaf, tabs: [b], activeTabId: b.id)
            .splittingLeaf(leaf, axis: .horizontal, newTab: a)
        XCTAssertEqual(layout.location(of: b.kind)?.leaf, leaf)
        XCTAssertEqual(layout.location(of: a.kind)?.tab, a.id)
    }

    func testBotPreferencesSurviveRelaunchAndDoNotChangeBotOrderAtSource() throws {
        let bots = ["A","B","C"].map { BotRecord(id: $0, name: $0, role: "work", preamble: "") }
        var layout = BotOrganization()
        layout.togglePin("B")
        layout.togglePin("C")
        layout.move("B", to: " Team ")
        layout.move("C", to: "Team")
        layout = try JSONDecoder().decode(BotOrganization.self, from: JSONEncoder().encode(layout))
        XCTAssertEqual(layout.ordered(bots, in: nil, matching: "").map(\.id), ["C","B","A"])
        XCTAssertEqual(layout.ordered(bots, in: "Team", matching: "b").map(\.id), ["B"])
        layout.move("C", to: " ")
        XCTAssertEqual(layout.ordered(bots, in: "", matching: "").map(\.id), ["C","A"])
        layout.togglePin("C")
        layout.forget("B")
        XCTAssertEqual(layout.ordered(bots, in: nil, matching: ""), bots)
        XCTAssertTrue(layout.folders.isEmpty)
    }

    @MainActor func testStoppingWatchBeforeItsReadDiscardsTheJobAndSavedPreference() throws {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let layout = CorePathLayout(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: layout.root) }
        let db = try ToolulaDatabase(layout: layout)
        let monitor = GitHubMonitor(defaults: defaults, database: db)
        let entry = GitHubMonitor.Subscription(repo: "Example/Photos", number: 42)
        monitor.start(entry)
        XCTAssertEqual(GitHubMonitor(defaults: defaults, database: db).entries.keys.first, "example/photos#42")
        XCTAssertEqual(try db.githubWatches().first?.id, "example/photos#42")
        monitor.setAutoFix(true, for: "Example/Photos", number: 42, worktreeId: nil, provider: .codex)
        XCTAssertEqual(try db.githubWatch(repo: "Example/Photos", number: 42)?.autoFix, true)
        XCTAssertEqual(try db.githubWatch(repo: "Example/Photos", number: 42)?.provider, .codex)
        let sha = String(repeating: "a", count: 40)
        let snap = PullRequestWatch(state: "OPEN", isDraft: false, headRefOid: sha, mergeable: "MERGEABLE",
                                    reviewDecision: nil, checks: "FAILURE", comment: nil, review: nil, threads: 0)
        _ = try db.recordPullRequestWatchUpdate(repo: "Example/Photos", number: 42, fresh: snap, title: "CI", failedChecks: ["test"])
        monitor.reloadRepairs()
        XCTAssertEqual(monitor.pendingRepairs.count, 1)
        monitor.stop(entry.id)
        XCTAssertTrue(GitHubMonitor(defaults: defaults, database: db).entries.isEmpty)
        XCTAssertTrue(try db.githubWatches().isEmpty)
        XCTAssertTrue(monitor.pendingRepairs.isEmpty)
    }
}

extension WorkbenchParityTests {
    @MainActor func testWebKitDocumentsAndHandlesStayInTheirOwnChat() async throws {
        _ = NSApplication.shared
        let a = UUID(), b = UUID()
        defer { BrowserController.forget(a); BrowserController.forget(b) }
        let first = BrowserController.browser(for: a)
        let second = BrowserController.browser(for: b)
        XCTAssertTrue(first === BrowserController.browser(for: a))
        XCTAssertFalse(first === second)
        first.webView.loadHTMLString("<button>Alpha</button>", baseURL: nil)
        second.webView.loadHTMLString("<button>Beta</button>", baseURL: nil)
        for _ in 0..<80 where first.webView.isLoading || second.webView.isLoading {
            try await Task.sleep(for: .milliseconds(50))
        }
        _ = await first.readPage()
        _ = await second.readPage()
        XCTAssertEqual(first.elements[1]?.text, "Alpha")
        XCTAssertEqual(second.elements[1]?.text, "Beta")
        BrowserController.forget(a)
        XCTAssertTrue(first.elements.isEmpty)
        XCTAssertFalse(first === BrowserController.browser(for: a))
        XCTAssertEqual(second.elements[1]?.text, "Beta")
    }
}

extension WorkbenchParityTests {
    func testNextStepUsesLocalStateAndSkipsBusyAndCommandTurns() {
        var session = AgentSession(worktreeId: "demo", provider: .codex)
        session.entries = [.init(.user, "fix"), .init(.assistant, "Untrusted suggestion")]
        XCTAssertEqual(AgentFollowUp.next(session, conflicts: false, changed: true), .verify)
        XCTAssertEqual(AgentFollowUp.next(session, conflicts: true, changed: true), .conflicts)
        XCTAssertNil(AgentFollowUp.next(session, conflicts: false, changed: false))
        session.entries.insert(.init(.tool, "failed", succeeded: false), at: 1)
        XCTAssertEqual(AgentFollowUp.next(session, conflicts: false, changed: true), .diagnose)
        session.busy = true
        XCTAssertNil(AgentFollowUp.next(session, conflicts: false, changed: true))
        session.busy = false
        session.entries[0].text = "/clear"
        XCTAssertNil(AgentFollowUp.next(session, conflicts: false, changed: true))
    }
}
