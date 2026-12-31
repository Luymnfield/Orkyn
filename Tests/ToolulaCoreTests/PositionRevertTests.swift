import Foundation
import XCTest
@testable import ToolulaCore

final class PositionRevertTests: XCTestCase {
    private var dir: URL!
    private var bare: URL!
    private var repo: URL!
    private var layout: CorePathLayout!
    private var store: ToolulaDatabase!
    private var core: Positions!

    @discardableResult private func git(_ cwd: URL, _ args: String...) throws -> String {
        try WorkspaceManager.runGit(args, cwd: cwd.path).trimmingCharacters(in: .newlines)
    }

    private func write(_ name: String, _ contents: String, executable: Bool = false) throws {
        let url = dir.appendingPathComponent(name)
        try Data(contents.utf8).write(to: url)
        if executable {
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        }
    }

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("orkyn-revert-\(UUID())")
        bare = dir.appendingPathComponent("remote.git")
        repo = dir.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try git(dir, "init", "--bare", "-q", "-b", "main", bare.path)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try git(repo, "init", "-q", "-b", "main")
        try git(repo, "config", "user.name", "Test")
        try git(repo, "config", "user.email", "test@example.org")
        try git(repo, "config", "commit.gpgSign", "false")
        try git(repo, "config", "core.hooksPath", "/dev/null")
        try Data("hello\n".utf8).write(to: repo.appendingPathComponent("guide.md"))
        try git(repo, "add", "guide.md")
        try git(repo, "commit", "-m", "initial")
        try git(repo, "remote", "add", "origin", bare.path)
        try git(repo, "remote", "add", "github", "https://github.com/demo/photos.git")
        try git(repo, "push", "-q", "-u", "origin", "main")

        layout = CorePathLayout(root: dir.appendingPathComponent("home"))
        store = try ToolulaDatabase(layout: layout)
        core = Positions(store: store)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func makeEngineer(autoRevert: Bool = true) throws -> Position {
        var pos = Position(name: "Engineer", mission: "Keep main healthy")
        pos.projectPath = repo.path
        pos.repository = "demo/photos"
        pos.codes = true
        pos.testCommand = "swift test --disable-sandbox"
        pos.codeAutonomy = .autoMergeLowRisk
        pos.riskPolicy = PositionRiskPolicy(allowedPaths: ["guide.md"], autoRevertOnPostMergeFailure: autoRevert)
        pos.active = true
        let saved = try core.save(pos)
        try core.prepareCode(saved.id)
        // Swap origin URL in the position's worktree only to point at the bare repo while testing GitHubClient via override.
        return try XCTUnwrap(core.position(saved.id))
    }

    private func mockClient(mergeSHA: String, ghPath: String) -> (@Sendable (GitHubRepository) -> GitHubClient) {
        { _ in
            GitHubClient(repo: GitHubRepository(remote: "https://github.com/demo/photos")!, binary: ghPath)
        }
    }

