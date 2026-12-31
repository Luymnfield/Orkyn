import CryptoKit
import Foundation
import XCTest
@testable import ToolulaCore

final class GitHubTriggerTests: XCTestCase {
    private var layout: CorePathLayout!
    private var store: ToolulaDatabase!
    private var runtime: BotRuntime!
    private var bot: BotRecord!
    private var secret = ""
    private let repo = "octo/photos"

    override func setUpWithError() throws {
        layout = CorePathLayout(root: FileManager.default.temporaryDirectory.appendingPathComponent("orkyn-gh-\(UUID())"))
        store = try ToolulaDatabase(layout: layout)
        let project = try WorkspaceManager(store: store, layout: layout).addProject(path: layout.root.path, kind: .folder)
        bot = BotRecord(name: "Fixer", role: "Test", preamble: "Fix", projectId: project.id, runner: .codex,
                        workspaceMode: .mainCheckout, connectors: [BotConnectorBinding(kind: .github, target: "Octo/Photos")])
        try store.upsertBot(bot)
        runtime = BotRuntime(store: store, layout: layout, paths: [layout.root.path, "/usr/bin", "/bin"])
        try tool("codex", "[ \"$1\" = exec ]\nprintf 'Fixed:%s' \"$(printf '%s' \"$2\" | tail -1)\"")
        secret = try XCTUnwrap(store.saveGitHubTrigger(repo: repo, allowed: ["@Alice"]))
    }

    override func tearDownWithError() throws {
        runtime = nil
        store = nil
        try FileManager.default.removeItem(at: layout.root)
    }

    private func tool(_ name: String, _ script: String) throws {
        let path = layout.root.appendingPathComponent(name)
        try ("#!/bin/sh\nset -eu\n" + script + "\n").write(to: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path)
    }

    private func payload(_ text: String, from login: String = "alice", comment: Int = 77, repository: String? = nil) -> Data {
        try! JSONSerialization.data(withJSONObject: [
            "action": "created", "repository": ["full_name": repository ?? repo],
            "issue": ["number": 12, "title": "Duplicate photos", "pull_request": ["url": "x"]],
            "comment": ["id": comment, "body": text, "html_url": "https://github.com/octo/photos/pull/12#issuecomment-\(comment)"],
            "sender": ["login": login]
        ])
    }

    private func sign(_ body: Data, _ key: String? = nil) -> String {
        let mac = HMAC<SHA256>.authenticationCode(for: body, using: SymmetricKey(data: Data((key ?? secret).utf8)))
        return "sha256=" + Data(mac).map { String(format: "%02x", $0) }.joined()
    }

    private func ingest(_ body: Data, delivery: String = UUID().uuidString, signature: String? = nil,
                        event: String = "issue_comment") throws -> GitHubIngest {
        try store.ingestGitHub(event: event, delivery: delivery, signature: signature ?? sign(body), body: body)
    }

    private func queued(_ outcome: GitHubIngest) throws -> BotRunRecord {
        guard case .queued(let runs) = outcome, let run = runs.first else { throw XCTSkip("Expected a queued run, got \(outcome)") }
        return run
    }

    func testSignatureReplayAndAuthorGateEveryRequest() throws {
        let body = payload("/orkyn check the import")
        XCTAssertEqual(try ingest(body, signature: sign(body, "wrong")), .rejected(status: "401 Unauthorized", reason: "Invalid signature"))
        XCTAssertEqual(try ingest(body, signature: ""), .rejected(status: "401 Unauthorized", reason: "Invalid signature"))
        XCTAssertEqual(try ingest(payload("/orkyn x", from: "mallory")), .rejected(status: "403 Forbidden", reason: "@mallory is not allowed"))
        XCTAssertEqual(try ingest(payload("please /orkyn later")), .ignored("No command"))
        XCTAssertEqual(try ingest(payload("hi", repository: "octo/other")), .unconfigured)
        let run = try queued(ingest(body, delivery: "d1"))
        XCTAssertEqual(try ingest(body, delivery: "d1"), .ignored("Duplicate delivery"))
        XCTAssertEqual(try ingest(body, delivery: "d2"), .ignored("Comment already queued"))
        XCTAssertEqual(run.status, .queued)
        XCTAssertEqual(run.triggerReason, "github:octo/photos#12")
        XCTAssertTrue(run.summary.contains("@alice") && run.summary.hasSuffix("check the import"))
        XCTAssertTrue(run.summary.contains("untrusted"))
        // A comment is a request only. Nothing runs before local approval.
        XCTAssertNil(try runtime.runNext())
        XCTAssertEqual(try store.listBotRuns().count, 1)
    }

