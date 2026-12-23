import Foundation
import XCTest
@testable import ToolulaCore

final class PullRequestStatusTests: XCTestCase {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    override func setUpWithError() throws { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: dir) }

    private func client(_ script: String) throws -> GitHubClient {
        let binary = dir.appendingPathComponent("gh")
        try Data(("#!/bin/sh\ncd \"$(dirname \"$0\")\"\ncat > \"asked$(ls | grep -c asked)\"\n" + script).utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        return GitHubClient(repo: try XCTUnwrap(GitHubRepository(remote: "https://github.com/demo/old-name.git")), binary: binary.path)
    }
    private func asked(_ n: Int) throws -> (query: String, variables: [String: String]) {
        let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("asked\(n)"))) as? [String: Any])
        return (body["query"] as? String ?? "", body["variables"] as? [String: String] ?? [:])
    }
    private func pull(_ number: Int, _ state: String, _ branch: String, head: String = "demo/photos", draft: Bool = false, more: String = "") -> String {
        #"{"number":\#(number),"title":"T","url":"https://github.com/demo/photos/pull/\#(number)","state":"\#(state)","isDraft":\#(draft),"headRefName":"\#(branch)","headRepository":{"nameWithOwner":"\#(head)"}\#(more)}"#
    }

    func testReadsStatesChecksAndIgnoresStrangers() async throws {
        let failing = #","mergeable":"CONFLICTING","reviewDecision":"CHANGES_REQUESTED","commits":{"nodes":[{"commit":{"statusCheckRollup":{"state":"FAILURE"}}}]}"#
        let quiet = #","mergeable":"UNKNOWN","reviewDecision":null,"commits":{"nodes":[{"commit":{"statusCheckRollup":null}}]}"#
        let reply = #"{"data":{"r0":{"nameWithOwner":"Demo/photos","defaultBranchRef":{"name":"main"},"b0":{"nodes":["#
            + [pull(5, "OPEN", "a", more: failing), pull(4, "MERGED", "a", more: failing), pull(3, "OPEN", "a", head: "stranger/photos")].joined(separator: ",")
            + #"]},"b1":{"nodes":["# + [pull(8, "OPEN", "b\\\"x", draft: true, more: quiet), pull(7, "CLOSED", "b\\\"x")].joined(separator: ",")
            + #"]},"b2":{"nodes":["# + pull(9, "OPEN", "main") + "]}}}}"
        let found = try await client("cat <<'X'\n\(reply)\nX\n").pullRequests(branches: ["a", "b\"x", "main"])
        XCTAssertEqual(Set(found.map(\.number)), [5, 4, 8, 7])
        let first = try XCTUnwrap(found.first { $0.number == 5 })
        XCTAssertEqual(first.state, .open); XCTAssertEqual(first.checks, .failed)
        XCTAssertEqual(first.review, .changesRequested); XCTAssertTrue(first.conflicting)
        // A merged pull request needs nothing any more.
        let merged = try XCTUnwrap(found.first { $0.number == 4 })
        XCTAssertEqual(merged.state, .merged); XCTAssertNil(merged.checks); XCTAssertFalse(merged.conflicting)
        XCTAssertEqual(found.first { $0.number == 8 }?.state, .draft)
        XCTAssertEqual(found.first { $0.number == 7 }?.state, .closed)
        // Branch names travel as variables, never inside the query.
        let sent = try asked(0)
        XCTAssertEqual(sent.variables["b1"], "b\"x"); XCTAssertFalse(sent.query.contains("b\"x"))
        XCTAssertEqual(sent.variables["n0"], "old-name")
    }

    func testAsksAgainWithoutTheRemoteItMayNotRead() async throws {
        let reply = #"{"data":{"r0":{"nameWithOwner":"demo/photos","defaultBranchRef":null,"b0":{"nodes":["# + pull(5, "OPEN", "a") + "]}}}}"
        let other = try XCTUnwrap(GitHubRepository(remote: "https://github.com/closed/photos"))
        let found = try await client("if [ -f asked1 ]; then cat <<'X'\n\(reply)\nX\nelse echo 'Could not resolve to a Repository' >&2; exit 1; fi\n")
            .pullRequests(branches: ["a"], also: [other])
        XCTAssertEqual(found.map(\.number), [5])
        XCTAssertEqual(try asked(0).variables["o1"], "closed"); XCTAssertNil(try asked(1).variables["o1"])
        XCTAssertFalse(try asked(1).query.contains("statusCheckRollup"))
    }

    func testStopsWhenSignedOut() async throws {
        do {
            _ = try await client("echo 'gh auth login' >&2; exit 4\n").pullRequests(branches: ["a"])
            XCTFail("signed out")
        } catch GitHubIssue.auth {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("asked1").path))
    }

    func testOrderPutsWorkInProgressFirst() {
        func item(_ n: Int, _ branch: String, _ state: PullRequestStatus.State) -> PullRequestStatus {
            PullRequestStatus(number: n, title: "", url: URL(string: "https://github.com/a/b/pull/\(n)")!, branch: branch, state: state, conflicting: false)
        }
        let all = [item(1, "old", .merged), item(2, "now", .merged), item(3, "old", .open), item(4, "now", .closed), item(5, "else", .open), item(1, "old", .merged)]
        XCTAssertEqual(PullRequestStatus.ordered(all, branches: ["now", "old"]).map(\.number), [3, 4, 2, 1])
    }

    func testFactsNameEarlierBranchesAndDistance() throws {
        func git(_ args: String...) throws { _ = try WorkspaceManager.runGit(["-c", "user.name=T", "-c", "user.email=t@example.org", "-c", "commit.gpgSign=false"] + args, cwd: dir.path) }
        try git("init", "-q", "-b", "main"); try git("commit", "-q", "--allow-empty", "-m", "base")
        try git("switch", "-q", "-c", "one"); try git("switch", "-q", "--detach"); try git("switch", "-q", "-c", "two/x", "main")
        try git("branch", "-q", "--set-upstream-to=main")
        try git("commit", "-q", "--allow-empty", "-m", "a"); try git("commit", "-q", "--allow-empty", "-m", "b")
        try Data("x".utf8).write(to: dir.appendingPathComponent("new.txt"))
        let facts = try GitWorkbench(root: dir.path).facts()
        XCTAssertEqual(facts, WorkspaceGitFacts(branch: "two/x", earlier: ["one", "main"], changes: 1, ahead: 2, behind: 0))
    }
}