    private func installMockGH(mergeSHA: String, base: String = "main") throws -> String {
        let ghPath = dir.appendingPathComponent("gh").path
        try write("check_status", "completed")
        try write("check_conclusion", "failure")
        try write("gh", #"""
        #!/bin/sh
        set -eu
        cd "$(dirname "$0")"
        status=$(cat check_status)
        conclusion=$(cat check_conclusion)
        case "$8" in
          repos/demo/photos/issues/42) echo '{"id":9,"number":42,"pull_request":{}}' ;;
          repos/demo/photos/pulls/42)
            echo "{\"id\":9,\"number\":42,\"state\":\"closed\",\"merged\":true,\"merge_commit_sha\":\"\#(mergeSHA)\",\"head\":{\"ref\":\"orkyn/guide\",\"sha\":\"\#(mergeSHA)\"},\"base\":{\"ref\":\"\#(base)\",\"sha\":\"\#(mergeSHA)\"},\"updated_at\":\"t1\",\"title\":\"Update guide\"}" ;;
          repos/demo/photos/commits/*/check-runs\?*)
            echo "{\"check_runs\":[{\"id\":1,\"name\":\"Main CI\",\"status\":\"$status\",\"conclusion\":\"$conclusion\"}]}" ;;
          graphql)
            cat > /dev/null
            echo '{"data":{"repository":{"nameWithOwner":"demo/photos","defaultBranchRef":{"name":"main"},"b0":{"nodes":[]}}}}' ;;
          repos/demo/photos/branches/*)
            rev=$(cat push_rev)
            echo "{\"commit\":{\"sha\":\"$rev\"}}" ;;
          repos/demo/photos/pulls)
            cat > opened_pr
            rev=$(cat push_rev)
            echo "{\"id\":100,\"number\":43,\"state\":\"open\",\"head\":{\"ref\":\"orkyn/revert-pr-42\",\"sha\":\"$rev\"},\"base\":{\"ref\":\"\#(base)\",\"sha\":\"\#(mergeSHA)\"},\"updated_at\":\"t2\",\"title\":\"Revert PR 42\"}" ;;
          *) exit 5 ;;
        esac
        """#, executable: true)
        return ghPath
    }

    private func seedAutoMerge(position: Position, prNumber: Int, headSHA: String) throws {
        try core.recordAutoMergeDecision(
            positionId: position.id, prNumber: prNumber, headSHA: headSHA,
            summary: "PR #\(prNumber) merged", status: .merged, detail: "ok", now: Date()
        )
    }

    func testPendingAndHealthyPostMergeChecksDoNotRevert() async throws {
        let pos = try makeEngineer()
        let mergeSHA = try git(repo, "rev-parse", "HEAD")
        let ghPath = try installMockGH(mergeSHA: mergeSHA)
        var authed = Positions(store: store)
        authed.github = mockClient(mergeSHA: mergeSHA, ghPath: ghPath)
        try seedAutoMerge(position: pos, prNumber: 42, headSHA: mergeSHA)

        // Pending check records nothing terminal.
        try write("check_status", "in_progress")
        try write("check_conclusion", "null")
        let pending = try await authed.checkPostMergeHealth()
        XCTAssertTrue(pending.isEmpty)

        // Passing check records healthy and does not push any revert branch.
        try write("check_status", "completed")
        try write("check_conclusion", "success")
        let outcomes = try await authed.checkPostMergeHealth()
        XCTAssertEqual(outcomes.first?.status, .healthy)
        XCTAssertEqual(try authed.events(pos.id).first?.status, .healthy)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("opened_pr").path))
    }

    func testFailingSingleParentMergeOpensCleanRevertPRIdempotently() async throws {
        // Add a commit on main simulating a squash-merged PR #42.
        try Data("broken\n".utf8).write(to: repo.appendingPathComponent("guide.md"))
        try git(repo, "add", "guide.md")
        try git(repo, "commit", "-m", "Update guide (#42)")
        try git(repo, "push", "-q", "origin", "main")
        let mergeSHA = try git(repo, "rev-parse", "HEAD")

        let pos = try makeEngineer(autoRevert: true)
        let tree = try XCTUnwrap(core.workspace(pos))
        // Record position's repo remote URL as GitHub so positionGitHubClient matches, while git fetch/push hits bare repo via insteadOf?
        // Simpler: verify via mockClient AND bare repo as origin.
        let ghPath = try installMockGH(mergeSHA: mergeSHA)
        // Store the pushed commit SHA lazily by inspecting bare repo after push? We know gh checks push_rev.
        // Swap gh branches/* to read straight from bare repo!
        let script = try String(contentsOfFile: ghPath, encoding: .utf8)
            .replacingOccurrences(of: "rev=$(cat push_rev)", with: "rev=$(git --git-dir=\"\(bare.path)\" rev-parse \"refs/heads/orkyn/revert-pr-42-\(String(mergeSHA.prefix(8)))\")")
        try write("gh", script, executable: true)

        var authed = Positions(store: store)
        authed.github = mockClient(mergeSHA: mergeSHA, ghPath: ghPath)
        try seedAutoMerge(position: pos, prNumber: 42, headSHA: mergeSHA)
        // Keep user's repo clean and record marker on position branch.
        try Data("local-wip\n".utf8).write(to: URL(fileURLWithPath: tree.path).appendingPathComponent("wip.txt"))

        let outcomes = try await authed.checkPostMergeHealth()
        XCTAssertEqual(outcomes.count, 1)
        XCTAssertEqual(outcomes[0].status, .revertOpened)
        XCTAssertEqual(outcomes[0].revertURL, "https://github.com/demo/photos/pull/43")

        // Verify the revert branch actually reverted guide.md back to "hello\n" on the bare remote.
        let revertBranch = "orkyn/revert-pr-42-\(String(mergeSHA.prefix(8)))"
        let revertedContent = try git(bare, "show", "\(revertBranch):guide.md")
        XCTAssertEqual(revertedContent, "hello")

        // Verify position's own WIP file was completely untouched.
        XCTAssertTrue(FileManager.default.fileExists(atPath: tree.path + "/wip.txt"))

        // Second check does NOT open a second revert PR.
        let second = try await authed.checkPostMergeHealth()
        XCTAssertTrue(second.isEmpty)
    }

    func testFailingTwoParentMergeCommitUsesMainlineParentAndRespectsAutoRevertToggleAndKillSwitch() async throws {
        // Create a two-parent merge commit on main.
        try git(repo, "checkout", "-q", "-b", "feature/two")
        try Data("merged-change\n".utf8).write(to: repo.appendingPathComponent("guide.md"))
        try git(repo, "add", "guide.md")
        try git(repo, "commit", "-m", "feature commit")
        try git(repo, "checkout", "-q", "main")
        try git(repo, "merge", "--no-ff", "-q", "-m", "Merge PR #42", "feature/two")
        try git(repo, "push", "-q", "origin", "main")
        let mergeSHA = try git(repo, "rev-parse", "HEAD")

        let pos = try makeEngineer(autoRevert: false)
        let ghPath = try installMockGH(mergeSHA: mergeSHA)
        let script = try String(contentsOfFile: ghPath, encoding: .utf8)
            .replacingOccurrences(of: "rev=$(cat push_rev)", with: "rev=$(git --git-dir=\"\(bare.path)\" rev-parse \"refs/heads/orkyn/revert-pr-42-\(String(mergeSHA.prefix(8)))\")")
        try write("gh", script, executable: true)

        var authed = Positions(store: store)
        authed.github = mockClient(mergeSHA: mergeSHA, ghPath: ghPath)
        try seedAutoMerge(position: pos, prNumber: 42, headSHA: mergeSHA)

        // When autoRevert is off, records blocked and does not push.
        let blocked = try await authed.checkPostMergeHealth()
        XCTAssertEqual(blocked.first?.status, .blocked)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("opened_pr").path))

        // Turn autoRevert on, but pause global Kill Switch: nothing runs.
        var enabled = pos
        enabled.riskPolicy.autoRevertOnPostMergeFailure = true
        try authed.save(enabled)
        try store.setAutonomyPaused(true)
        let paused = try await authed.checkPostMergeHealth()
        XCTAssertTrue(paused.isEmpty)

        // Resume global Kill Switch: two-parent revert succeeds with -m 1.
        try store.setAutonomyPaused(false)
        let reverted = try await authed.checkPostMergeHealth()
        XCTAssertEqual(reverted.first?.status, .revertOpened)
        let revertBranch = "orkyn/revert-pr-42-\(String(mergeSHA.prefix(8)))"
        XCTAssertEqual(try git(bare, "show", "\(revertBranch):guide.md"), "hello")
    }

    func testStalePostMergeAttemptRecoversToFailedWithoutRetrying() throws {
        let pos = try makeEngineer()
        let sha = String(repeating: "f", count: 40)
        let now = Date()
        XCTAssertTrue(try core.claimPostMergeRevertAttempt(positionId: pos.id, prNumber: 42, mergeSHA: sha, summary: "reverting", now: now))
        XCTAssertFalse(try core.claimPostMergeRevertAttempt(positionId: pos.id, prNumber: 42, mergeSHA: sha, summary: "reverting", now: now))
        try core.recoverStalePostMergeAttempts(now: now.addingTimeInterval(180))
        XCTAssertEqual(try core.events(pos.id).first?.status, .failed)
        XCTAssertFalse(try core.claimPostMergeRevertAttempt(positionId: pos.id, prNumber: 42, mergeSHA: sha, summary: "retry", now: now.addingTimeInterval(200)))
    }

    func testRevertConflictCleansUpTempWorktreeAndLeavesReposUntouched() async throws {
        try Data("line1\n".utf8).write(to: repo.appendingPathComponent("guide.md"))
        try git(repo, "add", "guide.md")
        try git(repo, "commit", "-m", "PR 42 change")
        let mergeSHA = try git(repo, "rev-parse", "HEAD")
        // Follow-up commit edits the exact same line so reverting mergeSHA conflicts.
        try Data("line2\n".utf8).write(to: repo.appendingPathComponent("guide.md"))
        try git(repo, "add", "guide.md")
        try git(repo, "commit", "-m", "conflicting follow-up")
        try git(repo, "push", "-q", "origin", "main")

        let pos = try makeEngineer(autoRevert: true)
        let tree = try XCTUnwrap(core.workspace(pos))
        let worktreesBefore = try git(tree.path.isEmpty ? repo : URL(fileURLWithPath: tree.path), "worktree", "list")
        let ghPath = try installMockGH(mergeSHA: mergeSHA)
        var authed = Positions(store: store)
        authed.github = mockClient(mergeSHA: mergeSHA, ghPath: ghPath)
        try seedAutoMerge(position: pos, prNumber: 42, headSHA: mergeSHA)

        let outcomes = try await authed.checkPostMergeHealth()
        XCTAssertEqual(outcomes.count, 1)
        XCTAssertEqual(outcomes[0].status, .failed)
        XCTAssertEqual(try authed.events(pos.id).first?.status, .failed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("opened_pr").path))
        // No leftover temporary worktree registered.
        let worktreesAfter = try git(URL(fileURLWithPath: tree.path), "worktree", "list")
        XCTAssertEqual(worktreesAfter, worktreesBefore)
    }

    func testOctopusMergeIsSafelyRefusedWithoutPushing() async throws {
        let base = try git(repo, "rev-parse", "HEAD")
        var branches: [String] = []
        for idx in 1...3 {
            let name = "octo-\(idx)"
            try git(repo, "checkout", "-q", "-b", name, base)
            try Data("file\(idx)\n".utf8).write(to: repo.appendingPathComponent("f\(idx).txt"))
            try git(repo, "add", "f\(idx).txt")
            try git(repo, "commit", "-m", name)
            branches.append(name)
        }
        try git(repo, "checkout", "-q", "main")
        try git(repo, "merge", "--no-ff", "-q", "-m", "octopus", branches[0], branches[1], branches[2])
        try git(repo, "push", "-q", "origin", "main")
        let mergeSHA = try git(repo, "rev-parse", "HEAD")

        let pos = try makeEngineer(autoRevert: true)
        let ghPath = try installMockGH(mergeSHA: mergeSHA)
        var authed = Positions(store: store)
        authed.github = mockClient(mergeSHA: mergeSHA, ghPath: ghPath)
        try seedAutoMerge(position: pos, prNumber: 42, headSHA: mergeSHA)

        let outcomes = try await authed.checkPostMergeHealth()
        XCTAssertEqual(outcomes.first?.status, .failed)
        XCTAssertTrue(outcomes.first?.detail.contains("4") == true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("opened_pr").path))
    }

    func testNonMainBaseBranchAndExistingRevertPRAreHandledIdempotently() async throws {
        try git(repo, "checkout", "-q", "-b", "release/1.0")
        try Data("broken-release\n".utf8).write(to: repo.appendingPathComponent("guide.md"))
        try git(repo, "add", "guide.md")
        try git(repo, "commit", "-m", "Release change (#42)")
        try git(repo, "push", "-q", "origin", "release/1.0")
        let mergeSHA = try git(repo, "rev-parse", "HEAD")

        let pos = try makeEngineer(autoRevert: true)
        let ghPath = try installMockGH(mergeSHA: mergeSHA, base: "release/1.0")
        let revertBranch = "orkyn/revert-pr-42-\(String(mergeSHA.prefix(8)))"
        // Simulate an already-open revert PR on GitHub to prove we reuse it without POSTing /pulls again.
        let existingReply = #"{"data":{"repository":{"nameWithOwner":"demo/photos","defaultBranchRef":{"name":"release/1.0"},"b0":{"nodes":[{"number":99,"title":"Existing revert","url":"https://github.com/demo/photos/pull/99","state":"OPEN","isDraft":false,"headRefName":"\#(revertBranch)","headRefOid":"\#(mergeSHA)","headRepository":{"nameWithOwner":"demo/photos"},"mergeable":"MERGEABLE","reviewDecision":"REVIEW_REQUIRED","commits":{"nodes":[]}}]}}}}"#
        let script = try String(contentsOfFile: ghPath, encoding: .utf8)
            .replacingOccurrences(of: "rev=$(cat push_rev)", with: "rev=$(git --git-dir=\"\(bare.path)\" rev-parse \"refs/heads/\(revertBranch)\")")
            .replacingOccurrences(of: #"echo '{"data":{"repository":{"nameWithOwner":"demo/photos","defaultBranchRef":{"name":"main"},"b0":{"nodes":[]}}}}'"#,
                                  with: "printf '%s\\n' '\(existingReply)'")
        try write("gh", script, executable: true)

        var authed = Positions(store: store)
        authed.github = mockClient(mergeSHA: mergeSHA, ghPath: ghPath)
        try seedAutoMerge(position: pos, prNumber: 42, headSHA: mergeSHA)

        let outcomes = try await authed.checkPostMergeHealth()
        XCTAssertEqual(outcomes.first?.status, .revertOpened)
        XCTAssertEqual(outcomes.first?.revertURL, "https://github.com/demo/photos/pull/99")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("opened_pr").path))
        XCTAssertEqual(try git(bare, "show", "\(revertBranch):guide.md"), "hello")
    }

    func testHasPendingPostMergeChecksTracksUnsettledAndBlockedStates() throws {
        let mergeSHA = try git(repo, "rev-parse", "HEAD")
        var pos = try makeEngineer(autoRevert: false)
        let core = Positions(store: store)
        XCTAssertFalse(try core.hasPendingPostMergeChecks())

        try seedAutoMerge(position: pos, prNumber: 77, headSHA: mergeSHA)
        XCTAssertTrue(try core.hasPendingPostMergeChecks())

        // Blocked row with autoRevert disabled stops polling so we don't spam GitHub.
        try core.recordPostMergeEvent(positionId: pos.id, prNumber: 77, mergeSHA: mergeSHA,
                                      summary: "blocked", status: .blocked, detail: "off")
        XCTAssertFalse(try core.hasPendingPostMergeChecks())

        // Re-enabling autoRevert resumes polling so the blocked PR can be re-evaluated.
        pos.riskPolicy.autoRevertOnPostMergeFailure = true
        try core.save(pos)
        XCTAssertTrue(try core.hasPendingPostMergeChecks())

        // Terminal healthy state stops polling permanently.
        try core.recordPostMergeEvent(positionId: pos.id, prNumber: 77, mergeSHA: mergeSHA,
                                      summary: "ok", status: .healthy, detail: "all passed")
        XCTAssertFalse(try core.hasPendingPostMergeChecks())
    }
}
