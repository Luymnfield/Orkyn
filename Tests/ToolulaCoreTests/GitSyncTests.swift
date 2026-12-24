import Foundation
import XCTest
@testable import ToolulaCore

/// Two clones of one bare repository: "project" is ours, "other" belongs to a colleague.
final class GitSyncTests: XCTestCase {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var repo: URL { dir.appendingPathComponent("project") }
    var other: URL { dir.appendingPathComponent("other") }
    var git: GitWorkbench { GitWorkbench(root: repo.path) }
    var manager: WorkspaceManager!
    var tree: WorktreeRecord!

    @discardableResult private func run(_ args: String..., at place: URL? = nil) throws -> String {
        try WorkspaceManager.runGit(args, cwd: (place ?? repo).path).trimmingCharacters(in: .newlines)
    }
    private func write(_ name: String, _ text: String, at place: URL? = nil) throws {
        try Data(text.utf8).write(to: (place ?? repo).appendingPathComponent(name))
    }
    private func read(_ name: String) throws -> String { try String(contentsOf: repo.appendingPathComponent(name)) }
    private func commit(_ name: String, _ text: String, at place: URL? = nil) throws {
        try write(name, text, at: place)
        try run("add", "--", name, at: place)
        try run("commit", "-qm", "Change " + name, at: place)
    }
    @discardableResult private func apply(_ action: GitAction) throws -> Bool {
        try manager.applyGit(action, treeID: tree.id, expected: git.snapshot())
    }
    private func refs() throws -> GitRefs { try git.refs(git.snapshot()) }
    private func fails(_ issue: GitIssue, line: UInt = #line, _ work: () throws -> Void) {
        XCTAssertThrowsError(try work(), line: line) { XCTAssertEqual($0.localizedDescription, issue.localizedDescription, line: line) }
    }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        let remote = dir.appendingPathComponent("remote.git").path
        try run("init", "--bare", "-q", "-b", "main", remote)
        try run("init", "-q", "-b", "main")
        try run("clone", "-q", remote, other.path)
        for place in [repo, other] {
            for (key, value) in [("user.name", "Test"), ("user.email", "test@example.org"), ("commit.gpgSign", "false"), ("core.hooksPath", "/dev/null")] {
                try run("config", key, value, at: place)
            }
        }
        try commit("a", "base\n")
        try run("remote", "add", "origin", remote)
        try run("push", "-q", "-u", "origin", "main")
        try run("pull", "-q", "origin", "main", at: other)
        let layout = CorePathLayout(root: dir.appendingPathComponent("home"))
        manager = WorkspaceManager(store: try ToolulaDatabase(layout: layout), layout: layout)
        let project = try manager.addProject(path: repo.path, kind: .git)
        tree = try XCTUnwrap(manager.store.listWorktrees(projectId: project.id).first)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: dir) }

    func testPullMovesForwardMergesOrRebases() throws {
        let own = try XCTUnwrap(refs().own)
        XCTAssertEqual(own.name, "origin/main")
        XCTAssertNil(try refs().base)
        XCTAssertFalse(try apply(.update(own, rebase: false)))

        try commit("b", "1\n", at: other)
        try run("push", "-q", "origin", "main", at: other)
        try write("a", "edited\n")
        XCTAssertTrue(try apply(.update(own, rebase: true)))
        XCTAssertEqual(try read("a"), "edited\n")
        XCTAssertEqual(try read("b"), "1\n")

        try commit("b", "2\n", at: other)
        try run("push", "-q", "origin", "main", at: other)
        try run("commit", "-qam", "Mine")
        try write("a", "again\n")
        fails(.uncommitted) { try apply(.update(own, rebase: true)) }
        XCTAssertEqual(try read("a"), "again\n")
        try run("checkout", "-q", "--", "a")
        try write("note", "untracked\n")
        let before = try git.snapshot()
        try apply(.update(own, rebase: false))
        XCTAssertEqual(try run("rev-parse", "HEAD^1"), before.head)
        try run("reset", "-q", "--hard", try XCTUnwrap(before.head))
        try apply(.update(own, rebase: true))
        XCTAssertEqual(try run("rev-parse", "HEAD^"), try run("rev-parse", "origin/main"))
        XCTAssertEqual(try read("note"), "untracked\n")

        try run("remote", "set-url", "origin", dir.appendingPathComponent("gone").path)
        fails(.fetchFailed) { try apply(.update(own, rebase: false)) }
    }

    func testRebaseConflictCanBeResolvedOrGivenUp() throws {
        try apply(.create("topic"))
        try commit("a", "mine\n")
        try commit("c", "second\n")
        let mine = try git.snapshot().head
        try commit("a", "theirs\n", at: other)
        try run("push", "-q", "origin", "main", at: other)
        let base = try XCTUnwrap(refs().base)
        XCTAssertEqual(base.name, "origin/main")

        fails(.conflicts) { try apply(.update(base, rebase: true)) }
        var now = try manager.gitSnapshot(tree)
        XCTAssertTrue(now.rebasing)
        XCTAssertEqual(now.branch, "topic")
        XCTAssertEqual(try manager.store.worktree(id: tree.id)?.branch, "topic")
        fails(.paused) { try apply(.commit("no")) }
        fails(.paused) { try apply(.switchTo("main")) }
        fails(.paused) { try apply(.push(try XCTUnwrap(refs().remotes.first))) }
        fails(.unresolved) { try apply(.proceed) }
        fails(.unresolved) { try apply(.stageAll) }
        try apply(.abort)
        XCTAssertEqual(try git.snapshot().head, mine)
        XCTAssertFalse(try git.snapshot().paused)

        fails(.conflicts) { try apply(.update(base, rebase: true)) }
        try write("a", "both\n")
        try apply(.resolve("a"))
        try apply(.proceed)
        now = try git.snapshot()
        XCTAssertFalse(now.paused)
        XCTAssertEqual(now.branch, "topic")
        XCTAssertTrue(now.changes.isEmpty)
        XCTAssertEqual(try read("a"), "both\n")
        XCTAssertEqual(try run("rev-list", "--count", "origin/main..HEAD"), "2")

        try run("reset", "-q", "--hard", try XCTUnwrap(mine))
        fails(.conflicts) { try apply(.update(base, rebase: false)) }
        XCTAssertTrue(try git.snapshot().merging)
        try write("a", "both\n")
        try apply(.resolve("a"))
        try apply(.commit(""))
        XCTAssertFalse(try run("log", "-1", "--format=%B").contains("#"))
        XCTAssertEqual(try run("rev-parse", "HEAD^2"), try run("rev-parse", "origin/main"))
    }

    /// In a linked worktree ".git" is a file and the state of a rebase is somewhere else.
    func testRebaseIsSeenInALinkedWorktree() throws {
        let linked = dir.appendingPathComponent("linked")
        try run("worktree", "add", "-q", "-b", "side", linked.path)
        try commit("a", "side\n", at: linked)
        try commit("a", "main\n")
        XCTAssertThrowsError(try run("rebase", "main", at: linked))
        let state = try GitWorkbench(root: linked.path).snapshot()
        XCTAssertTrue(state.rebasing)
        XCTAssertEqual(state.branch, "side")
        XCTAssertFalse(try git.snapshot().rebasing)
    }

    func testForcePushNeverLosesTheCommitOfAColleague() throws {
        try apply(.create("topic"))
        try commit("c", "1\n")
        let origin = try XCTUnwrap(refs().remotes.first)
        try apply(.push(origin))
        XCTAssertEqual(try git.snapshot().upstream, "origin/topic")
        XCTAssertFalse(try refs().amendable)
        fails(.published) { try apply(.amend("New title")) }

        try commit("b", "1\n", at: other)
        try run("push", "-q", "origin", "main", at: other)
        try run("fetch", "-q")
        XCTAssertTrue(try refs().rewritten.isEmpty)
        try apply(.update(try XCTUnwrap(refs().base), rebase: true))
        XCTAssertEqual(try refs().rewritten, ["origin"])
        fails(.pushFailed) { try apply(.push(origin)) }

        try run("fetch", "-q", at: other)
        try run("switch", "-q", "topic", at: other)
        try commit("d", "theirs\n", at: other)
        try run("push", "-q", "origin", "topic", at: other)
        fails(.pushFailed) { try apply(.push(origin, force: true)) }
        // Knowing about the commit is not the same as having it.
        try run("fetch", "-q")
        fails(.pushFailed) { try apply(.push(origin, force: true)) }
        XCTAssertEqual(try run("rev-parse", "origin/topic"), try run("rev-parse", "topic", at: other))

        try apply(.update(try XCTUnwrap(refs().own), rebase: true))
        XCTAssertEqual(try read("d"), "theirs\n")
        try apply(.push(origin, force: true))
        XCTAssertEqual(try run("ls-remote", "origin", "refs/heads/topic").prefix(40), try XCTUnwrap(git.snapshot().head).prefix(40))

        try apply(.switchTo("main"))
        fails(.protected) { try apply(.push(origin, force: true)) }
    }

    func testAmendAndStageAll() throws {
        try write("a", "x\n")
        try write("new", "y\n")
        try apply(.stageAll)
        XCTAssertEqual(try git.snapshot().staged.count, 2)
        try apply(.unstageAll)
        XCTAssertEqual(try git.snapshot().unstaged.count, 2)
        fails(.published) { try apply(.amend("Base")) }
        try apply(.stageAll)
        try apply(.commit("First"))
        try write("a", "z\n")
        try apply(.stage("a"))
        XCTAssertEqual(try refs().lastMessage, "First")
        try apply(.amend("Second"))
        XCTAssertEqual(try run("log", "--format=%s"), "Second\nChange a")
        XCTAssertTrue(try git.snapshot().changes.isEmpty)
        fails(.invalidMessage) { try apply(.amend("  ")) }
    }

    func testCommitEverythingAndCountWhatIsLeftToPush() throws {
        try apply(.create("topic"))
        XCTAssertEqual(try refs().ahead, 0)
        try write("a", "x\n")
        try write("new", "y\n")
        fails(.invalidMessage) { try apply(.commitAll(" ")) }
        try apply(.stage("a"))
        fails(.stale) { try apply(.commitAll("All")) }
        try apply(.unstage("a"))
        try apply(.commitAll("All"))
        XCTAssertTrue(try git.snapshot().changes.isEmpty)
        XCTAssertEqual(try refs().ahead, 1)
        try apply(.push(try XCTUnwrap(refs().remotes.first)))
        XCTAssertEqual(try refs().ahead, 0)
        try commit("b", "1\n", at: other)
        try run("push", "-q", "origin", "main", at: other)
        try apply(.switchTo("main"))
        try run("fetch", "-q")
        XCTAssertEqual(try refs().behind, 1)
        XCTAssertEqual(try refs().ahead, 0)
    }

    func testUnstageAllBeforeTheFirstCommit() throws {
        let fresh = dir.appendingPathComponent("fresh")
        try run("init", "-q", fresh.path)
        try write("a", "1\n", at: fresh)
        let git = GitWorkbench(root: fresh.path)
        try git.execute(.stageAll, expected: git.snapshot())
        XCTAssertEqual(try git.snapshot().staged.count, 1)
        try git.execute(.unstageAll, expected: git.snapshot())
        XCTAssertTrue(try XCTUnwrap(git.snapshot().changes.first).untracked)
        XCTAssertTrue(try git.refs(git.snapshot()).lastMessage.isEmpty)
    }

    func testDiscardKeepsACopyInTheTrash() throws {
        let trash = dir.appendingPathComponent("trash")
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        var git = self.git
        git.recycle = { try FileManager.default.moveItem(at: $0, to: trash.appendingPathComponent($0.lastPathComponent)) }
        try write("a", "staged\n")
        try run("add", "a")
        try write("a", "unsaved\n")
        try write("new", "untracked\n")
        try git.execute(.discard("a"), expected: git.snapshot())
        XCTAssertEqual(try read("a"), "staged\n")
        XCTAssertEqual(try String(contentsOf: trash.appendingPathComponent("a")), "unsaved\n")
        try git.execute(.discard("new"), expected: git.snapshot())
        XCTAssertEqual(try git.snapshot().changes.map(\.path), ["a"])
        XCTAssertEqual(try String(contentsOf: trash.appendingPathComponent("new")), "untracked\n")
        try FileManager.default.removeItem(at: repo.appendingPathComponent("a"))
        try git.execute(.discard("a"), expected: git.snapshot())
        XCTAssertEqual(try read("a"), "staged\n")
        XCTAssertThrowsError(try git.execute(.discard("a"), expected: git.snapshot()))
        XCTAssertThrowsError(try git.execute(.discard("../other/a"), expected: git.snapshot()))
        // An untracked repository inside this one shows up as a folder.
        try run("init", "-q", repo.appendingPathComponent("nested").path)
        try write("nested/file", "1\n")
        if let nested = try git.snapshot().changes.first(where: { $0.path.hasPrefix("nested") }) {
            XCTAssertThrowsError(try git.execute(.discard(nested.path), expected: git.snapshot()))
            XCTAssertEqual(try read("nested/file"), "1\n")
        }
    }

    /// The stand-in for Claude keeps what it was given and answers with a form.
    private func claude(_ answer: String) throws -> String {
        let binary = dir.appendingPathComponent("claude")
        try Data("""
        #!/bin/sh
        cat > '\(dir.path)/input'
        printf '%s' '\(answer)'
        """.utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        return binary.path
    }

    func testDraftsSeeOnlyTheRightChangesAndNoSecrets() throws {
        let binary = try claude(#"{"structured_output":{"title":"Add search\n","body":"Finds photos."}}"#)
        XCTAssertThrowsError(try GitDraft.commit(git.snapshot(), executable: binary))
        try write("search", "find me\n")
        try write(".env", "TOKEN=hunter2\n")
        try write("a", "edited\n")
        _ = try GitDraft.commit(git.snapshot(), executable: binary)
        let whole = try String(contentsOf: dir.appendingPathComponent("input"))
        XCTAssertTrue(whole.contains("find me") && whole.contains("+edited") && whole.contains(".env"))
        XCTAssertFalse(whole.contains("hunter2"))
        XCTAssertTrue(try git.snapshot().staged.isEmpty)
        try run("checkout", "-q", "--", "a")
        try run("add", "-A")
        try write("a", "not staged\n")
        XCTAssertEqual(try GitDraft.commit(git.snapshot(), executable: binary), "Add search\n\nFinds photos.")
        var input = try String(contentsOf: dir.appendingPathComponent("input"))
        XCTAssertTrue(input.contains("+find me") && input.contains(".env") && input.contains("Change a"))
        XCTAssertFalse(input.contains("hunter2") || input.contains("not staged"))

        try run("checkout", "-q", "-b", "topic")
        XCTAssertThrowsError(try GitDraft.pullRequest(git.snapshot(), base: "main", executable: binary))
        try run("commit", "-qm", "Search photos")
        let pull = try GitDraft.pullRequest(git.snapshot(), base: "main", executable: binary)
        XCTAssertEqual(pull.title, "Add search")
        input = try String(contentsOf: dir.appendingPathComponent("input"))
        XCTAssertTrue(input.contains("- Search photos") && input.contains("+find me"))
        XCTAssertFalse(input.contains("hunter2") || input.contains("not staged"))
        XCTAssertThrowsError(try GitDraft.pullRequest(git.snapshot(), base: "nowhere", executable: binary))

        let broken = try claude(#"{"structured_output":{"title":" ","body":""}}"#)
        XCTAssertThrowsError(try GitDraft.pullRequest(git.snapshot(), base: "main", executable: broken))
    }

    func testHistoryShowsWhatIsNotOnTheServer() throws {
        try run("switch", "-qc", "topic")
        try commit("b", "one\n")
        try run("switch", "-q", "main")
        try commit("c", "two\n")
        try run("merge", "-q", "--no-ff", "-m", "Merge topic", "topic")
        try run("tag", "v1")
        let all = try git.history(), lanes = GitLanes.of(all)
        XCTAssertEqual(all.first?.subject, "Merge topic")
        XCTAssertEqual(all.first?.names, ["v1"])
        XCTAssertEqual(all.map(\.unpushed), [true, true, true, false])
        XCTAssertEqual(all.last?.names, ["origin/main"])
        XCTAssertEqual(lanes[0], GitLanes(column: 0, above: [], below: [0, 1], passing: []))
        XCTAssertEqual(Set(lanes[1...2].map(\.column)), [0, 1])
        XCTAssertEqual(lanes[3].above, [0, 1], "both sides meet again: \(lanes)")
        XCTAssertEqual(try git.history(limit: 2).count, 2)
    }

    func testOneCommitAlone() throws {
        try commit("a", "changed\n")
        let id = try run("rev-parse", "HEAD"), first = try run("rev-parse", "HEAD^")
        try write("a", "later\n")
        try write("new", "x")
        let change = try XCTUnwrap(git.compare(.commit(id))), file = try XCTUnwrap(change.files.first)
        XCTAssertEqual(change.files.map(\.path), ["a"])
        XCTAssertEqual(change.name, "Change a")
        let patch = try git.patch(file, since: change.base, until: change.tip)
        XCTAssertEqual(patch.rows.filter { $0.kind == .added }.map(\.text), ["changed"])
        XCTAssertEqual(try git.versions("a", since: change.base, until: change.tip).new, Data("changed\n".utf8))
        // The very first commit has no parent.
        XCTAssertEqual(try git.compare(.commit(first))?.files.map(\.kind), [.added])
        XCTAssertThrowsError(try git.compare(.commit("--output=/tmp/x")))
    }

    func testWhoWroteALine() throws {
        try write("a", "base\n\tauthor nobody\n")
        let blame = try git.blame("a")
        XCTAssertEqual(blame.source(line: 1)?.author, "Test")
        XCTAssertEqual(blame.source(line: 1)?.subject, "Change a")
        XCTAssertEqual(blame.source(line: 2)?.uncommitted, true)
        XCTAssertNil(blame.source(line: 3))
        XCTAssertNil(blame.source(line: 0))
        XCTAssertThrowsError(try git.blame("missing"))
    }

    func testPutAsideAndBringBack() throws {
        try write("a", "mine\n")
        try write("new", "new\n")
        try apply(.stage("a"))
        try apply(.shelve("half done"))
        XCTAssertTrue(try git.snapshot().changes.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: repo.appendingPathComponent("new").path))
        let shelf = try XCTUnwrap(git.shelves().first)
        XCTAssertEqual([shelf.branch, shelf.title], ["main", "half done"])
        // Another one on top: the right one must come back and go.
        try write("a", "other\n")
        try apply(.shelve(""))
        try write("new", "in the way\n")
        fails(.shelfBlocked) { try apply(.unshelve(shelf)) }
        XCTAssertEqual(try read("a"), "base\n")
        try FileManager.default.removeItem(at: repo.appendingPathComponent("new"))
        try apply(.unshelve(shelf))
        XCTAssertEqual(try read("a") + read("new"), "mine\nnew\n")
        XCTAssertEqual(try git.snapshot().staged.map(\.path), ["a"])
        let rest = try git.shelves()
        XCTAssertEqual(rest.map { [$0.branch, $0.title] }, [["main", ""]])
        fails(.stale) { try apply(.unshelve(shelf)) }
        // A conflict keeps the shelf.
        try run("add", "--all")
        try run("commit", "-qm", "Mine")
        fails(.shelfConflicts) { try apply(.unshelve(rest[0])) }
        XCTAssertEqual(try git.snapshot().conflicts.map(\.path), ["a"])
        XCTAssertEqual(try git.shelves(), rest)
        try apply(.dropShelf(rest[0]))
        XCTAssertTrue(try git.shelves().isEmpty)
    }
}
