import XCTest
@testable import ToolulaCore

/// Answers requests from a list and remembers them. Nothing reaches the network.
private final class OfficeStub: URLProtocol {
    nonisolated(unsafe) static var answers: [(match: String, status: Int, body: String)] = []
    nonisolated(unsafe) static var seen: [(line: String, auth: String, json: [String: Any])] = []
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open(); var buffer = [UInt8](repeating: 0, count: 65_536)
            while case let n = stream.read(&buffer, maxLength: buffer.count), n > 0 { body.append(contentsOf: buffer[..<n]) }
            stream.close()
        }
        let line = "\(request.httpMethod ?? "") \(request.url!.absoluteString)"
        Self.seen.append((line, request.value(forHTTPHeaderField: "Authorization") ?? "", (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]))
        guard let i = Self.answers.firstIndex(where: { line.contains($0.match) }) else { client?.urlProtocol(self, didFailWithError: URLError(.timedOut)); return }
        let answer = Self.answers.remove(at: i)
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: answer.status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(answer.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class GoogleOfficeTests: XCTestCase {
    private var account: GoogleAccount!
    private var client: GoogleOfficeClient!

    override func setUpWithError() throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OfficeStub.self]
        account = GoogleAccount(keys: try GoogleKeys(client: "1-a.apps.googleusercontent.com", secret: "GOCSPX-abcdefgh", refresh: "r"), scopes: GoogleOffice.scopes)
        account.session = URLSession(configuration: configuration)
        client = GoogleOfficeClient(account: account)
        OfficeStub.answers = [("/token", 200, #"{"access_token":"A"}"#)]
        OfficeStub.seen = []
    }

    private func b64(_ text: String) -> String { GoogleOfficeClient.encode(Data(text.utf8)) }

    func testDraftsStayOutUnlessNamed() {
        XCTAssertEqual(GoogleOfficeClient.withoutDrafts("newer_than:1d"), "newer_than:1d -in:drafts")
        XCTAssertEqual(GoogleOfficeClient.withoutDrafts("subject:draft"), "subject:draft -in:drafts")
        XCTAssertEqual(GoogleOfficeClient.withoutDrafts(""), "-in:drafts")
        for named in ["in:drafts from:me", "is:draft", "label:Drafts", "a -in:draft"] { XCTAssertEqual(GoogleOfficeClient.withoutDrafts(named), named) }
    }

    func testSearchAndRead() throws {
        OfficeStub.answers += [("messages?q=is%3Aunread%20from%3Aanna", 200, #"{"messages":[{"id":"aaaaaa1"}]}"#),
                               ("messages/aaaaaa1?format=metadata", 200, #"{"id":"aaaaaa1","threadId":"t","labelIds":["UNREAD"],"snippet":"Tom &amp; me","payload":{"headers":[{"name":"From","value":"Anna <anna@example.com>"},{"name":"Subject","value":"Lunch"}]}}"#)]
        let found = try client.search("is:unread from:anna")
        XCTAssertEqual(found, [MailSummary(id: "aaaaaa1", thread: "t", from: "Anna <anna@example.com>", subject: "Lunch", date: "", snippet: "Tom & me", unread: true)])
        XCTAssertEqual(OfficeStub.seen.last?.auth, "Bearer A")

        let html = b64("<style>x{}</style><p>Hello <b>you</b></p><p>1 &lt; 2</p>")
        OfficeStub.answers = [("/token", 200, #"{"access_token":"A"}"#), ("messages/aaaaaa1?format=full", 200, """
            {"payload":{"mimeType":"multipart/mixed","headers":[{"name":"From","value":"Anna"}],"parts":[{"mimeType":"text/html","body":{"data":"\(html)"}},
            {"mimeType":"application/pdf","filename":"menu.pdf","body":{"attachmentId":"x"}}]}}
            """)]
        XCTAssertEqual(try client.read("aaaaaa1"), "From: Anna\nAttachments: menu.pdf\n\nHello you\n1 < 2")
        XCTAssertThrowsError(try client.read("../drafts"))
    }

    func testMessageIsWellFormedAndCannotSmuggleHeaders() throws {
        let draft = try MailDraft(to: ["anna@example.com", "bo@example.com"], cc: ["c@example.com"], subject: "关于周五的会议安排和午餐地点的确认", body: "你好 Anna\n再见")
        let text = String(decoding: draft.message(answering: ("<1@x>", "<0@x>")), as: UTF8.self)
        XCTAssertTrue(text.hasPrefix("To: anna@example.com, bo@example.com\r\nCc: c@example.com\r\nSubject: =?UTF-8?B?"))
        XCTAssertTrue(text.contains("\r\nIn-Reply-To: <1@x>\r\nReferences: <0@x> <1@x>\r\n"))
        XCTAssertTrue(text.components(separatedBy: "\r\n").allSatisfy { $0.count <= 78 })
        let words = text.components(separatedBy: "=?UTF-8?B?").dropFirst().compactMap { Data(base64Encoded: String($0.prefix { $0 != "?" })) }
        XCTAssertEqual(words.map { String(decoding: $0, as: UTF8.self) }.joined(), draft.subject)
        XCTAssertEqual(Data(base64Encoded: text.components(separatedBy: "\r\n\r\n")[1], options: .ignoreUnknownCharacters), Data(draft.body.utf8))
        XCTAssertTrue(draft.review.contains("c@example.com"))
        for bad in ["a@b.c\r\nBcc: x@y.z", "Anna <a@b.com>", "a@b.com, c@d.com", "nobody", ""] { XCTAssertThrowsError(try MailDraft(to: [bad], subject: "s", body: "b"), bad) }
        XCTAssertThrowsError(try MailDraft(to: ["a@b.com"], subject: "s\r\nBcc: x@y.z", body: "b"))
        XCTAssertThrowsError(try MailDraft(to: ["a@b.com"], subject: "s\u{2028}x", body: "b"))
    }

    func testDraftStaysAndReplyKeepsItsThread() throws {
        OfficeStub.answers.append(("POST https://gmail.googleapis.com/gmail/v1/users/me/drafts", 200, "{}"))
        try client.saveDraft(MailDraft(to: ["a@b.com"], subject: "Hi", body: "x"))
        XCTAssertFalse(OfficeStub.seen.contains { $0.line.contains("send") })
        OfficeStub.answers = [("/token", 200, #"{"access_token":"A"}"#), ("messages/aaaaaa1?format=metadata", 200, #"{"threadId":"t9","payload":{"headers":[{"name":"Message-Id","value":"<m@x>"}]}}"#),
                              ("messages/send", 200, "{}")]
        try client.sendMail(MailDraft(to: ["a@b.com"], subject: "Re: Hi", body: "x", reply: "aaaaaa1"))
        let sent = try XCTUnwrap(OfficeStub.seen.last?.json)
        XCTAssertEqual(sent["threadId"] as? String, "t9")
        XCTAssertTrue(String(decoding: GoogleOfficeClient.decode(sent["raw"] as? String ?? "") ?? Data(), as: UTF8.self).contains("In-Reply-To: <m@x>"))
        // No answer: it may have been sent, so nobody may simply try again.
        OfficeStub.answers = [("/token", 200, #"{"access_token":"A"}"#), ("messages/send", 503, "")]
        XCTAssertThrowsError(try client.sendMail(MailDraft(to: ["a@b.com"], subject: "Hi", body: "x"))) { guard case ChatPostError.uncertain = $0 else { return XCTFail("\($0)") } }
    }

    func testCalendar() throws {
        OfficeStub.answers.append(("GET https://www.googleapis.com/calendar/v3/calendars/primary/events?timeMin=", 200, """
            {"items":[{"id":"abc","summary":"Trip","start":{"date":"2027-01-30"},"end":{"date":"2027-02-01"}},
            {"id":"def","summary":"Call","start":{"dateTime":"2027-01-31T14:00:00Z"},"end":{"dateTime":"2027-01-31T15:00:00Z"},"attendees":[{"email":"a@b.com"}]}]}
            """))
        let found = try client.events(from: Date(), to: Date())
        XCTAssertEqual(found[0].start + "/" + found[0].end, "2027-01-30/2027-01-31")
        XCTAssertEqual(CalendarChange.date(found[1].start), ISO8601DateFormatter().date(from: "2027-01-31T14:00:00Z"))
        XCTAssertEqual(found[1].guests, ["a@b.com"])

        let day = try CalendarChange(title: "Off", start: "2027-02-28", end: "2027-02-28").json()
        XCTAssertEqual((day["end"] as? [String: String])?["date"], "2027-03-01")
        OfficeStub.answers = [("/token", 200, #"{"access_token":"A"}"#), ("PATCH https://www.googleapis.com/calendar/v3/calendars/primary/events/def?sendUpdates=all", 200, #"{"id":"def"}"#)]
        _ = try client.save(CalendarChange(id: "def", place: "Room 2"))
        XCTAssertEqual(OfficeStub.seen.last?.json as? [String: String], ["location": "Room 2"], "nothing else changes")
        OfficeStub.answers = [("/token", 200, #"{"access_token":"A"}"#), ("DELETE https://www.googleapis.com/calendar/v3/calendars/primary/events/def", 204, "")]
        try client.delete("def")

        XCTAssertThrowsError(try CalendarChange(title: "x"))
        XCTAssertThrowsError(try CalendarChange(id: "../x", title: "x"))
        XCTAssertThrowsError(try client.delete("../../acl"))
        XCTAssertThrowsError(try CalendarChange(title: "x", start: "2027-01-31T15:00", end: "2027-01-31T14:00"))
        XCTAssertThrowsError(try CalendarChange(title: "x", start: "2027-01-31", end: "2027-01-31T14:00"))
        XCTAssertThrowsError(try CalendarChange(title: "x", start: "tomorrow", end: "later"))
        XCTAssertThrowsError(try CalendarChange(id: "def", start: "2027-01-31T15:00"))
    }

    func testSigningInNeedsAllThreePermissions() throws {
        let page = account.signInPage(redirect: "http://127.0.0.1:1", state: "s", verifier: "v").absoluteString
        XCTAssertTrue(page.contains("gmail.readonly") && page.contains("calendar.events") && !page.contains("youtube"))
        let scopes = GoogleOffice.scopes
        OfficeStub.answers = [("/token", 200, #"{"access_token":"A","refresh_token":"R","scope":"\#(scopes[0])"}"#)]
        XCTAssertThrowsError(try account.finish(code: "c", redirect: "r", verifier: "v"))
        OfficeStub.answers = [("/token", 200, #"{"access_token":"A","refresh_token":"R","scope":"\#(scopes.joined(separator: " "))"}"#), ("me/profile", 200, #"{"emailAddress":"me@example.com"}"#)]
        let keys = try account.finish(code: "c", redirect: "r", verifier: "v")
        XCTAssertEqual(keys.refresh + keys.channel, "Rme@example.com")
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let before = ProcessInfo.processInfo.environment["TOOLULA_TEST_HOME"]
        setenv("TOOLULA_TEST_HOME", home.path, 1)
        defer { if let before { setenv("TOOLULA_TEST_HOME", before, 1) } else { unsetenv("TOOLULA_TEST_HOME") }; try? FileManager.default.removeItem(at: home) }
        let store = ChatCredentials()
        try store.setOffice(keys)
        XCTAssertEqual(store.office(), keys)
        XCTAssertNil(store.google(), "the YouTube permission is another one")
        try store.setOffice(nil)
        XCTAssertNil(store.office())
    }

    func testBotKeepsItsMailSwitch() throws {
        let layout = CorePathLayout(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: layout.root) }
        let store = try ToolulaDatabase(layout: layout)
        var bot = BotRecord(name: "Digest", role: "", preamble: "x")
        try store.upsertBot(bot)
        XCTAssertNil(try store.getBot(selector: bot.id)?.office)
        bot.office = true
        try store.upsertBot(bot)
        XCTAssertEqual(try store.getBot(selector: bot.id)?.office, true)
    }
}
