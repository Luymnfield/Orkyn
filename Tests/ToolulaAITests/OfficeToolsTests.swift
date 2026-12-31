import os
import XCTest
@testable import ToolulaAI
@testable import ToolulaCore

private final class OfficeWeb: URLProtocol {
    nonisolated(unsafe) static var seen: [String] = []
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let address = request.url!.absoluteString
        Self.seen.append("\(request.httpMethod ?? "") \(request.url!.lastPathComponent)")
        let body = address.contains("/token") ? #"{"access_token":"A"}"#
            : address.contains("/events/abc") ? #"{"id":"abc","summary":"Call","start":{"date":"2027-01-31"},"end":{"date":"2027-02-01"}}"# : "{}"
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor
final class OfficeToolsTests: XCTestCase {
    private var store: ChatStore!
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        if let home = TestProcess.home { try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true) }
        store = ChatStore(root: root)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OfficeWeb.self]
        var account = GoogleAccount(keys: try GoogleKeys(client: "1-a.apps.googleusercontent.com", secret: "GOCSPX-abcdefgh", refresh: "r"), scopes: GoogleOffice.scopes)
        account.session = URLSession(configuration: configuration)
        OfficeTools.pretended = GoogleOfficeClient(account: account)
        OfficeWeb.seen = []
    }

    override func tearDown() async throws {
        OfficeTools.pretended = nil
        store.storage.flush()
        try? FileManager.default.removeItem(at: root)
    }

    private func call(_ name: String, _ arguments: String = "{}") -> ToolCall { ToolCall(id: "1", name: name, arguments: arguments) }
    private let mail = #"{"to":["bo@example.com"],"subject":"Friday","body":"Three o'clock."}"#

    /// Asks the store and answers what it shows. Returns nil when nobody was asked.
    private func ask(_ id: UUID, _ call: ToolCall, answer: Bool) async throws -> Bool? {
        var done: Bool?
        let task = Task { done = await self.store.askApproval(id, call, "…") }
        for _ in 0..<200 where store.approvals.isEmpty && done == nil { try await Task.sleep(for: .milliseconds(5)) }
        guard let pending = store.approvals.first else { await task.value; XCTAssertEqual(done, true); return nil }
        store.answerApproval(pending.id, answer)
        await task.value
        return done
    }

    func testWhatWasTypedStaysUntilSignedIn() async throws {
        let account = OfficeAccount()
        (account.client, account.secret) = ("1-a.apps.googleusercontent.com", "GOCSPX-abcdefgh")
        await account.connect { _ in throw BotRuntime.Failure("Closed") }
        XCTAssertEqual(account.error, "Closed")
        XCTAssertEqual(account.secret, "GOCSPX-abcdefgh")
        XCTAssertFalse(account.busy)
        await account.connect { keys in var ready = keys; ready.refresh = "r"; ready.channel = "me@example.com"; return ready }
        defer { account.disconnect() }
        XCTAssertNil(account.error)
        XCTAssertEqual(account.keys?.channel, "me@example.com")
        XCTAssertEqual(account.client + account.secret, "")
    }

    func testTheSavedSignInIsReadOnceAndTheAppStaysAwake() async throws {
        let saved = try GoogleKeys(client: "1-a.apps.googleusercontent.com", secret: "GOCSPX-abcdefgh", refresh: "r", channel: "me@example.com")
        try ChatCredentials().setOffice(saved)
        let account = OfficeAccount()
        defer { account.disconnect() }
        XCTAssertTrue(account.connected)
        XCTAssertNil(account.keys)

        // macOS asks for the password and nobody answers yet.
        let answer = DispatchSemaphore(value: 0), reads = OSAllocatedUnfairLock(initialState: 0)
        let read: @Sendable () -> GoogleKeys? = { reads.withLock { $0 += 1 }; answer.wait(); return saved }
        let first = Task { await account.load(read) }, second = Task { await account.load(read) }
        for _ in 0..<200 where reads.withLock({ $0 }) == 0 { try await Task.sleep(for: .milliseconds(5)) }
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertNil(account.keys)
        answer.signal()
        let found = await [first.value, second.value]
        XCTAssertEqual(found, [saved, saved])
        XCTAssertEqual(reads.withLock { $0 }, 1)
    }

    func testARefusedReadStaysConnectedAndCanBeTriedAgain() async throws {
        let saved = try GoogleKeys(client: "1-a.apps.googleusercontent.com", secret: "GOCSPX-abcdefgh", refresh: "r", channel: "me@example.com")
        try ChatCredentials().setOffice(saved)
        let account = OfficeAccount()
        defer { account.disconnect() }
        let refused = await account.load { nil }
        XCTAssertNil(refused)
        XCTAssertTrue(account.connected && account.locked)
        let again = await account.load()
        XCTAssertEqual(again, saved)
        XCTAssertFalse(account.locked)
    }

    func testReadingAsksOnceAndSendingEveryTime() async throws {
        var conversation = Conversation(model: "main")
        conversation.autoApprove = true
        store.conversations = [conversation]
        let id = conversation.id
        let shell = try await ask(id, call("run_shell"), answer: false)
        XCTAssertNil(shell, "allowed for the conversation")
        let refused = try await ask(id, call("mail_search"), answer: false)
        XCTAssertEqual(refused, false)
        XCTAssertNil(store.conversations[0].office)
        let first = try await ask(id, call("mail_search"), answer: true)
        XCTAssertEqual(first, true)
        let second = try await ask(id, call("mail_read"), answer: false)
        XCTAssertNil(second, "one yes is enough for reading")
        for name in OfficeTools.asking.sorted() + ["mail_send", "run_shell"] {
            let answer = try await ask(id, call(name), answer: false)
            XCTAssertEqual(answer, false, "\(name) has to ask, also after an earlier yes")
        }
    }

    func testNothingLeavesWithoutAYes() async throws {
        var asked: [String] = [], allow = false
        let context = ToolContext(workDir: root, approve: { _, text in asked.append(text); return allow }, photoStore: nil)
        _ = await Tools.run(call("mail_send", mail), ctx: context)
        XCTAssertEqual(OfficeWeb.seen, [])
        XCTAssertTrue(asked[0].contains("bo@example.com") && asked[0].contains("Friday") && asked[0].contains("Three o'clock."))
        _ = await Tools.run(call("calendar_delete", #"{"event_id":"abc"}"#), ctx: context)
        _ = await Tools.run(call("calendar_save", #"{"event_id":"abc","title":"Moved"}"#), ctx: context)
        XCTAssertFalse(OfficeWeb.seen.contains { $0.hasPrefix("DELETE") || $0.hasPrefix("PATCH") })
        XCTAssertTrue(asked[2].contains("Call") && asked[2].contains("Moved"), "shows before and after")
        allow = true
        _ = await Tools.run(call("mail_send", mail), ctx: context)
        XCTAssertEqual(OfficeWeb.seen.last, "POST send")
    }

    func testUnattendedAutomationsNeverGetMail() async {
        func names(_ list: [[String: Any]]) -> Set<String> { Set(list.compactMap { ($0["function"] as? [String: Any])?["name"] as? String }) }
        XCTAssertTrue(names(Tools.definitions(photo: false)).isSuperset(of: OfficeTools.names))
        XCTAssertTrue(names(Tools.definitions(photo: false, automation: true)).isDisjoint(with: OfficeTools.names))
        OfficeTools.pretended = nil
        XCTAssertTrue(names(OfficeTools.definitions()).isEmpty, "not connected")
    }
}
