import XCTest
@testable import ToolulaCore

/// New workspaces from names, branches and pull requests, and tidying them up, with real repositories.
final class NewWorkspaceTests: XCTestCase {
    let layout = CorePathLayout(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    var store: ToolulaDatabase!
    var manager: WorkspaceManager!
    var project: ProjectRecord!
    var main: WorktreeRecord!
    var app: String { layout.root.appendingPathComponent("app").path }
    var other: String { layout.root.appendingPathComponent("other").path }

    override func setUpWithError() throws {
        store = try ToolulaDatabase(layout: layout)
        manager = WorkspaceManager(store: store, layout: layout)
        let root = layout.root.path
        try git(["init", "-q", "--bare", "-b", "main", root + "/origin.git"], root)
        try git(["clone", "-q", root + "/origin.git", app], root)
        try git(["checkout", "-q", "-b", "main"], app)
        try write(".gitignore", "node_modules/\n.env*\n!.env.example\nlocal.json\n")
        try write(".env", "KEY=1")
        try write(".env.example", "KEY=")
        try write("web/.env.local", "KEY=2")
        try write("web/index.html", "x")
        try write("node_modules/x/.env", "no")
        try write("local.json", "{}")
        try write(".worktreeinclude", "# local\nlocal.json\n../secret\nweb/index.html\n.git/config\n")
        try commit("init", app)
        try git(["push", "-q", "-u", "origin", "main"], app)
        try git(["remote", "set-head", "origin", "main"], app)
        try git(["clone", "-q", root + "/origin.git", other], root)
        project = try manager.addProject(path: app)
        main = try XCTUnwrap(store.listWorktrees(projectId: project.id).first)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: layout.root) }

