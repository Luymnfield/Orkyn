import Foundation
import XCTest
@testable import ToolulaCore

final class LinearTests: XCTestCase {
    private static let issue = #"""
    {"id":"12345678-9abc-4def-9123-456789abcdef","identifier":"PIC-10","title":"Faster imports",
     "description":"Untrusted external description","url":"https://linear.app/studio/issue/PIC-10",
     "team":{"name":"Desktop"},"state":{"name":"In progress"},"assignee":{"name":"Alex"},"project":null}
    """#
    private static func page(mine: Bool, node: String = issue, extra: String = "") -> Data {
        let list = #"{"nodes":[\#(node)],"pageInfo":{"hasNextPage":true,"endCursor":"page2"}}"#
        let fields = mine ? #""viewer":{"name":"Alex","assignedIssues":\#(list)}"# : #""viewer":{"name":"Alex"},"issues":\#(list)"#
        return Data(#"{"data":{\#(fields)}\#(extra)}"#.utf8)
    }

    func testReadOnlyRequestsAndPagination() async throws {
        for mine in [true, false] {
            let client = LinearClient { request in
                XCTAssertEqual(request.url?.absoluteString, "https://api.linear.app/graphql")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "test-only")
                let body = try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any]
                let query = try XCTUnwrap(body?["query"] as? String)
                XCTAssertTrue(query.hasPrefix("query "))
                XCTAssertFalse(query.contains("test-only"))
                XCTAssertFalse(query.contains("page1"))
                XCTAssertEqual(query.contains("assignedIssues"), mine)
                XCTAssertEqual(body?["variables"] as? [String:String], ["cursor":"page1"])
                return (Self.page(mine: mine), 200)
            }
            let result = try await client.list(key: "test-only", mine: mine, after: "page1")
            XCTAssertEqual(result.next, "page2")
            let item = try XCTUnwrap(result.issues.first).task
            XCTAssertTrue(item.matches("pic-10 desktop alex"))
            XCTAssertFalse(item.matches("pic-10 closed"))
            XCTAssertNotNil(item.link)
            XCTAssertTrue(item.draft.contains("Untrusted external description"))
        }
    }

    func testRejectionsAndPartialResults() async throws {
        let client = LinearClient { _ in XCTFail("Invalid key reached transport"); return (Data(), 401) }
        do { _ = try await client.list(key: "key\nheader", mine: true); XCTFail() }
        catch LinearClient.Failure.access {}
        for (status, data, expected) in [
            (403, Data(), LinearClient.Failure.access),
            (429, Data(), .limited),
            (400, Data(#"{"errors":[{"extensions":{"code":"RATELIMITED"}}]}"#.utf8), .limited),
            (200, Self.page(mine: true, extra: #","errors":[{"message":"sensitive provider message"}]"#), .invalid),
            (200, Self.page(mine: true, node: Self.issue + "," + Self.issue), .invalid)
        ] {
            XCTAssertThrowsError(try LinearClient.decode(data, status: status, mine: true, after: nil)) { error in
                XCTAssertEqual(error as? LinearClient.Failure, expected)
                XCTAssertFalse(error.localizedDescription.contains("sensitive provider message"))
            }
        }
        XCTAssertThrowsError(try LinearClient.decode(Self.page(mine: true), status: 200, mine: true, after: "page2"))
    }

    func testLinksAndDraftLength() throws {
        let node = Self.issue.replacingOccurrences(of: "linear.app/", with: "linear.app.example.invalid/")
            .replacingOccurrences(of: "Untrusted external description", with: String(repeating: "A", count: 10000))
        let page = try LinearClient.decode(Self.page(mine: true, node: node), status: 200, mine: true, after: nil)
        let issue = try XCTUnwrap(page.issues.first)
        XCTAssertNil(issue.link)
        XCTAssertEqual(issue.task.draft.count, 8000)
    }

    func testMigrationAndLinkDoesNotStartAgent() throws {
        let layout = CorePathLayout(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: layout.root) }
        let db = try ToolulaDatabase(layout: layout)
        _ = try WorkspaceManager(store: db, layout: layout).addProject(path: layout.root.path, kind: .folder)
        let tree = try XCTUnwrap(db.listWorktrees().first)
        let previous = AgentSession(worktreeId: tree.id, provider: .claude)
        try db.saveAgentSession(previous)
        try db.db.exec("DROP TABLE linear_sessions")
        try db.db.setUserVersion(16)
        let migrated = try ToolulaDatabase(layout: layout)
        XCTAssertEqual(try migrated.db.userVersion, 31)
        let result = try LinearClient.decode(Self.page(mine: true), status: 200, mine: true, after: nil)
        let issue = try XCTUnwrap(result.issues.first)
        let session = try migrated.newTaskSession(issue.task, worktree: tree.id, provider: .codex)
        let reopened = try ToolulaDatabase(layout: layout)
        XCTAssertEqual(try reopened.agentHistory(worktreeId: tree.id).count, 2)
        let row = try XCTUnwrap(reopened.db.query("SELECT * FROM linear_sessions").first)
        XCTAssertEqual(row.string("issue_id"), issue.id.uuidString)
        XCTAssertEqual(row.string("session_id"), session.id.uuidString)
        XCTAssertTrue(try AgentRuntime(store: reopened).active().isEmpty)
        XCTAssertTrue(try XCTUnwrap(reopened.agentSession(id: session.id, worktreeId: tree.id)).entries.isEmpty)
        try reopened.db.run("DELETE FROM agent_sessions WHERE id=?", [.text(session.id.uuidString)])
        XCTAssertTrue(try reopened.db.query("SELECT * FROM linear_sessions").isEmpty)
    }
}
