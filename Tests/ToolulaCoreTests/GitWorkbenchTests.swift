import Foundation
import XCTest
@testable import ToolulaCore

final class GitWorkbenchTests: XCTestCase {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var repo: URL { dir.appendingPathComponent("project") }
    var git: GitWorkbench { GitWorkbench(root: repo.path) }
    var manager: WorkspaceManager!
    var tree: WorktreeRecord!

    @discardableResult private func run(_ args: String...) throws -> String {
        try WorkspaceManager.runGit(args, cwd: repo.path).trimmingCharacters(in: .newlines)
    }
    private func write(_ name: String, _ text: String) throws {
        try Data(text.utf8).write(to: repo.appendingPathComponent(name))
    }
    private func apply(_ action: GitAction) throws {
        try manager.applyGit(action, treeID: tree.id, expected: git.snapshot())
    }
    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try run("init","-q","-b","main")
        try run("config","user.name","Test")
        try run("config","user.email","test@example.org")
        try run("config","commit.gpgSign","false")
        try run("config","core.hooksPath","/dev/null")
        let layout = CorePathLayout(root: dir.appendingPathComponent("home"))
        manager = WorkspaceManager(store: try ToolulaDatabase(layout: layout), layout: layout)
        let project = try manager.addProject(path: repo.path, kind: .git)
        tree = try XCTUnwrap(manager.store.listWorktrees(projectId: project.id).first)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: dir) }

    func testLiteralPathsInitialCommitPartialStageRenameAndStaleIndex() throws {
        let file = "  目录\n[1]*.txt"
        try write(file, "first\n")
        try write("other", "two\n")
        try write(":*", "real\n")
        try apply(.stage(":*"))
        XCTAssertEqual(try git.snapshot().staged.map(\.path), [":*"])
        try apply(.unstage(":*"))
        XCTAssertEqual(try git.patch(path: file, staged: false).rows.last?.new, 1)
        try apply(.stage(file))
        let first = try git.snapshot()
        XCTAssertNil(first.head)
        try write(file, "second\n")
        XCTAssertEqual(try git.snapshot().staged.first?.path, file)
        XCTAssertEqual(try git.patch(path: file, staged: true).rows.last?.text, "first")
        XCTAssertEqual(try git.patch(path: file, staged: false).rows.last?.text, "second")
        try apply(.commit("Initial"))
        XCTAssertEqual(try run("show", "HEAD:" + file), "first")
        XCTAssertTrue(try git.snapshot().staged.isEmpty)
        try apply(.stage(file))
        let before = try git.snapshot()
        try write(file, "third\n")
        try apply(.stage(file))
        XCTAssertThrowsError(try manager.applyGit(.commit("stale"), treeID: tree.id, expected: before))
        try apply(.unstage(file))
        XCTAssertEqual(try String(contentsOf: repo.appendingPathComponent(file)), "third\n")
        try write(file, "first\n")
        try run("mv", file, "new name")
        let rename = try XCTUnwrap(git.snapshot().staged.first)
        XCTAssertEqual(rename.original, file)
        try apply(.unstage(rename.path))
        XCTAssertTrue(try git.snapshot().staged.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: repo.appendingPathComponent("new name").path))
        XCTAssertThrowsError(try apply(.stage("../outside")))
    }

    func testBranchSwitchAndNonForcedPushToLocalBareRemote() throws {
        try write("a","one")
        try apply(.stage("a"))
        try apply(.commit("first"))
        XCTAssertThrowsError(try apply(.create("-q")))
        XCTAssertThrowsError(try apply(.create("bad..branch")))
        try apply(.create("feature/demo"))
        XCTAssertEqual(try manager.store.worktree(id: tree.id)?.branch, "feature/demo")
        try write("a","two")
        XCTAssertThrowsError(try apply(.switchTo("main")))
        try apply(.stage("a"))
        try apply(.commit("second"))
        let remote = dir.appendingPathComponent("remote.git").path
        try run("init","--bare","-q",remote)
        try run("remote","add","origin",remote)
        let target = try XCTUnwrap(git.remotes().first)
        try apply(.push(target))
        XCTAssertEqual(try run("--git-dir",remote,"rev-parse","refs/heads/feature/demo"), try git.snapshot().head)
        try apply(.switchTo("main"))
        XCTAssertEqual(try manager.store.worktree(id: tree.id)?.branch, "main")
        try run("push","origin","feature/demo:refs/heads/main")
        XCTAssertThrowsError(try apply(.push(target)))
        try run("remote","set-url","origin",dir.appendingPathComponent("elsewhere").path)
        XCTAssertThrowsError(try apply(.push(target))) { XCTAssertTrue($0 is GitIssue) }
    }

    func testConflictsRequireResolutionAndAgentOwnershipBlocksWrites() throws {
        try write("a","base\n")
        try apply(.stage("a"))
        try apply(.commit("base"))
        try apply(.create("topic"))
        try write("a","incoming\n")
        try apply(.stage("a"))
        try apply(.commit("topic"))
        try apply(.switchTo("main"))
        try write("a","local\n")
        try apply(.stage("a"))
        try apply(.commit("local"))
        XCTAssertThrowsError(try run("merge","topic"))
        XCTAssertEqual(try git.snapshot().conflicts.first?.path, "a")
        XCTAssertTrue(try git.patch(path: "a", staged: false).rows.contains { $0.text.hasPrefix("<<<<<<<") })
        XCTAssertThrowsError(try apply(.resolve("a")))
        XCTAssertThrowsError(try apply(.stage("a")))
        try write("a","local\n")
        try apply(.resolve("a"))
        XCTAssertTrue(try git.snapshot().merging)
        XCTAssertTrue(try git.snapshot().staged.isEmpty)
        try apply(.commit("resolve"))
        XCTAssertFalse(try git.snapshot().merging)
        XCTAssertEqual(try run("rev-parse","HEAD^2"), try run("rev-parse","topic"))
        XCTAssertTrue(try git.snapshot().changes.isEmpty)
        let runtime = AgentRuntime(store: manager.store)
        let session = AgentSession(worktreeId: tree.id, provider: .codex)
        _ = try runtime.submit(session, prompt: "work", launch: {})
        XCTAssertThrowsError(try apply(.create("busy")))
        try runtime.cancel(session.id)
        try apply(.create("free"))
    }

    func testMultipleHunksAndRemovedLineReview() throws {
        let diff = """
        --- a/a
        +++ b/a
        @@ -4,2 +4,3 @@ name
        -old
        +++value
         context
        +new
        @@ -91 +92,0 @@
        -last
        \\ No newline at end of file
        """
        let patch = try GitPatch(path: "a", staged: true, diff: diff)
        XCTAssertEqual(patch.rows.compactMap(\.old), [4,5,91])
        XCTAssertEqual(patch.rows.compactMap(\.new), [4,5,6])
        XCTAssertNil(patch.annotation(row: 0, note: "test"))
        XCTAssertTrue(try XCTUnwrap(patch.annotation(row: 6, note: "restore")).contains("a#L91 · HEAD"))
        XCTAssertTrue(try XCTUnwrap(patch.annotation(row: 2, note: "change")).contains("a#L4 · index"))
        XCTAssertThrowsError(try GitPatch(path: "a", staged: false, diff: "@@ -1 +1 @@\n+x"))
        try write("binary","a\0b")
        XCTAssertTrue(try git.patch(path: "binary", staged: false).binary)
        XCTAssertTrue(try git.patch(path: "binary", staged: true).rows.isEmpty)
    }
}
