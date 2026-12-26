import Foundation
import XCTest
@testable import ToolulaCore

final class GitHubRepairTests: XCTestCase {
    private let dir = FileManager.default.temporaryDirectory.appendingPathComponent("orkyn-repair-\(UUID())")
    private var repo: URL { dir.appendingPathComponent("repo") }
    private var layout: CorePathLayout!
    private var store: ToolulaDatabase!
    private var manager: WorkspaceManager!
    private var tree: WorktreeRecord!
    private var sha1 = ""
    private var sha2 = ""
    private var ghPath = ""

    @discardableResult private func git(_ args: String...) throws -> String {
        try WorkspaceManager.runGit(args, cwd: repo.path).trimmingCharacters(in: .newlines)
    }

    private func write(_ name: String, _ content: String, executable: Bool = false) throws {
        let url = dir.appendingPathComponent(name)
        try Data(content.utf8).write(to: url)
        if executable {
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        }
    }

    private func snapshot(state: String = "OPEN", sha: String, checks: String = "FAILURE", merge: String = "MERGEABLE") -> PullRequestWatch {
        PullRequestWatch(state: state, isDraft: false, headRefOid: sha, mergeable: merge,
                         reviewDecision: "REVIEW_REQUIRED", checks: checks, comment: nil, review: nil, threads: 0)
    }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try git("init", "-q", "-b", "feature/fix")
        try git("config", "user.name", "Test")
        try git("config", "user.email", "test@example.org")
        try git("config", "commit.gpgSign", "false")
        try git("config", "core.hooksPath", "/dev/null")
        try git("commit", "--allow-empty", "-m", "first")
        sha1 = try git("rev-parse", "HEAD")
        try git("commit", "--allow-empty", "-m", "second")
        sha2 = try git("rev-parse", "HEAD")
        try git("checkout", "-q", sha1)
        try git("remote", "add", "origin", "git@github.com:demo/photos.git")

        layout = CorePathLayout(root: dir.appendingPathComponent("home"))
        store = try ToolulaDatabase(layout: layout)
        manager = WorkspaceManager(store: store, layout: layout)
        let project = try manager.addProject(path: repo.path, kind: .git)
        tree = try XCTUnwrap(store.listWorktrees(projectId: project.id).first)

