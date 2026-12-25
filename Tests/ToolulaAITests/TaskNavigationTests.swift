import XCTest
import ToolulaCore
@testable import ToolulaAI

final class TaskNavigationTests: XCTestCase {
    let layout = CorePathLayout(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: layout.root.path) { try FileManager.default.removeItem(at: layout.root) }
    }

    func testActiveAndSavedSessionsShareOneDestination() throws {
        let db = try ToolulaDatabase(layout: layout)
        let project = try WorkspaceManager(store: db, layout: layout).addProject(path: layout.root.path, kind: .folder)
        let tree = try XCTUnwrap(db.listWorktrees().first)
        let runtime = AgentRuntime(store: db)
        let task = AgentSession(worktreeId: tree.id, provider: .claude)
        _ = try runtime.submit(task, prompt: "Photo index", requireApproval: true)
        var old = AgentSession(worktreeId: tree.id, provider: .codex)
        old.entries = [AgentEntry(.user, "Rebuild catalog"), AgentEntry(.assistant, "Unindexed private text")]
        try db.saveAgentSession(old)
        let links = TaskLink.index(trees: [tree], projects: [project], sessions: try TaskSession.history(db),
                                   active: try runtime.active(), runs: [], workers: [], bots: [], jobs: [], background: [], waiting: [])
        XCTAssertEqual(links.count, 3)
        XCTAssertEqual(links.first?.target, .session(tree.id, .claude, task.id))
        XCTAssertEqual(links[1].target, .session(tree.id, .codex, old.id))
        XCTAssertEqual(links[2].target, .checkout(tree.id))
        XCTAssertTrue(links.first?.keywords.contains("awaitingApproval") == true)
        XCTAssertFalse(links.contains { ($0.title + $0.detail + $0.keywords).contains("Unindexed") })
        XCTAssertEqual(try runtime.reviews().count, 1)
    }

    func testLinearSearchResolvesOriginalSessionAfterRestart() throws {
        let db = try ToolulaDatabase(layout: layout)
        let project = try WorkspaceManager(store: db, layout: layout).addProject(path: layout.root.path, kind: .folder)
        let tree = try XCTUnwrap(db.listWorktrees().first)
        let json = #"{"id":"12345678-9abc-4def-9123-456789abcdef","identifier":"PIC-124","title":"Gallery","team":{"name":"Desktop"},"state":{"name":"Open"},"url":"https://linear.app/studio/issue/PIC-124"}"#
        let issue = try JSONDecoder().decode(LinearIssue.self, from: Data(json.utf8))
        let session = try db.newTaskSession(issue.task, worktree: tree.id, provider: .codex)
        try db.saveAgentSession(AgentSession(worktreeId: tree.id, provider: .codex))
        let reopened = try ToolulaDatabase(layout: layout)
        XCTAssertEqual(try TaskSession.history(reopened, issue: issue.task.id).map(\.id), [session.id])
        let links = TaskLink.index(trees: [tree], projects: [project], sessions: try TaskSession.history(reopened),
                                   active: [], runs: [], workers: [], bots: [], jobs: [], background: [], waiting: [])
        let cmds = links.map { link in
            PaletteCommand(id: link.id, kind: .action, icon: link.icon, title: link.title, subtitle: link.detail,
                           keywords: link.keywords, run: {})
        }
        let match = try XCTUnwrap(PaletteSearch.filter(cmds, "pic-124").first)
        XCTAssertEqual(links.first { $0.id == match.id }?.target, .session(tree.id, .codex, session.id))
        XCTAssertTrue(try AgentRuntime(store: reopened).active().isEmpty)
    }

    func testWorkerBranchSearchAndCreditWaitAreDistinctFromApproval() throws {
        let fleet = FleetRunRecord(title: "Catalog", prompt: "Build search", projectId: "p", parentWorktreeId: "main")
        let worker = FleetWorkerRecord(runId: fleet.id, name: "Index", role: "database",
                                       runner: .codex, worktreeId: "w", branch: "feature/gallery")
        let bot = BotRecord(name: "Nightly", role: "Test", preamble: "Run tests")
        let wait = BotRunRecord(botId: bot.id, triggerReason: "cron", summary: "Index")
        let review = BotRunRecord(botId: bot.id, triggerReason: "webhook", summary: "Index")
        let links = TaskLink.index(trees: [], projects: [], sessions: [], active: [], runs: [fleet], workers: [worker],
                                   bots: [bot], jobs: [wait, review], background: [wait.id], waiting: [wait.id])
        let cmds = links.map { link in
            PaletteCommand(id: link.id, kind: .action, icon: link.icon, title: link.title, subtitle: link.detail,
                           keywords: link.keywords, run: {})
        }
        XCTAssertEqual(PaletteSearch.filter(cmds, "database gallery").map(\.id), ["fleet-\(fleet.id)"])
        XCTAssertEqual(PaletteSearch.filter(cmds, "nightly waitingCredit").map(\.id), ["bot-\(wait.id)"])
        XCTAssertEqual(PaletteSearch.filter(cmds, "awaitingApproval").map(\.id), ["bot-\(review.id)"])
        XCTAssertEqual(links.last?.target, .bot(review.id))
    }
}