    @discardableResult private func git(_ args: [String], _ path: String) throws -> String {
        try WorkspaceManager.runGit(["-c", "user.name=T", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false"] + args, cwd: path)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private func write(_ file: String, _ text: String, in root: String? = nil) throws {
        let url = URL(fileURLWithPath: (root ?? app) + "/" + file)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }
    private func read(_ file: String, in root: String) -> String? { try? String(contentsOfFile: root + "/" + file, encoding: .utf8) }
    private func commit(_ message: String, _ path: String) throws {
        try git(["add", "-A"], path)
        try git(["commit", "-qm", message], path)
    }

    func testReadsWhatWasTyped() throws {
        let branches = ["main", "origin/fix/import"], own = [try XCTUnwrap(GitHubRepository(remote: "https://github.com/demo/photos"))]
        func parse(_ text: String) throws -> WorkspaceSource? { try WorkspaceSource.parse(text, branches: branches, repositories: own) }
        XCTAssertNil(try parse("  "))
        XCTAssertEqual(try parse(" Skip duplicates "), .name("Skip duplicates"))
        XCTAssertEqual(try parse("main"), .branch("main"))
        XCTAssertEqual(try parse("#12"), .number(12))
        XCTAssertEqual(try parse("#0"), nil)
        XCTAssertEqual(try parse("12"), .name("12"))
        XCTAssertEqual(try parse("https://github.com/Demo/photos/pull/7/files"), .number(7))
        XCTAssertEqual(try parse("https://github.com/demo/photos/issues/8#issuecomment-1"), .number(8))
        XCTAssertEqual(try parse("https://github.com/demo/photos/tree/fix/import"), .branch("origin/fix/import"))
        XCTAssertThrowsError(try parse("https://github.com/demo/photos/tree/gone")) { XCTAssertEqual($0 as? WorkspaceIssue, .badStart) }
        XCTAssertThrowsError(try parse("https://github.com/someone/else/pull/7")) { XCTAssertEqual($0 as? WorkspaceIssue, .otherRepository) }
    }

    func testNewBranchStartsAtTheLatestStateAndGetsTheLocalSettings() throws {
        let files = try GitWorkbench(root: app).settingsFiles()
        XCTAssertEqual(files, [".env", "local.json", "web/.env.local"])
        try write("new.txt", "new", in: other)
        try commit("later", other)
        try git(["push", "-q"], other)
        let made = try manager.open(WorkspaceRequest(name: "Skip duplicates", start: .from("origin/main"), copies: files + ["../other/new.txt", "gone"]), project: project, parent: main)
        XCTAssertFalse(made.offline)
        XCTAssertEqual(made.copied, files)
        XCTAssertEqual(made.missed, ["../other/new.txt"])
        XCTAssertEqual(made.tree.branch, "skip-duplicates")
        XCTAssertEqual(made.tree.parentWorktreeId, main.id)
        XCTAssertEqual(read("new.txt", in: made.tree.path), "new")
        XCTAssertEqual(read("web/.env.local", in: made.tree.path), "KEY=2")
        XCTAssertNil(read("node_modules/x/.env", in: made.tree.path))
        XCTAssertTrue(try GitWorkbench(root: made.tree.path).snapshot().changes.isEmpty)

        try git(["remote", "set-url", "origin", "/nowhere"], app)
        XCTAssertTrue(try manager.open(WorkspaceRequest(name: "offline", start: .from("origin/main")), project: project).offline)
        XCTAssertThrowsError(try manager.open(WorkspaceRequest(name: "x", start: .from("--force")), project: project)) { XCTAssertEqual($0 as? WorkspaceIssue, .badStart) }
    }

    func testCopyKeepsFilesAndStaysInside() throws {
        let target = layout.root.appendingPathComponent("target").path
        try write(".env", "mine", in: target)
        XCTAssertFalse(try WorkspaceManager.copy(".env", from: app, to: target))
        XCTAssertEqual(read(".env", in: target), "mine")
        try FileManager.default.createSymbolicLink(atPath: target + "/web", withDestinationPath: other)
        XCTAssertThrowsError(try WorkspaceManager.copy("web/.env.local", from: app, to: target))
        XCTAssertNil(read(".env.local", in: other))
        XCTAssertThrowsError(try WorkspaceManager.copy(".GIT/config", from: app, to: target))
    }

    func testGoesOnWithABranchOfTheRemote() throws {
        try git(["checkout", "-q", "-b", "fix/import"], other)
        try write("fix.txt", "1", in: other)
        try commit("fix", other)
        try git(["push", "-q", "-u", "origin", "fix/import"], other)
        try git(["fetch", "-q"], app)
        XCTAssertEqual(try GitWorkbench(root: app).startingBranches(), ["main", "origin/fix/import"])
        try write("fix.txt", "2", in: other)
        try commit("more", other)
        try git(["push", "-q"], other)
        let made = try manager.open(WorkspaceRequest(name: "Import", start: .branch("origin/fix/import")), project: project)
        XCTAssertEqual(made.tree.branch, "fix/import")
        XCTAssertEqual(read("fix.txt", in: made.tree.path), "2")
        XCTAssertEqual(try git(["rev-parse", "--abbrev-ref", "@{u}"], made.tree.path), "origin/fix/import")
        for branch in ["fix/import", "origin/fix/import", "main"] {
            XCTAssertThrowsError(try manager.open(WorkspaceRequest(name: "Again", start: .branch(branch)), project: project)) { XCTAssertEqual($0 as? WorkspaceIssue, .opened) }
        }
    }

    func testAStrangersPullRequestGetsNoSettings() throws {
        try write("evil.txt", "1", in: other)
        try commit("theirs", other)
        try git(["push", "-q", "origin", "HEAD:refs/pull/7/head"], other)
        let repository = try XCTUnwrap(GitHubRepository(remote: "https://github.com/demo/photos"))
        func item(_ label: String) throws -> GitHubItem {
            let json = #"{"id":1,"number":7,"title":"Fix import","updatedAt":"","head":{"ref":"patch","sha":"a","label":"\#(label)"}}"#
            return try JSONDecoder().decode(GitHubItem.self, from: Data(json.utf8))
        }
        XCTAssertEqual(try item("Demo:patch").start(in: repository, remote: "origin", base: "main"), .branch("origin/patch"))
        let start = try item("stranger:patch").start(in: repository, remote: "origin", base: "main")
        XCTAssertEqual(start, .fork(7, remote: "origin"))
        let request = WorkspaceRequest(name: try item("x:y").workspaceName, start: start, link: LinkedReference(kind: "pull", identifier: "#7", url: "https://github.com/demo/photos/pull/7"), copies: [".env"])
        XCTAssertFalse(request.trusted)
        let made = try manager.open(request, project: project)
        XCTAssertEqual(made.tree.branch, "7-fix-import")
        XCTAssertEqual(read("evil.txt", in: made.tree.path), "1")
        XCTAssertNil(read(".env", in: made.tree.path))
        XCTAssertEqual(try store.worktree(id: made.tree.id)?.linkedRefs.first?.identifier, "#7")
    }

    func testOnlyFinishedWorkspacesAreOffered() throws {
        let tree = try manager.open(WorkspaceRequest(name: "work", start: .from("main"), copies: [".env"]), project: project).tree
        XCTAssertEqual(try manager.finished(tree)?.reason, .untouched)
        XCTAssertNil(try manager.finished(main))
        try write("a.txt", "1", in: tree.path)
        XCTAssertNil(try manager.finished(tree), "a new file")
        try commit("a", tree.path)
        XCTAssertNil(try manager.finished(tree), "not merged")

        let head = try git(["rev-parse", "HEAD"], tree.path)
        var pull = PullRequestStatus(number: 9, title: "", url: URL(string: "https://github.com/demo/photos/pull/9")!, branch: "work", state: .merged, conflicting: false, head: head)
        XCTAssertEqual(try manager.finished(tree, pulls: [pull])?.reason, .merged(pull: 9))
        pull.head = "older"
        XCTAssertNil(try manager.finished(tree, pulls: [pull]), "a commit after the merge")

        try git(["merge", "-q", "work"], app)
        try git(["push", "-q"], app)
        let item = try XCTUnwrap(manager.finished(tree))
        XCTAssertEqual(item.reason, .merged(pull: nil))
        XCTAssertFalse(try manager.quiet(item))
        XCTAssertTrue(try manager.quiet(item, now: Date().addingTimeInterval(90_000)))
        try write(".env", "changed here", in: tree.path)
        XCTAssertNil(try manager.finished(tree), "settings that exist nowhere else")
        XCTAssertThrowsError(try manager.tidy(item)) { XCTAssertEqual($0 as? WorkspaceIssue, .changed) }
        try write(".env", "KEY=1", in: tree.path)
        XCTAssertEqual(try manager.finishedWorkspaces(project.id).map(\.id), [tree.id])
        XCTAssertTrue(try manager.finishedWorkspaces(project.id, keep: [tree.id]).isEmpty)
    }

    func testEveryOtherWorkspaceSaysWhyItStays() throws {
        func make(_ name: String, parent: WorktreeRecord? = nil) throws -> WorktreeRecord {
            try manager.open(WorkspaceRequest(name: name, start: .from("main"), copies: [".env"]), project: project, parent: parent).tree
        }
        let fresh = try make("fresh"), dirty = try make("dirty"), ahead = try make("ahead"), settings = try make("settings")
        let parent = try make("parent"), child = try make("child", parent: parent), shown = try make("shown")
        try write("a.txt", "1", in: dirty.path)
        try write("a.txt", "1", in: ahead.path)
        try commit("a", ahead.path)
        try write(".env", "mine", in: settings.path)
        let kept = try manager.keptWorkspaces(project.id, keep: [shown.id])
        let reasons = Dictionary(uniqueKeysWithValues: kept.map { ($0.tree.id, $0.reason) })
        XCTAssertEqual(reasons, [dirty.id: .unsaved, ahead.id: .unmerged, settings.id: .settings(".env"), parent.id: .children, shown.id: .open])
        XCTAssertEqual(Set(try manager.finishedWorkspaces(project.id, keep: [shown.id]).map(\.id)), [fresh.id, child.id])
    }

    func testUntouchedWorkspacesGoOnlyWithTheirRuleAndAfterAWeek() throws {
        let tree = try manager.open(WorkspaceRequest(name: "idle", start: .from("main")), project: project).tree
        let item = try XCTUnwrap(manager.finished(tree)), day = 86_400.0
        let both = CleanupRules(merged: true, untouched: true)
        XCTAssertFalse(try manager.quiet(item, now: Date().addingTimeInterval(30 * day)))
        XCTAssertFalse(try manager.quiet(item, rules: both, now: Date().addingTimeInterval(6 * day)))
        XCTAssertTrue(try manager.quiet(item, rules: both, now: Date().addingTimeInterval(8 * day)))
        XCTAssertFalse(try manager.quiet(item, rules: CleanupRules(merged: true, untouched: false), now: Date().addingTimeInterval(8 * day)))
    }

    func testTidyingKeepsConversations() throws {
        let tree = try manager.open(WorkspaceRequest(name: "work", start: .from("main")), project: project).tree
        var session = AgentSession(worktreeId: tree.id, provider: .claude)
        session.entries = [AgentEntry(.user, "Skip duplicates")]
        try store.saveAgentSession(session)
        try store.db.run("INSERT INTO agent_turns(session_id,turn_id,owner_pid) VALUES(?,'t',?)", [.text(session.id.uuidString), .int(Int64(getpid()))])
        XCTAssertNil(try manager.finished(tree), "an agent works in it")
        XCTAssertThrowsError(try manager.close(tree)) { XCTAssertEqual($0 as? WorkspaceIssue, .running) }
        try store.db.run("DELETE FROM agent_turns")
        try manager.tidy(try XCTUnwrap(manager.finished(tree)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: tree.path))
        XCTAssertNil(try store.worktree(id: tree.id))
        XCTAssertFalse(WorkspaceManager.gitBranchExists("work", repoPath: app))
        let kept = try XCTUnwrap(store.agentSession(id: session.id, worktreeId: main.id))
        XCTAssertEqual(kept.entries.first?.text, "Skip duplicates")
        XCTAssertEqual(kept.entries.count, 2)
        XCTAssertTrue(try store.occupiedCheckouts().isEmpty)
    }

    func testRemovingByHandLosesNothing() throws {
        let tree = try manager.open(WorkspaceRequest(name: "work", start: .from("main")), project: project).tree
        let child = try manager.open(WorkspaceRequest(name: "child", start: .from("work")), project: project, parent: tree).tree
        XCTAssertThrowsError(try manager.close(tree)) { XCTAssertEqual($0 as? WorkspaceIssue, .children) }
        try manager.close(child)
        try write("a.txt", "1", in: tree.path)
        XCTAssertThrowsError(try manager.close(tree)) { XCTAssertEqual($0 as? WorkspaceIssue, .unsaved) }
        try commit("a", tree.path)
        try manager.close(tree)
        XCTAssertTrue(WorkspaceManager.gitBranchExists("work", repoPath: app), "unmerged commits stay on their branch")
        XCTAssertThrowsError(try manager.close(main))
    }

    func testSetupIsKeptPerProject() throws {
        XCTAssertEqual(try store.workspaceSetup(project.id), WorkspaceSetup())
        var setup = WorkspaceSetup()
        setup.script = "npm ci"; setup.runs = true; setup.copies = false
        try store.save(setup, project: project.id)
        XCTAssertEqual(try store.workspaceSetup(project.id), setup)
        XCTAssertEqual(GitWorkbench(root: app).suggestedScript(), "")
        try write("package.json", "{}")
        XCTAssertEqual(GitWorkbench(root: app).suggestedScript(), "npm install")
        try write("pnpm-lock.yaml", "")
        XCTAssertEqual(GitWorkbench(root: app).suggestedScript(), "pnpm install")
    }
}
