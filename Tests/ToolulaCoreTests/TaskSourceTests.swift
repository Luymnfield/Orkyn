import Foundation
import XCTest
@testable import ToolulaCore

final class TaskSourceTests: XCTestCase {
    private static let gitlab = Data(#"""
    [{"id":211,"iid":12,"title":"Faster imports","description":"Outside text","state":"opened",
      "web_url":"https://git.example.com/studio/shelf/-/work_items/12","assignees":[{"name":"Alex"}],
      "references":{"short":"#12","relative":"#12","full":"studio/shelf#12"}}]
    """#.utf8)
    private static let jira = Data(#"""
    {"issues":[{"id":"10001","key":"PIC-7","fields":{"summary":"Faster imports","status":{"name":"In Progress"},
      "assignee":null,"project":{"name":"Shelf"},"description":{"type":"doc","version":1,"content":[
        {"type":"heading","attrs":{"level":3},"content":[{"type":"text","text":"Goal"}]},
        {"type":"paragraph","content":[{"type":"text","text":"Use "},{"type":"text","text":"index","marks":[{"type":"code"}]},
          {"type":"hardBreak"},{"type":"text","text":"docs","marks":[{"type":"link","attrs":{"href":"https://example.com"}}]}]},
        {"type":"bulletList","content":[
          {"type":"listItem","content":[{"type":"paragraph","content":[{"type":"text","text":"One"}]},
            {"type":"orderedList","content":[{"type":"listItem","content":[{"type":"paragraph","content":[{"type":"text","text":"Inner"}]}]}]}]},
          {"type":"listItem","content":[{"type":"paragraph","content":[{"type":"mention","attrs":{"text":"@Kim"}}]}]}]},
        {"type":"codeBlock","attrs":{"language":"sh"},"content":[{"type":"text","text":"swift test"}]}]}}}],
     "nextPageToken":"b+c=","isLast":false}
    """#.utf8)

    func testAddresses() {
        for text in ["acme", " ACME.atlassian.net ", "https://acme.atlassian.net/jira/software/projects/PIC"] {
            XCTAssertEqual(TaskSource.jira.site(text)?.absoluteString, "https://acme.atlassian.net", text)
        }
        for text in ["", "acme.example.com", "http://acme.atlassian.net", "acme.atlassian.net.evil.com", "https://me:pw@acme.atlassian.net",
                     "evil.com/acme.atlassian.net", "evil.com#.atlassian.net", "https://acme.atlassian.net:8443"] {
            XCTAssertNil(TaskSource.jira.site(text), text)
        }
        XCTAssertEqual(TaskSource.gitlab.site("")?.absoluteString, "https://gitlab.com")
        XCTAssertEqual(TaskSource.gitlab.site("git.example.com:8443/studio/shelf")?.absoluteString, "https://git.example.com:8443")
        XCTAssertNil(TaskSource.gitlab.site("http://git.example.com"))
        XCTAssertNil(TaskSource.gitlab.site("two words"))
    }

    func testGitLab() async throws {
        let client = TaskClient(.gitlab) { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.url?.host, "git.example.com")
            XCTAssertEqual(request.value(forHTTPHeaderField: "PRIVATE-TOKEN"), "test-only")
            XCTAssertFalse(request.url!.absoluteString.contains("test-only"))
            if request.url?.path == "/api/v4/user" { return .init(data: Data(#"{"name":"Alex","username":"a"}"#.utf8)) }
            XCTAssertEqual(request.url?.path, "/api/v4/issues")
            XCTAssertTrue(request.url!.query!.contains("scope=created_by_me"))
            XCTAssertTrue(request.url!.query!.contains("page=2"))
            return .init(data: Self.gitlab, next: "3")
        }
        let site = try XCTUnwrap(TaskSource.gitlab.site("git.example.com"))
        let page = try await client.list(TaskAccount(site: site, token: "test-only"), mine: false, after: "2")
        XCTAssertEqual(page.account, "Alex")
        XCTAssertEqual(page.next, "3")
        let issue = try XCTUnwrap(page.issues.first)
        XCTAssertEqual(issue.id, "gitlab:git.example.com:211")
        XCTAssertEqual(issue.identifier, "shelf#12")
        XCTAssertEqual(issue.group, "studio/shelf")
        XCTAssertNotNil(issue.link)
        XCTAssertTrue(issue.matches("shelf alex"))
        XCTAssertTrue(issue.draft.contains("Outside text"))
    }

    func testJira() async throws {
        let client = TaskClient(.jira) { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"),
                           "Basic " + Data("a@example.com:test-only".utf8).base64EncodedString())
            if request.url?.path == "/rest/api/3/myself" { return .init(data: Data(#"{"displayName":"Alex"}"#.utf8)) }
            XCTAssertEqual(request.url?.path, "/rest/api/3/search/jql")
            let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
            XCTAssertEqual(items.first { $0.name == "jql" }?.value, "assignee = currentUser() AND statusCategory != Done ORDER BY updated DESC")
            XCTAssertTrue(request.url!.absoluteString.contains("nextPageToken=a%2Bb"))
            return .init(data: Self.jira)
        }
        let site = try XCTUnwrap(TaskSource.jira.site("acme"))
        let page = try await client.list(TaskAccount(site: site, email: "a@example.com", token: "test-only"), mine: true, after: "a+b")
        XCTAssertEqual(page.next, "b+c=")
        let issue = try XCTUnwrap(page.issues.first)
        XCTAssertEqual(issue.id, "jira:acme.atlassian.net:10001")
        XCTAssertEqual(issue.link?.absoluteString, "https://acme.atlassian.net/browse/PIC-7")
        XCTAssertEqual(issue.state, "In Progress")
        XCTAssertEqual(issue.body, """
        ### Goal

        Use `index`
        [docs](https://example.com)

        - One
          1. Inner
        - @Kim

        ```sh
        swift test
        ```
        """)
        // A repeated page token would otherwise page forever.
        XCTAssertNil(try TaskClient.decode(.jira, site: site, person: .init(data: Data(#"{"displayName":"A"}"#.utf8)),
                                           list: .init(data: Self.jira), after: "b+c=").next)
    }

    func testFailures() async throws {
        let site = try XCTUnwrap(TaskSource.jira.site("acme"))
        for (status, data, expected) in [(401, Data(), TaskClient.Failure.access(.jira)), (429, Data(), .limited(.jira)),
                                         (302, Data(), .site(.jira)), (404, Data(), .site(.jira)), (500, Data(), .invalid(.jira)),
                                         (200, Data("<html>secret page</html>".utf8), .site(.jira))] {
            let client = TaskClient(.jira) { _ in .init(data: data, status: status) }
            do { _ = try await client.list(TaskAccount(site: site, email: "a@example.com", token: "x"), mine: true); XCTFail() }
            catch let error as TaskClient.Failure { XCTAssertEqual(error, expected) }
        }
        let silent = TaskClient(.jira) { _ in XCTFail("Must not be sent"); return .init() }
        for account in [TaskAccount(site: site, email: "a", token: "key\nheader"),
                        TaskAccount(site: URL(string: "https://evil.example")!, email: "a", token: "x")] {
            do { _ = try await silent.list(account, mine: true); XCTFail() } catch is TaskClient.Failure {}
        }
    }

    /// The real servers, without an account: they must answer the way the client expects.
    func testRealServersRefuseAWrongKey() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["ORKYN_LIVE_TASKS"] == "1")
        do {
            _ = try await TaskClient(.gitlab).list(TaskAccount(site: TaskSource.gitlab.site("")!, token: "wrong"), mine: true)
            XCTFail()
        } catch let error as TaskClient.Failure { XCTAssertEqual(error, .access(.gitlab)) }
        // Issues of a public project have the same form as the account's own.
        let site = TaskSource.gitlab.site("")!
        let url = URL(string: "https://gitlab.com/api/v4/projects/278964/issues?state=opened&per_page=25")!
        let (data, _) = try await URLSession.shared.data(from: url)
        let page = try TaskClient.decode(.gitlab, site: site, person: .init(data: Data(#"{"name":"A"}"#.utf8)), list: .init(data: data), after: nil)
        XCTAssertEqual(page.issues.count, 25)
        XCTAssertTrue(page.issues.allSatisfy { $0.link != nil && $0.group == "gitlab-org/gitlab" })
        do {
            _ = try await TaskClient(.jira).list(TaskAccount(site: TaskSource.jira.site("jira")!, email: "a@example.com", token: "wrong"), mine: true)
            XCTFail()
        } catch let error as TaskClient.Failure { print("Jira:", error) }
    }
}