        try write("state", "OPEN")
        try write("sha", sha1)
        try write("checks", "FAILURE")
        ghPath = dir.appendingPathComponent("gh").path
        try write("gh", #"""
        #!/bin/sh
        set -eu
        cd "$(dirname "$0")"
        [ "$1" = api ] && [ "$2" = --hostname ] && [ "$3" = github.com ] || exit 1
        state=$(cat state)
        sha=$(cat sha)
        checks=$(cat checks)
        merged="false"
        if [ "$state" = "MERGED" ]; then merged="true"; state="closed"; fi
        if [ "$state" = "CLOSED" ]; then state="closed"; fi
        if [ "$state" = "OPEN" ]; then state="open"; fi
        pr="{\"id\":9,\"number\":42,\"state\":\"$state\",\"merged\":$merged,\"draft\":false,\"head\":{\"ref\":\"feature/fix\",\"sha\":\"$sha\"},\"base\":{\"ref\":\"main\",\"sha\":\"$sha\"},\"updated_at\":\"t1\",\"title\":\"Fix import\"}"
        case "$8" in
          graphql)
            cat > last_graphql
            gstate=$(cat state)
            echo "{\"data\":{\"repository\":{\"pullRequest\":{\"state\":\"$gstate\",\"isDraft\":false,\"headRefOid\":\"$sha\",\"mergeable\":\"MERGEABLE\",\"reviewDecision\":\"REVIEW_REQUIRED\",\"comments\":{\"nodes\":[]},\"reviews\":{\"nodes\":[]},\"reviewThreads\":{\"totalCount\":0},\"commits\":{\"nodes\":[{\"commit\":{\"statusCheckRollup\":{\"state\":\"$checks\"}}}]}}}}}" ;;
          repos/demo/photos/issues/42) echo '{"id":9,"number":42,"pull_request":{}}' ;;
          repos/demo/photos/pulls/42) echo "$pr" ;;
          repos/demo/photos/issues/42/comments\?*) echo '[]' ;;
          repos/demo/photos/pulls/42/files\?*) echo '[{"filename":"A.swift","status":"modified","additions":1,"deletions":0}]' ;;
          repos/demo/photos/pulls/42/reviews\?*) echo '[]' ;;
          repos/demo/photos/pulls/42/comments\?*) echo '[]' ;;
          repos/demo/photos/commits/*/check-runs\?*) echo '{"check_runs":[{"id":77,"name":"Unit tests","status":"completed","conclusion":"failure","steps":[{"name":"testImport","conclusion":"failure"}]}]}' ;;
          repos/demo/photos/actions/jobs/77/logs) printf '2026-12-26T10:00:00Z error: missing photo\n' ;;
          *) exit 5 ;;
        esac
        """#, executable: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    func testSchemaUpgradeFrom31CreatesWatchAndRepairTables() throws {
        try store.db.exec("DROP TABLE github_repairs; DROP TABLE github_watches;")
        try store.db.setUserVersion(31)
        let existing = BotRecord(name: "Keep", role: "Test", preamble: "ok")
        try store.upsertBot(existing)
        let upgraded = try ToolulaDatabase(layout: layout)
        XCTAssertEqual(try upgraded.db.userVersion, 36)
        XCTAssertEqual(try upgraded.getBot(selector: existing.id)?.preamble, "ok")
        XCTAssertTrue(try upgraded.githubWatches().isEmpty)
        XCTAssertTrue(try upgraded.githubRepairs().isEmpty)
    }

    func testFailureCreatesSinglePendingCardWithoutWorktreeAndDeduplicatesAfterDismiss() throws {
        try store.saveGitHubWatch(GitHubWatch(repo: "demo/photos", number: 42, worktreeId: tree.id, autoFix: true, provider: .codex))
        let first = try store.recordPullRequestWatchUpdate(
            repo: "Demo/Photos", number: 42, fresh: snapshot(sha: sha1),
            title: "Fix import", failedChecks: ["Unit tests: testImport"]
        )
        let created = try XCTUnwrap(first.repair)
        XCTAssertEqual(created.status, .pending)
        XCTAssertEqual(created.headSHA, sha1)
        XCTAssertEqual(created.provider, .codex)
        XCTAssertEqual(created.failedChecks, ["Unit tests: testImport"])
        // No isolated worktree exists until approval.
        XCTAssertEqual(try store.listWorktrees().count, 1)

        // Repeated failures on the same commit must not create duplicates.
        let duplicate = try store.recordPullRequestWatchUpdate(
            repo: "demo/photos", number: 42, fresh: snapshot(sha: sha1),
            title: "Fix import", failedChecks: ["Unit tests: testImport"]
        )
        XCTAssertNil(duplicate.repair)
        XCTAssertEqual(try store.githubRepairs().count, 1)

        // Dismissing keeps the deduplication record for this SHA.
        try store.dismissGitHubRepair(id: created.id)
        let afterDismiss = try store.recordPullRequestWatchUpdate(
            repo: "demo/photos", number: 42, fresh: snapshot(sha: sha1),
            title: "Fix import", failedChecks: ["Unit tests: testImport"]
        )
        XCTAssertNil(afterDismiss.repair)
        XCTAssertEqual(try store.githubRepairs(statuses: [.pending]).count, 0)
    }

    func testNewCommitCloseMergeAndRevocationStopPendingRepair() async throws {
        try store.saveGitHubWatch(GitHubWatch(repo: "demo/photos", number: 42, worktreeId: tree.id, autoFix: true, provider: .claude))
        let r1 = try XCTUnwrap(try store.recordPullRequestWatchUpdate(repo: "demo/photos", number: 42, fresh: snapshot(sha: sha1)).repair)

        // New commit supersedes r1 and creates r2.
        let r2 = try XCTUnwrap(try store.recordPullRequestWatchUpdate(repo: "demo/photos", number: 42, fresh: snapshot(sha: sha2)).repair)
        XCTAssertEqual(try store.githubRepair(id: r1.id)?.status, .superseded)
        XCTAssertEqual(r2.headSHA, sha2)

        // Closing supersedes r2.
        _ = try store.recordPullRequestWatchUpdate(repo: "demo/photos", number: 42, fresh: snapshot(state: "CLOSED", sha: sha2))
        XCTAssertEqual(try store.githubRepair(id: r2.id)?.status, .superseded)

        // Revoking auto-fix dismisses pending repair and blocks approval without creating worktrees.
        let sha3 = String(repeating: "c", count: 40)
        let r3 = try XCTUnwrap(try store.recordPullRequestWatchUpdate(repo: "demo/photos", number: 42, fresh: snapshot(sha: sha3)).repair)
        try store.saveGitHubWatch(GitHubWatch(repo: "demo/photos", number: 42, worktreeId: tree.id, autoFix: false, provider: .claude))
        XCTAssertEqual(try store.githubRepair(id: r3.id)?.status, .dismissed)

        // Stale remote commit blocks approval even if watch is still enabled.
        let sha4 = String(repeating: "d", count: 40)
        try store.saveGitHubWatch(GitHubWatch(repo: "demo/photos", number: 42, worktreeId: tree.id, autoFix: true, provider: .claude))
        let r4 = try XCTUnwrap(try store.recordPullRequestWatchUpdate(repo: "demo/photos", number: 42, fresh: snapshot(sha: sha4)).repair)
        try write("sha", sha1)
        do {
            _ = try await store.approveGitHubRepair(id: r4.id, manager: manager, gh: ghPath, launch: {})
            XCTFail("Expected stale commit refusal")
        } catch let error as GitHubRepairError {
            XCTAssertEqual(error, .newCommit)
        }
        XCTAssertEqual(try store.githubRepair(id: r4.id)?.status, .superseded)
        XCTAssertEqual(try store.listWorktrees().count, 1)

        // Merged PR blocks approval without creating worktrees.
        let sha5 = String(repeating: "e", count: 40)
        try write("sha", sha5)
        try write("state", "MERGED")
        let r5 = try XCTUnwrap(try store.recordPullRequestWatchUpdate(repo: "demo/photos", number: 42, fresh: snapshot(sha: sha5)).repair)
        do {
            _ = try await store.approveGitHubRepair(id: r5.id, manager: manager, gh: ghPath, launch: {})
            XCTFail("Expected merged refusal")
        } catch let error as GitHubRepairError {
            XCTAssertEqual(error, .finished(merged: true))
        }
        XCTAssertEqual(try store.githubRepair(id: r5.id)?.status, .superseded)
        XCTAssertEqual(try store.listWorktrees().count, 1)
    }

    func testLocalCheckoutMismatchKeepsProposalPendingWithoutWorktree() async throws {
        try store.saveGitHubWatch(GitHubWatch(repo: "demo/photos", number: 42, worktreeId: tree.id, autoFix: true, provider: .claude))
        try write("sha", sha2)
        let repair = try XCTUnwrap(try store.recordPullRequestWatchUpdate(repo: "demo/photos", number: 42, fresh: snapshot(sha: sha2)).repair)
        do {
            _ = try await store.approveGitHubRepair(id: repair.id, manager: manager, gh: ghPath, launch: {})
            XCTFail("Expected checkout mismatch")
        } catch let error as GitHubRepairError {
            XCTAssertEqual(error, .checkoutMismatch(expected: sha2, actual: sha1))
        }
        let reloaded = try XCTUnwrap(store.githubRepair(id: repair.id))
        XCTAssertEqual(reloaded.status, .pending)
        XCTAssertNotNil(reloaded.error)
        XCTAssertEqual(try store.listWorktrees().count, 1)
    }

    func testPollApproveExecuteAndTrackCompletionInIsolatedWorktree() async throws {
        try store.saveGitHubWatch(GitHubWatch(repo: "demo/photos", number: 42, worktreeId: tree.id, autoFix: true, provider: .claude))
        let polls = await store.pollGitHubWatches(gh: ghPath)
        XCTAssertEqual(polls.count, 1)
        XCTAssertNil(polls[0].error)
        let repair = try XCTUnwrap(polls[0].repair)
        XCTAssertEqual(repair.title, "Fix import")
        XCTAssertEqual(repair.failedChecks, ["Unit tests: testImport"])
        XCTAssertEqual(try store.listWorktrees().count, 1)

        // Second poll sees the same SHA and produces no duplicate.
        let secondPoll = await store.pollGitHubWatches(gh: ghPath)
        XCTAssertNil(secondPoll[0].repair)

        // Approve creates child worktree pinned to sha1 and queues without a second approval prompt.
        let session = try await store.approveGitHubRepair(id: repair.id, manager: manager, gh: ghPath, launch: {})
        let child = try XCTUnwrap(store.worktree(id: session.worktreeId))
        XCTAssertNotEqual(child.id, tree.id)
        XCTAssertEqual(try manager.gitSnapshot(child).head, sha1)

        let approved = try XCTUnwrap(store.githubRepair(id: repair.id))
        XCTAssertEqual(approved.status, .approved)
        XCTAssertEqual(approved.childWorktreeId, child.id)
        XCTAssertEqual(approved.sessionId, session.id)
        XCTAssertEqual(try store.githubRepairProgress(for: approved), .queued)

        // Second approval attempt is rejected cleanly.
        do {
            _ = try await store.approveGitHubRepair(id: repair.id, manager: manager, gh: ghPath, launch: {})
            XCTFail("Expected already-approved refusal")
        } catch let error as GitHubRepairError {
            XCTAssertEqual(error, .notPending)
        }
        XCTAssertEqual(try store.listWorktrees().count, 2)

        // Run fake CLI and verify result tracking + main checkout stays clean.
        try write("cli", """
        #!/bin/sh
        read -r line
        echo "fixed" > fixed.txt
        echo '{"type":"system","subtype":"init","session_id":"\(UUID())"}'
        echo '{"type":"result","is_error":false,"result":"Fixed import and tests pass."}'
        """, executable: true)
        try await AgentRuntime(store: store).drain(executable: dir.appendingPathComponent("cli").path)
        XCTAssertEqual(try store.githubRepairProgress(for: approved), .completed(summary: "Fixed import and tests pass."))
        XCTAssertEqual(try String(contentsOfFile: child.path + "/fixed.txt"), "fixed\n")
        XCTAssertTrue(try manager.gitSnapshot(tree).changes.isEmpty)
    }

    func testStalePreparingRecoversAndMidFlightRevocationCleansWorktree() async throws {
        try store.saveGitHubWatch(GitHubWatch(repo: "demo/photos", number: 42, worktreeId: tree.id, autoFix: true, provider: .claude))
        let repair = try XCTUnwrap(try store.recordPullRequestWatchUpdate(repo: "demo/photos", number: 42, fresh: snapshot(sha: sha1)).repair)
        try store.db.run("UPDATE github_repairs SET status='preparing',updated_at=? WHERE id=?",
                         [.double(Date().addingTimeInterval(-300).timeIntervalSince1970), .text(repair.id)])
        let recovered = try XCTUnwrap(try store.githubRepairs().first)
        XCTAssertEqual(recovered.status, .pending)
        XCTAssertNotNil(recovered.error)

        let client = GitHubClient(repo: try XCTUnwrap(GitHubRepository(remote: "https://github.com/demo/photos")), binary: ghPath)
        let item = try await client.item(number: 42)
        let detail = try await client.detail(item)
        var calls = 0
        do {
            _ = try await client.prepareRepair(detail, tree: tree, head: sha1, provider: .claude, manager: manager,
                                               requireApproval: false, launch: {}, stillAuthorized: {
                calls += 1
                return calls == 1 // pass pre-check, fail post-worktree-check
            })
            XCTFail("Expected revocation")
        } catch let error as GitHubRepairError {
            XCTAssertEqual(error, .revoked)
        }
        XCTAssertEqual(try store.listWorktrees().count, 1)
    }
}