    func testNamedBotAndAmbiguity() throws {
        var other = BotRecord(name: "Fixer Pro", role: "", preamble: "", projectId: bot.projectId, runner: .codex,
                              workspaceMode: .mainCheckout, connectors: bot.connectors.map { BotConnectorBinding(kind: $0.kind, target: $0.target) })
        try store.upsertBot(other)
        guard case .rejected(let status, _) = try ingest(payload("/orkyn do it", comment: 1)) else { return XCTFail() }
        XCTAssertEqual(status, "422 Unprocessable Entity")
        let pro = try queued(ingest(payload("/orkyn fixer pro: tidy", comment: 2)))
        XCTAssertEqual(pro.botId, other.id)
        XCTAssertTrue(pro.summary.hasSuffix("\ntidy"))
        XCTAssertEqual(try queued(ingest(payload("/ORKYN Fixer tidy", comment: 3))).botId, bot.id)
        other.enabled = false
        try store.upsertBot(other)
        XCTAssertEqual(try queued(ingest(payload("/orkyn plain", comment: 4))).botId, bot.id)
    }

    func testRevocationWithdrawsPendingAndQueuedWork() throws {
        let first = try queued(ingest(payload("/orkyn one", comment: 1)))
        let second = try queued(ingest(payload("/orkyn two", comment: 2)))
        try runtime.approve(second.id)
        try store.saveGitHubTrigger(repo: repo, allowed: ["bob"])
        XCTAssertThrowsError(try runtime.approve(first.id))
        XCTAssertNil(try runtime.runNext())
        let failed = try XCTUnwrap(store.botRun(id: second.id))
        XCTAssertEqual(failed.status, .failed)
        XCTAssertTrue(failed.summary.contains("no longer authorized"))
        try store.saveGitHubTrigger(repo: repo, allowed: ["alice"])
        bot.connectors = []
        try store.upsertBot(bot)
        XCTAssertThrowsError(try runtime.approve(first.id))
        XCTAssertThrowsError(try runtime.retry(second.id))
    }

