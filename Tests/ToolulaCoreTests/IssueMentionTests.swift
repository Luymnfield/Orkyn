import XCTest
@testable import ToolulaCore

final class IssueMentionTests: XCTestCase {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    override func setUpWithError() throws { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: folder) }

    private func client(_ script: String) throws -> GitHubClient {
        let gh = folder.appendingPathComponent("gh")
        try ("#!/bin/sh\n" + script).write(to: gh, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: gh.path)
        return GitHubClient(repo: try XCTUnwrap(GitHubRepository(remote: "https://github.com/demo/photos.git")), binary: gh.path)
    }
    private func row(_ number: Int, _ title: String, _ more: String = "") -> String {
        #"{"id":\#(number),"number":\#(number),"title":"\#(title)","state":"open","updated_at":"2026-12-19T13:00:00Z"\#(more)}"#
    }

    func testOnlyIssuesAreListedAndFound() async throws {
        let rows = [row(3, "Pull", #","pull_request":{"url":"x"}"#), row(12, "Crash on import", #","status":{"name":"In progress"},"body":null"#), row(120, "Import twice"), row(7, "Version 12 notes")]
        let issues = try await client("echo '[\(rows.joined(separator: ","))]'").openIssues()
        XCTAssertEqual(issues.map(\.number), [12, 120, 7])
        XCTAssertEqual(issues[0].reference, "#12 (https://github.com/demo/photos/issues/12)")
        XCTAssertNil(issues[0].note)
        XCTAssertEqual(IssueMention.search("12", in: issues.reversed()).map(\.number), [12, 120, 7])
        XCTAssertEqual(IssueMention.search("IMPORT", in: issues).map(\.number), [12, 120])
        XCTAssertEqual(IssueMention.search("", in: issues, limit: 2).map(\.number), [12, 120])
        XCTAssertTrue(IssueMention.search("fff", in: issues).isEmpty)
    }

    func testNumbersThatAreNotListed() async throws {
        let ref = #"{"ref":"main","sha":"d"}"#
        let pull = row(5, "Done", #","merged":true,"pull_request":{},"head":\#(ref),"base":\#(ref)"#)
        let found = try await client("echo '\(pull)'").mention(number: 5)
        XCTAssertEqual(found?.reference, "#5 (https://github.com/demo/photos/pull/5)")
        XCTAssertEqual(found?.note, "PR · merged")
        let missing = try await client("echo 'HTTP 404' >&2; exit 1").mention(number: 5)
        XCTAssertNil(missing)
        do { _ = try await client("echo 'HTTP 401' >&2; exit 1").openIssues(); XCTFail("signed out") }
        catch GitHubIssue.auth {}
    }

    func testTitlesLeaveOutTheAddress() {
        var session = AgentSession(worktreeId: "w", provider: .claude)
        let text = "Fix #12 (https://github.com/demo/photos/issues/12) and #5 (https://github.com/demo/photos/pull/5) today"
        session.entries = [AgentEntry(.user, text)]
        XCTAssertEqual(session.title, "Fix #12 and #5 today")
        XCTAssertEqual(session.entries[0].text, text)
        // Anything else stays as it was written.
        for other in ["See #12 (https://github.com/demo/photos/issues/13)", "See (https://github.com/demo/photos/issues/12)", "#12 (draft)"] {
            XCTAssertEqual(IssueMention.short(other), other)
        }
    }

    func testWhereAnIssueReferenceStarts() {
        func query(_ text: String) -> String? { AgentMention.token(in: text, caret: (text as NSString).length, mark: "#")?.query }
        XCTAssertEqual(query("#"), "")
        XCTAssertEqual(query("Fix #12"), "12")
        XCTAssertEqual(query("修复#闪退"), "闪退")
        for text in ["# Heading", "##", "## ", "https://example.com/page#part", "https://example.com/#part", "a@b", "C#"] { XCTAssertNil(query(text), text) }
        XCTAssertNil(AgentMention.token(in: "Fix #12", caret: 7))
    }
}
