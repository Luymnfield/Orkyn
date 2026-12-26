import Foundation
import XCTest
@testable import ToolulaCore

final class GitHubTests: XCTestCase {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var repo: URL { dir.appendingPathComponent("repo") }
    var manager: WorkspaceManager!
    var tree: WorktreeRecord!
    var client: GitHubClient!
    var state: GitSnapshot!
    var sha: String { state.head! }

    @discardableResult private func git(_ args: String...) throws -> String {
        try WorkspaceManager.runGit(args, cwd: repo.path).trimmingCharacters(in: .newlines)
    }
    private func data(_ name: String, _ contents: String) throws {
        try Data(contents.utf8).write(to: dir.appendingPathComponent(name))
    }
    private func response(_ name: String) throws -> [String: Any] {
        let bytes = try Data(contentsOf: dir.appendingPathComponent(name))
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
    }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try git("init", "-q", "-b", "feature/index")
        try git("config", "user.name", "Test")
        try git("config", "user.email", "test@example.org")
        try git("config", "commit.gpgSign", "false")
        try git("config", "core.hooksPath", "/dev/null")
        try git("commit", "--allow-empty", "-m", "base")
        try git("remote", "add", "origin", "git@github.com:demo/photos.git")
        let layout = CorePathLayout(root: dir.appendingPathComponent("home"))
        manager = WorkspaceManager(store: try ToolulaDatabase(layout: layout), layout: layout)
        let project = try manager.addProject(path: repo.path, kind: .git)
        tree = try XCTUnwrap(manager.store.listWorktrees(projectId: project.id).first)
        state = try manager.gitSnapshot(tree)
        let remote = try XCTUnwrap(GitWorkbench(root: repo.path).githubRepositories().first)
        let binary = dir.appendingPathComponent("gh")
        client = GitHubClient(repo: remote, binary: binary.path)
        try data("sha", sha)
        try data("gh", #"""
        #!/bin/sh
        set -eu
        cd "$(dirname "$0")"
        [ "$1" = api ] && [ "$2" = --hostname ] && [ "$3" = github.com ] || exit 1
        if [ -f refused ]; then echo "private diagnostic (HTTP 403)" >&2; exit 1; fi
        if [ "$5" != GET ]; then
          [ "$9" = --input ] && [ "${10}" = - ] && [ "$#" = 10 ] || exit 2
          cat > posted
          echo "$8" >> writes
        fi
        sha=$(cat sha)
        pr="{\"id\":9,\"number\":42,\"head\":{\"ref\":\"feature/index\",\"sha\":\"$sha\"},\"updated_at\":\"yesterday\",\"title\":\"Fix duplicates\"}"
        if [ -f pull ]; then pr=$(sed "s/SHA/$sha/" pull); fi
        case "$8" in
          repos/demo/photos) echo '{"allow_squash_merge":true,"allow_merge_commit":false,"allow_rebase_merge":true,"allow_auto_merge":true}' ;;
          repos/demo/photos/pulls/42/merge)
            [ "$5" = PUT ] || exit 3
            if [ -f protected ]; then echo "gh: Required status check is failing (HTTP 405)" >&2; exit 1; fi
            echo '{"merged":true,"sha":"x"}' ;;
          graphql)
            if grep -q reviewThreads posted; then echo '{"data":{"repository":{"pullRequest":{"reviewThreads":{"nodes":[{"id":"RT_1","isResolved":false,"isOutdated":true,"comments":{"nodes":[{"databaseId":11}]}}]}}}}}'
            elif grep -q unresolveReviewThread posted; then echo '{"data":{"unresolveReviewThread":{"thread":{"isResolved":false}}}}'
            elif grep -q resolveReviewThread posted; then echo '{"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}'
            elif grep -q enablePullRequestAutoMerge posted; then
              if [ -f clean ]; then echo "gh: Pull request is in clean status" >&2; exit 1; fi
              echo '{"data":{"enablePullRequestAutoMerge":{"pullRequest":{"autoMergeRequest":{"enabledAt":"today"}}}}}'
            elif grep -q disablePullRequestAutoMerge posted; then echo '{"data":{"disablePullRequestAutoMerge":{"pullRequest":{"autoMergeRequest":null}}}}'
            else echo '{"data":{"markPullRequestReadyForReview":{"pullRequest":{"isDraft":false}}}}'; fi ;;
          repos/demo/photos/pulls/42/comments/11/replies) echo '{"id":13}' ;;
          repos/demo/photos/actions/jobs/99/logs) printf '2026-01-02T03:04:05.123Z compiling\n2026-01-02T03:04:06.123Z error: photo is nil\n' ;;
          user) echo '{"login":"demo"}' ;;
          repos/demo/photos/pulls\?*) echo "[$pr]" ;;
          repos/demo/photos/pulls/42|repos/demo/photos/pulls) echo "$pr" ;;
          repos/demo/photos/pulls/42/reviews) echo '{"id":5}' ;;
          repos/demo/photos/pulls/42/reviews\?*) echo '[{"id":10,"state":"CHANGES_REQUESTED"}]' ;;
          repos/demo/photos/pulls/42/comments\?*) echo '[{"id":11,"path":"A.swift","line":3,"body":"Please test this."},{"id":12,"in_reply_to_id":11,"path":"A.swift","line":3,"body":"Yes."}]' ;;
          repos/demo/photos/pulls/42/files\?*) echo '[{"filename":"A.swift","status":"modified","additions":1,"deletions":1}]' ;;
          repos/demo/photos/issues/*/comments\?*) echo '[]' ;;
          repos/demo/photos/commits/*/check-runs\?*) echo '{"check_runs":[{"id":77,"name":"Build","status":"completed","conclusion":"failure"}]}' ;;
          repos/demo/photos/branches/feature%2Findex) echo "{\"commit\":{\"sha\":\"$sha\"}}" ;;
          search/issues\?q=repo:demo/photos+is:issue+is:open*page=2) echo '{"items":[{"id":54,"number":3,"updated_at":"today"}]}' ;;
          repos/demo/photos/issues/3) echo '{"id":54,"number":3,"updated_at":"today","body":"Import crash"}' ;;
          repos/demo/photos/issues/3/comments) echo '{"id":12}' ;;
          repos/demo/photos/actions/runs\?*) echo '{"workflow_runs":[{"id":33,"updated_at":"today","status":"queued"}]}' ;;
          repos/demo/photos/actions/runs/33) echo "{\"id\":33,\"head_sha\":\"$sha\",\"updated_at\":\"today\",\"status\":\"completed\"}" ;;
          repos/demo/photos/actions/runs/33/jobs\?*) echo '{"jobs":[{"id":99,"name":"Tests","status":"completed","conclusion":"failure","steps":[{"name":"testImport","conclusion":"failure"}]}]}' ;;
          *) exit 5 ;;
        esac
        """#)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: dir) }

    func testRemoteSelectionAndPrivateDiagnostics() async throws {
        for invalid in ["https://github.com.evil.example/a/b", "git@github.com:../foo", "ssh://github.com/a/b",
                        "https://github.com/a/%2e%2e", "file:///tmp/repo", "https://github.com/a/b?query"] {
            XCTAssertNil(GitHubRepository(remote: invalid))
        }
        try git("remote", "add", "other", "https://github.com/demo/photos.git")
        try git("remote", "add", "upstream", "ssh://git@github.com/photos/original.git")
        XCTAssertEqual(try GitWorkbench(root: repo.path).githubRepositories().map(\.name), ["demo/photos", "photos/original"])
        try data("refused", "")
        do { _ = try await client.list(.pulls); XCTFail() }
        catch GitHubIssue.inaccessible {}
    }

    func testPaginationReviewChecksAndExplicitWrites() async throws {
        let prs = try await client.list(.pulls)
        let detail = try await client.detail(XCTUnwrap(prs.first))
        XCTAssertEqual(detail.files.first?.filename, "A.swift")
        XCTAssertEqual(detail.comments.compactMap(\.location), ["A.swift L3", "A.swift L3"])
        XCTAssertEqual(detail.checks.first?.result, "failure")
        XCTAssertEqual(detail.threads[11]?.id, "RT_1")
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("writes")), "graphql\n", "reading only asks for the threads")
        try data("writes", "")
        let message = "Line 1\n'$(false)' --input local"
        try await client.comment(message, on: detail, tree: tree, head: sha, as: "demo")
        let review = try response("posted")
        XCTAssertEqual(review["commit_id"] as? String, sha)
        XCTAssertEqual(review["event"] as? String, "COMMENT")
        XCTAssertEqual(review["body"] as? String, message)
        let issues = try await client.list(.issues, page: 2)
        let issue = try await client.detail(XCTUnwrap(issues.first))
        try await client.comment("Confirmed", on: issue, tree: tree, head: sha, as: "demo")
        XCTAssertEqual(try response("posted")["body"] as? String, "Confirmed")
        let draft = try await client.draftPR(title: "Index", body: message, base: "main", snapshot: state, as: "demo")
        XCTAssertEqual(draft.number, 42)
        let post = try response("posted")
        XCTAssertEqual(post["draft"] as? Bool, true)
        XCTAssertEqual(post["head"] as? String, "feature/index")
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("writes")).split(separator: "\n").count, 3)
    }

    private func pull(_ more: String) async throws -> GitHubDetail {
        try data("pull", #"{"id":9,"number":42,"node_id":"PR_x","state":"open","head":{"ref":"feature/index","sha":"SHA"},"base":{"ref":"main","sha":"b"},"updated_at":"today","# + more + "}")
        let first = try await client.list(.pulls).first
        return try await client.detail(XCTUnwrap(first))
    }

    func testReviewVerdictsAreBoundToTheReviewedCommit() async throws {
        let detail = try await pull(#""user":{"login":"alice"}"#)
        try await client.comment("", on: detail, tree: tree, head: sha, as: "demo", review: .approve)
        XCTAssertEqual(try response("posted")["event"] as? String, "APPROVE")
        XCTAssertNil(try response("posted")["body"])
        try await client.comment("Please test", on: detail, tree: tree, head: sha, as: "demo", review: .changes)
        XCTAssertEqual(try response("posted")["event"] as? String, "REQUEST_CHANGES")
        XCTAssertEqual(try response("posted")["commit_id"] as? String, sha)
        do { try await client.comment(" ", on: detail, tree: tree, head: sha, as: "demo", review: .changes); XCTFail() }
        catch GitHubIssue.invalid {}
        let own = try await pull(#""user":{"login":"DEMO"}"#)
        do { try await client.comment("", on: own, tree: tree, head: sha, as: "demo", review: .approve); XCTFail() }
        catch GitHubIssue.invalid {}
        _ = try await pull(#""draft":true,"user":{"login":"alice"}"#)
        do { try await client.comment("", on: detail, tree: tree, head: sha, as: "demo", review: .approve); XCTFail() }
        catch GitHubIssue.stale {}
    }

    func testMergeOnlyWhatTheUserHasSeen() async throws {
        let options = try await client.mergeOptions()
        XCTAssertEqual(options.methods, [.squash, .rebase])
        XCTAssertTrue(options.automatic)
        let draft = try await pull(#""draft":true"#)
        do { try await client.merge(draft, method: .squash, as: "demo"); XCTFail() } catch GitHubIssue.stale {}
        do { try await client.markReady(draft, as: "someone-else"); XCTFail() } catch GitHubIssue.auth {}
        try await client.markReady(draft, as: "demo")
        XCTAssertEqual((try response("posted")["variables"] as? [String: Any])?["id"] as? String, "PR_x")

        let conflicting = try await pull(#""draft":false,"mergeable":false"#)
        do { try await client.merge(conflicting, method: .squash, as: "demo"); XCTFail() } catch GitHubIssue.rejected {}
        let open = try await pull(#""draft":false,"mergeable":true"#)
        do { try await client.markReady(open, as: "demo"); XCTFail() } catch GitHubIssue.stale {}
        do { try await client.merge(open, method: .squash, as: "someone-else"); XCTFail() } catch GitHubIssue.auth {}
        try data("protected", "")
        do { try await client.merge(open, method: .squash, as: "demo"); XCTFail() } catch GitHubIssue.rejected {}
        try FileManager.default.removeItem(at: dir.appendingPathComponent("protected"))
        try await client.merge(open, method: .squash, as: "demo")
        let sent = try response("posted")
        XCTAssertEqual(sent["sha"] as? String, sha)
        XCTAssertEqual(sent["merge_method"] as? String, "squash")
        let writes = try String(contentsOf: dir.appendingPathComponent("writes"))
        try data("sha", String(repeating: "a", count: 40))
        do { try await client.merge(open, method: .squash, as: "demo"); XCTFail() } catch GitHubIssue.stale {}
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("writes")), writes)
    }

    func testAnswersAndSettlesReviewThreads() async throws {
        let detail = try await pull(#""draft":false"#), answer = try XCTUnwrap(detail.comments.last { $0.inReplyToId != nil })
        do { try await client.reply("Done", to: answer, on: detail, as: "someone-else"); XCTFail() } catch GitHubIssue.auth {}
        try await client.reply(" Done ", to: answer, on: detail, as: "demo")
        XCTAssertEqual(try response("posted")["body"] as? String, "Done")
        let thread = try XCTUnwrap(detail.threads[11])
        try await client.setResolved(thread, true)
        XCTAssertEqual((try response("posted")["variables"] as? [String: Any])?["id"] as? String, "RT_1")
        try await client.setResolved(thread, false)
    }

    func testMergesLater() async throws {
        let open = try await pull(#""draft":false,"mergeable":true,"mergeable_state":"blocked""#)
        XCTAssertEqual(open.item.mergeableState, "blocked")
        do { try await client.mergeLater(open, method: .squash, as: "someone-else"); XCTFail() } catch GitHubIssue.auth {}
        try await client.mergeLater(open, method: .squash, as: "demo")
        let sent = try XCTUnwrap(response("posted")["variables"] as? [String: Any])
        XCTAssertEqual(sent["sha"] as? String, sha)
        XCTAssertEqual(sent["method"] as? String, "SQUASH")
        try await client.stopMergingLater(open)
        try data("clean", "")
        do { try await client.mergeLater(open, method: .squash, as: "demo"); XCTFail() } catch GitHubIssue.rejected {}
        try data("sha", String(repeating: "a", count: 40))
        do { try await client.mergeLater(open, method: .squash, as: "demo"); XCTFail() } catch GitHubIssue.stale {}
    }

    func testChangedRevisionNeverPostsOrSchedules() async throws {
        let prs = try await client.list(.pulls)
        let detail = try await client.detail(XCTUnwrap(prs.first))
        do { try await client.comment("Hi", on: detail, tree: tree, head: sha, as: "someone-else"); XCTFail() }
        catch GitHubIssue.auth {}
        try data("sha", String(repeating: "a", count: 40))
        do { try await client.comment("Hi", on: detail, tree: tree, head: sha, as: "demo"); XCTFail() }
        catch GitHubIssue.stale {}
        do { _ = try await client.draftPR(title: "Test", body: "", base: "main", snapshot: state, as: "demo"); XCTFail() }
        catch GitHubIssue.notPushed {}
        do { _ = try await client.prepareRepair(detail, tree: tree, head: sha, provider: .claude, manager: manager); XCTFail() }
        catch GitHubIssue.stale {}
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("writes")), "graphql\n")
        XCTAssertEqual(try manager.store.listWorktrees().count, 1)
    }

    func testCIRepairIsPinnedAndWaitsForApprovalThenCredit() async throws {
        let runs = try await client.list(.actions)
        let detail = try await client.detail(XCTUnwrap(runs.first))
        XCTAssertEqual(detail.checks.first?.failedSteps, ["testImport"])
        let session = try await client.prepareRepair(detail, tree: tree, head: sha, provider: .claude, manager: manager)
        let child = try XCTUnwrap(manager.store.worktree(id: session.worktreeId))
        XCTAssertNotEqual(child.id, tree.id)
        XCTAssertEqual(try manager.gitSnapshot(child).head, sha)
        let vault = ClaudeAccountsTests.MemoryVault()
        let accounts = ClaudeAccounts(manager.store, vault: vault)
        var policy = ClaudeRouting()
        policy.automatic = true
        policy.managed = true
        try accounts.save(policy)
        try accounts.add(label: "Fixture", kind: .api, secret: "demo")
        let account = try XCTUnwrap(accounts.list().first)
        try accounts.setDepleted(account.id, true)
        let runtime = AgentRuntime(store: manager.store, vault: vault)
        XCTAssertEqual(try runtime.active().first?.state, .awaitingApproval)
        let review = try XCTUnwrap(runtime.reviews().first)
        XCTAssertTrue(review.detail.contains("testImport"))
        XCTAssertTrue(review.detail.contains("error: photo is nil"))
        XCTAssertFalse(review.detail.contains("03:04:06"))
        try runtime.decide(review.id, allow: true, launch: {})
        try data("cli", """
        #!/bin/sh
        read -r line
        echo "ok" >> fixed.txt
        echo '{"type":"system","subtype":"init","session_id":"\(UUID())"}'
        echo '{"type":"result","is_error":false,"result":"ok"}'
        """)
        let binary = dir.appendingPathComponent("cli").path
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary)
        try await runtime.drain(executable: binary)
        XCTAssertEqual(try runtime.active().first?.state, .waitingCredit)
        try accounts.setDepleted(account.id, false)
        try await runtime.drain(executable: binary)
        try await runtime.drain(executable: binary)
        XCTAssertTrue(try runtime.active().isEmpty)
        XCTAssertEqual(try String(contentsOfFile: child.path + "/fixed.txt"), "ok\n")
        XCTAssertTrue(try manager.gitSnapshot(tree).changes.isEmpty)
    }
}

final class GitHubOwnerTests: XCTestCase {
    func testAvatarFollowsTheUpstreamOnlyForSameNameForks() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let git = GitWorkbench(root: root.path)
        XCTAssertThrowsError(try git.githubOwner())
        let setup = Process()
        setup.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        setup.arguments = ["init", "-q", root.path]
        try setup.run()
        setup.waitUntilExit()
        XCTAssertNil(try git.githubOwner())
        _ = try git.git(["remote", "add", "origin", "git@github.com:Me/tool.git"])
        XCTAssertEqual(try git.githubOwner(), "me")
        _ = try git.git(["remote", "add", "contributor", "https://github.com/other/tool"])
        XCTAssertEqual(try git.githubOwner(), "me")
        _ = try git.git(["remote", "add", "upstream", "https://github.com/Team/Tool"])
        XCTAssertEqual(try git.githubOwner(), "team")
        _ = try git.git(["remote", "set-url", "upstream", "https://github.com/team/renamed"])
        XCTAssertEqual(try git.githubOwner(), "me")
    }
}

extension GitHubTests {
    func testWatchUsesOnlyGraphQLReadsAndReportsTransitionsOnce() async throws {
        try data("gh", """
        #!/bin/sh
        cd "$(dirname "$0")"
        [ "$8" = graphql ] || exit 1
        cat > posted
        grep -q 'query OrkynWatch' posted || exit 1
        cat snapshot
        """)
        func read(_ state: String = "OPEN", merge: String = "MERGEABLE", checks: String = "PENDING",
                  review: String = "REVIEW_REQUIRED", comments: String = "[]") async throws -> PullRequestWatch {
            try data("snapshot", #"""
            {"data":{"repository":{"pullRequest":{"state":"\#(state)","isDraft":false,"headRefOid":"head",
            "mergeable":"\#(merge)","reviewDecision":"\#(review)","comments":{"nodes":\#(comments)},
            "reviews":{"nodes":[]},"reviewThreads":{"totalCount":0},
            "commits":{"nodes":[{"commit":{"statusCheckRollup":{"state":"\#(checks)"}}}]}}}}}
            """#)
            return try await client.watchSnapshot(number: 42)
        }
        let first = try await read()
        XCTAssertTrue(first.changes(since: nil).isEmpty)
        let failure = try await read(merge: "CONFLICTING", checks: "FAILURE", review: "CHANGES_REQUESTED", comments: #"[{"id":"abc"}]"#)
        XCTAssertEqual(failure.changes(since: first), [.conflict, .failed, .changesRequested, .comment])
        let unknown = try await read(merge: "UNKNOWN", checks: "FAILURE", review: "CHANGES_REQUESTED", comments: #"[{"id":"abc"}]"#)
        XCTAssertTrue(failure.changes(since: unknown.baseline(after: failure)).isEmpty)
        let passed = try await read(checks: "SUCCESS", review: "APPROVED")
        XCTAssertEqual(passed.changes(since: failure), [.passed, .approved])
        let done = try await read("MERGED")
        XCTAssertEqual(done.changes(since: passed), [.merged])
        XCTAssertTrue(done.finished)
        XCTAssertTrue(done.changes(since: done).isEmpty)
    }
}