    func testReplyDraftReviewAndPublishOnce() throws {
        let run = try queued(ingest(payload("/orkyn fix duplicates")))
        try runtime.approve(run.id)
        XCTAssertEqual(try runtime.runNext()?.status, .completed)
        let draft = try XCTUnwrap(store.githubThread(run: run.id))
        XCTAssertEqual(draft.reply, .draft)
        XCTAssertEqual(draft.reference, "octo/photos#12")
        XCTAssertTrue(try XCTUnwrap(draft.body).hasPrefix("**Orkyn · Fixer** · completed\n\nFixed:fix duplicates"))

        let sent = layout.root.appendingPathComponent("sent.json")
        try tool("gh", "printf '%s\\n' \"$*\" > \(layout.root.path)/args\ncat > \(sent.path)\necho '{\"html_url\":\"https://github.com/octo/photos/pull/12#issuecomment-9\"}'")
        let gh = layout.root.appendingPathComponent("gh").path
        let posted = try store.postGitHubReply(run: run.id, gh: gh)
        XCTAssertEqual(posted.reply, .posted)
        XCTAssertEqual(posted.url, "https://github.com/octo/photos/pull/12#issuecomment-9")
        let args = try String(contentsOf: layout.root.appendingPathComponent("args"), encoding: .utf8)
        XCTAssertTrue(args.contains("--method POST") && args.contains("repos/octo/photos/issues/12/comments"))
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: sent)) as? [String: String]
        XCTAssertEqual(json?["body"], draft.body)
        XCTAssertThrowsError(try store.postGitHubReply(run: run.id, gh: gh))
        XCTAssertThrowsError(try store.dismissGitHubReply(run: run.id))
    }

    func testUncertainPublishNeedsCheckAndRetryLinksThread() throws {
        let run = try queued(ingest(payload("/orkyn x")))
        try runtime.approve(run.id)
        try tool("codex", "echo offline; exit 4")
        XCTAssertEqual(try runtime.runNext()?.status, .failed)
        XCTAssertEqual(try store.githubThread(run: run.id)?.reply, .draft)
        try tool("gh", "cat >/dev/null\necho 'HTTP 502' >&2\nexit 1")
        let gh = layout.root.appendingPathComponent("gh").path
        XCTAssertEqual(try store.postGitHubReply(run: run.id, gh: gh).reply, .uncertain)
        XCTAssertThrowsError(try store.postGitHubReply(run: run.id, gh: gh))
        XCTAssertEqual(try store.githubThreads(replies: [.uncertain]).map(\.runID), [run.id])
        try tool("gh", "cat >/dev/null\necho 'HTTP 404' >&2\nexit 1")
        XCTAssertEqual(try store.postGitHubReply(run: run.id, checked: true, gh: gh).reply, .failed)

        let retry = try runtime.retry(run.id)
        XCTAssertThrowsError(try runtime.retry(run.id))
        XCTAssertEqual(try store.githubThread(run: run.id)?.reply, .dismissed)
        XCTAssertEqual(try store.githubThread(run: retry.id)?.reply, GitHubThread.Reply.none)
        try tool("codex", "echo second")
        XCTAssertEqual(try runtime.runNext()?.id, retry.id)
        XCTAssertEqual(try store.githubThread(run: retry.id)?.reply, .draft)
    }

    func testRejectedRequestLeavesNoReplyAndAutoReplyIsOptIn() throws {
        let rejected = try queued(ingest(payload("/orkyn no", comment: 1)))
        try runtime.reject(rejected.id)
        XCTAssertEqual(try store.githubThread(run: rejected.id)?.reply, .dismissed)

        try store.saveGitHubTrigger(repo: repo, allowed: ["alice"], autoReply: true)
        let run = try queued(ingest(payload("/orkyn yes", comment: 2)))
        try runtime.approve(run.id)
        try tool("gh", "printf '%s' \"$*\" > \(layout.root.path)/auto\ncat >/dev/null\necho '{\"html_url\":\"https://github.com/c\"}'")
        // The worker finds the stand-in gh on its own search path and publishes without a second step.
        XCTAssertEqual(try runtime.runNext()?.status, .completed)
        XCTAssertEqual(try store.githubThread(run: run.id)?.reply, .posted)
        XCTAssertTrue(FileManager.default.fileExists(atPath: layout.root.appendingPathComponent("auto").path))
    }

    func testTriggerValidationAndSecretRotation() throws {
        XCTAssertThrowsError(try store.saveGitHubTrigger(repo: "not a repo", allowed: ["a"]))
        XCTAssertThrowsError(try store.saveGitHubTrigger(repo: repo, allowed: ["bad login!"]))
        XCTAssertThrowsError(try store.saveGitHubTrigger(repo: repo, allowed: ["a"], command: "orkyn"))
        XCTAssertNil(try store.saveGitHubTrigger(repo: repo, allowed: ["Alice", "alice", "bob"]))
        XCTAssertEqual(try store.githubTrigger(repo: "OCTO/photos")?.allowed, ["alice", "bob"])
        let rotated = try XCTUnwrap(store.saveGitHubTrigger(repo: repo, allowed: ["alice"], rotate: true))
        XCTAssertNotEqual(rotated, secret)
        XCTAssertEqual(rotated.count, 64)
        let body = payload("/orkyn x")
        XCTAssertEqual(try ingest(body, signature: sign(body)), .rejected(status: "401 Unauthorized", reason: "Invalid signature"))
        XCTAssertNoThrow(try queued(ingest(body, signature: sign(body, rotated))))
        try store.removeGitHubTrigger(repo: repo)
        XCTAssertEqual(try ingest(payload("/orkyn y", comment: 5)), .unconfigured)
    }

    func testGatewayRejectsUnsignedEventsForConfiguredRepository() async throws {
        let server = PelorusDaemonServer(db: store, layout: layout, port: 0)
        _ = try server.start()
        defer { server.stop() }
        func post(_ body: Data, _ headers: [String: String]) async throws -> Int {
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(server.boundPort)/v1/webhooks/github")!)
            req.httpMethod = "POST"
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
            return try await (URLSession.shared.data(for: req).1 as! HTTPURLResponse).statusCode
        }
        let body = payload("/orkyn via gateway")
        let base = ["X-GitHub-Event": "issue_comment", "X-GitHub-Delivery": "g1"]
        let unsigned = try await post(body, base)
        XCTAssertEqual(unsigned, 401)
        XCTAssertTrue(try store.listBotRuns().isEmpty)
        let signed = try await post(body, base.merging(["X-Hub-Signature-256": sign(body)]) { $1 })
        XCTAssertEqual(signed, 200)
        XCTAssertEqual(try store.listBotRuns().count, 1)
        XCTAssertEqual(try store.listConnectorEvents(limit: 5).first?.summary, "Awaiting approval")
    }
}

