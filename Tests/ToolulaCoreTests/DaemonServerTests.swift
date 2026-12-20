import Foundation
import XCTest
@testable import ToolulaCore

final class DaemonServerTests: XCTestCase {
    private var layout: CorePathLayout!
    private var db: ToolulaDatabase!
    private var server: PelorusDaemonServer!
    private var base: String!

    override func setUpWithError() throws {
        layout = CorePathLayout(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        db = try ToolulaDatabase(layout: layout)
        server = PelorusDaemonServer(db: db, layout: layout, port: 0)
        base = try server.start().baseURLString
    }

    override func tearDownWithError() throws {
        server?.stop()
        server = nil
        db = nil
        try FileManager.default.removeItem(at: layout.root)
    }

    @discardableResult
    private func request(_ path: String, _ body: String? = nil, status: Int = 200, origin: String? = nil) async throws -> Data {
        var request = URLRequest(url: try XCTUnwrap(URL(string: base + path)), timeoutInterval: 4)
        if let body {
            request.httpMethod = "POST"
            request.httpBody = Data(body.utf8)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if let origin { request.setValue(origin, forHTTPHeaderField: "Origin") }
        let (data, response) = try await URLSession.shared.data(for: request)
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        XCTAssertEqual(http.statusCode, status, "\(path) \(String(decoding: data, as: UTF8.self))")
        XCTAssertNil(http.value(forHTTPHeaderField: "Access-Control-Allow-Origin"))
        return data
    }

    func testUpgradeFromVersionFourKeepsBots() throws {
        server.stop()
        let bot = BotRecord(name: "Existing", role: "Test", preamble: "Keep me")
        try db.upsertBot(bot)
        try db.db.exec("DROP TABLE connector_events;")
        try db.db.setUserVersion(4)
        let upgraded = try ToolulaDatabase(layout: layout)
        XCTAssertEqual(try upgraded.db.userVersion, 23)
        XCTAssertEqual(try upgraded.getBot(selector: bot.id)?.preamble, "Keep me")
        XCTAssertTrue(try upgraded.listConnectorEvents().isEmpty)
    }

    func testOutboundURLsStayPrivateAndDoNotMatchInboundEvents() async throws {
        let target = "https://hooks.example.org/api/private-token"
        let bot = BotRecord(name: "Notify", role: "", preamble: "",
                            connectors: [.init(kind: .webhook, target: target)])
        try db.upsertBot(bot)
        let payload = try await request("/v1/bots")
        let json = String(decoding: payload, as: UTF8.self)
        XCTAssertTrue(json.contains("hooks.example.org"))
        XCTAssertFalse(json.contains("private-token"))
        XCTAssertEqual(try db.getBot(selector: bot.id)?.connectors.first?.target, target)
        try await request("/v1/webhooks/webhook", "{\"target\":\"\(target)\"}")
        XCTAssertTrue(try db.listBotRuns().isEmpty)
    }

    func testLocalOnlyDiscoveryAndRestart() async throws {
        XCTAssertThrowsError(try PelorusDaemonServer(db: db, layout: layout, host: "invalid", port: 0).start())
        XCTAssertThrowsError(try PelorusDaemonServer(db: db, layout: layout, host: "0.0.0.0", port: 0).start())
        XCTAssertEqual(try server.start().baseURLString, base)
        try await request("/v1/bots", status: 403, origin: "https://example.org")
        server.stop()
        XCTAssertNil(PelorusDaemonServer.readRunningDescriptor(layout: layout))
        XCTAssertEqual(server.sseClientCount, 0)
        base = try server.start().baseURLString
        XCTAssertEqual(PelorusDaemonServer.readRunningDescriptor(layout: layout)?.baseURLString, base)
        for path in ["/health", "/v1/status", "/v1/projects", "/v1/worktrees?project_id=missing", "/v1/fleet/runs", "/v1/bots/runs"] {
            try await request(path)
        }
        try await request("/missing", status: 404)
    }

    func testMalformedRequestsAndMailboxDecisions() async throws {
        let mail = MailboxMessage(runId: "test", fromName: "Agent", kind: .approval, title: "Test", body: "Request")
        try db.addMailboxMessage(mail)
        let path = "/v1/fleet/mailbox/\(mail.id)/resolve"
        for body in ["{", "{}", #"{"approved":1}"#, #"{"approved":"yes"}"#] {
            try await request(path, body, status: 400)
        }
        XCTAssertEqual(try db.listMailboxMessages(unresolvedOnly: true).count, 1)
        try await request(path, #"{"approved":false,"note":"hold"}"#)
        try await request(path, #"{"approved":true}"#, status: 404)
        XCTAssertEqual(try db.listMailboxMessages().first?.resolution, "denied: hold")
        try await request("/v1/webhooks/unknown", "{}", status: 400)
        for body in ["", "null", "[]", "{", "{}", #"{"kind":"typo"}"#] {
            try await request("/v1/connectors/ingest", body, status: 400)
        }
        XCTAssertTrue(try db.listConnectorEvents().isEmpty)
    }

    func testExactBindingAndSingleQueueClaim() async throws {
        let binding = BotConnectorBinding(kind: .github, target: "owner/repo")
        let bot = BotRecord(name: "Review", role: "", preamble: "", connectors: [binding, binding])
        var paused = BotRecord(name: "Paused", role: "", preamble: "", enabled: false, connectors: [binding])
        try db.upsertBot(bot)
        try db.upsertBot(paused)
        try await request("/v1/bots/\(paused.id)/trigger", "{}", status: 409)
        try await request("/v1/bots/\(bot.id)/trigger", "bad", status: 400)
        try await request("/v1/webhooks/github", #"{"target":"owner/repo-other"}"#)
        try await request("/v1/webhooks/github", #"{"target":"repo"}"#)
        XCTAssertTrue(try db.listBotRuns().isEmpty)
        paused.enabled = true
        paused.connectors[0].enabled = false
        try db.upsertBot(paused)
        try await request("/v1/connectors/ingest", #"{"kind":"github","target":"OWNER/REPO","event":"push","summary":"你好"}"#)
        let runs = try db.listBotRuns()
        XCTAssertEqual(runs.count, 1)
        let run = try XCTUnwrap(runs.first)
        XCTAssertEqual(run.botId, bot.id)
        XCTAssertEqual(run.summary, "[push] 你好")
        XCTAssertTrue(try db.claimQueuedBotRun(run))
        XCTAssertFalse(try db.claimQueuedBotRun(run))
        XCTAssertEqual(try db.listBotRuns().first?.status, .running)
        let reopened = try ToolulaDatabase(layout: layout)
        XCTAssertEqual(try reopened.listConnectorEvents(limit: 1).map(\.matchedBotIds), [[bot.id]])
    }

    func testFailedEventWriteRollsBackQueue() async throws {
        let bot = BotRecord(name: "Review", role: "", preamble: "", connectors: [.init(kind: .webhook, target: "")])
        try db.upsertBot(bot)
        try db.db.exec("CREATE TRIGGER reject_event BEFORE INSERT ON connector_events BEGIN SELECT RAISE(ABORT, 'test'); END;")
        try await request("/v1/webhooks/webhook", #"{"summary":"retry"}"#, status: 500)
        XCTAssertTrue(try db.listBotRuns().isEmpty)
        XCTAssertNil(try db.getBot(selector: bot.id)?.lastRunAt)
    }

    func testConnectorPayloadsAndHistory() async throws {
        try await request("/v1/webhooks/slack", #"{"event":{"channel":"general","type":"message","text":"hello"}}"#)
        try await request("/v1/webhooks/linear", #"{"type":"Issue","action":"create","data":{"team":{"key":"TEAM"},"title":"Fix"}}"#)
        try await request("/v1/webhooks/discord", #"{"channel_id":"123","content":"ping"}"#)
        try await request("/v1/webhooks/webhook", #"{"target":"test","event":"build","message":"done"}"#)
        let data = try await request("/v1/connectors/events?limit=3")
        struct Events: Decodable { let result: [ConnectorEventRecord] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let events = try decoder.decode(Events.self, from: data).result
        XCTAssertEqual(events.map(\.target), ["test", "123", "TEAM"])
        XCTAssertEqual(events.map(\.eventName), ["build", "message", "Issue.create"])
        XCTAssertEqual(try db.listConnectorEvents().last?.summary, "hello")
    }

    func testSSEBroadcastAndDisconnect() async throws {
        let url = try XCTUnwrap(URL(string: base + "/v1/events"))
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (stream, _) = try await session.bytes(for: URLRequest(url: url, timeoutInterval: 4))
        var lines = stream.lines.makeAsyncIterator()
        let greeting = try await lines.next()
        XCTAssertEqual(greeting, "event: connected")
        _ = try await lines.next()
        let (second, _) = try await session.bytes(for: URLRequest(url: url, timeoutInterval: 4))
        XCTAssertEqual(server.sseClientCount, 2)
        try await request("/v1/webhooks/slack", #"{"target":"general","summary":"hello"}"#)
        let event = try await lines.next()
        XCTAssertEqual(event, "event: connector.event")
        let data = try await lines.next()
        let record = try XCTUnwrap(db.listConnectorEvents().first)
        XCTAssertTrue(data?.contains(record.id) == true)
        second.task.cancel()
        stream.task.cancel()
        for _ in 0..<100 where server.sseClientCount > 0 {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(server.sseClientCount, 0)
    }
}