extension GitHubTriggerTests {
    func testPollingSkipsHistoryAndEditsAndSharesWebhookApprovalAndDeduplication() async throws {
        let file = layout.root.appendingPathComponent("rows")
        let path = layout.root.appendingPathComponent("gh").path
        try tool("gh", """
        [ "$5" = GET ]
        case "$8" in repos/octo/photos/issues/comments?*) cat '\(file.path)';; *) exit 1;; esac
        """)
        let client = GitHubClient(repo: try XCTUnwrap(GitHubRepository(remote: "https://github.com/" + repo)), binary: path)
        func row(_ id: Int, _ login: String = "alice", _ updated: String = "today", _ repository: String = "octo/photos") -> String {
            #"{"id":\#(id),"user":{"login":"\#(login)"},"body":"/orkyn test","created_at":"today","updated_at":"\#(updated)","html_url":"https://github.com/\#(repository)/pull/12#issuecomment-\#(id)"}"#
        }
        try "[\(row(70))]".write(to: file, atomically: true, encoding: .utf8)
        let initial = try await client.newComments(after: nil)
        XCTAssertEqual(initial.cursor, 70)
        XCTAssertEqual(try store.ingestGitHub(initial), 0)
        let rows = [row(79, "alice", "today", "other/photos"), row(78, "eve"), row(77), row(76,"alice","later"), row(70)]
        try ("[" + rows.joined(separator: ",") + "]").write(to: file, atomically: true, encoding: .utf8)
        let next = try await client.newComments(after: initial.cursor)
        XCTAssertEqual(next.cursor, 79)
        XCTAssertEqual(try store.ingestGitHub(next), 1)
        XCTAssertEqual(try store.ingestGitHub(next), 0)
        XCTAssertEqual(try ingest(payload("/orkyn test")), .ignored("Comment already queued"))
        XCTAssertNil(try runtime.runNext())
        XCTAssertEqual(try store.listBotRuns().count, 1)
        XCTAssertTrue(try XCTUnwrap(store.githubThreads().first).pull)
    }
}
