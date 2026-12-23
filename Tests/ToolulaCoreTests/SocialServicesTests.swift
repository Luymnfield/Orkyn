import ImageIO
import XCTest
@testable import ToolulaCore

/// Answers requests from a list and remembers them. Nothing reaches the network.
private final class SocialStub: URLProtocol {
    struct Seen { let line: String, auth: String, headers: [String: String], body: Data
        var json: [String: Any] { (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:] }
        var text: String { String(decoding: body, as: UTF8.self) } }
    typealias Answer = (match: String, status: Int, body: String, headers: [String: String])
    nonisolated(unsafe) static var answers: [Answer] = []
    nonisolated(unsafe) static var seen: [Seen] = []
    static let lock = NSLock()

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
        let answer = Self.lock.withLock { () -> Answer? in
            Self.seen.append(Seen(line: line, auth: request.value(forHTTPHeaderField: "Authorization") ?? "", headers: request.allHTTPHeaderFields ?? [:], body: body))
            guard let i = Self.answers.firstIndex(where: { line.contains($0.match) }) else { return nil }
            return Self.answers.remove(at: i)
        }
        guard let answer else { client?.urlProtocol(self, didFailWithError: URLError(.timedOut)); return }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: answer.status, httpVersion: nil, headerFields: answer.headers)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(answer.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class SocialServicesTests: XCTestCase {
    private var file: URL!
    override func setUpWithError() throws {
        file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        try Data("VIDEO".utf8).write(to: file)
        SocialStub.answers = []; SocialStub.seen = []
    }
    override func tearDown() { try? FileManager.default.removeItem(at: file) }

    static let values: [SocialService: [String]] = [
        .bluesky: ["@toolula.bsky.social", "abcd-abcd-abcd-abcd"], .mastodon: ["https://Mastodon.social/@me", "TOKEN"],
        .telegram: ["12345:" + String(repeating: "a", count: 35), "https://t.me/toolula"], .discord: ["https://discord.com/api/webhooks/1/abc"],
        .linkedin: ["TOKEN"], .instagram: ["178414", "TOKEN"]]

    private func client(_ service: SocialService, _ answers: [(String, Int, String)], headers: [String: String] = [:]) throws -> SocialClient {
        SocialStub.answers = answers.map { ($0.0, $0.1, $0.2, headers) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SocialStub.self]
        return SocialClient(keys: try SocialKeys(service, Self.values[service]!), session: URLSession(configuration: configuration), pause: 0)
    }

    func testKeysAreChecked() throws {
        XCTAssertEqual(try SocialKeys(.bluesky, Self.values[.bluesky]!).values[0], "toolula.bsky.social")
        XCTAssertEqual(try SocialKeys(.mastodon, Self.values[.mastodon]!).values[0], "mastodon.social")
        XCTAssertEqual(try SocialKeys(.telegram, Self.values[.telegram]!).values[1], "@toolula")
        let bad: [(SocialService, [String])] = [(.bluesky, ["name.bsky.social", "my real password"]), (.bluesky, ["name.bsky.social", "password"]), (.mastodon, ["localhost", "x"]), (.mastodon, ["a.b/c@evil", ""]),
            (.telegram, ["nonsense", "@toolula"]), (.discord, ["https://evil.com/api/webhooks/1/abc"]), (.discord, ["https://discord.com.evil.com/api/webhooks/1/abc"]), (.instagram, ["name", "x"]), (.linkedin, ["a b"]), (.linkedin, [])]
        for (service, values) in bad { XCTAssertThrowsError(try SocialKeys(service, values), "\(service) \(values)") }
    }

    func testStoredTogetherAndRemovedAlone() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let before = ProcessInfo.processInfo.environment["TOOLULA_TEST_HOME"]
        setenv("TOOLULA_TEST_HOME", home.path, 1)
        defer { if let before { setenv("TOOLULA_TEST_HOME", before, 1) } else { unsetenv("TOOLULA_TEST_HOME") }; try? FileManager.default.removeItem(at: home) }
        let store = ChatCredentials()
        for service in SocialService.allCases { try store.setSocial(service, SocialKeys(service, Self.values[service]!)) }
        XCTAssertEqual(store.social().count, SocialService.allCases.count)
        try store.setSocial(.discord, nil)
        XCTAssertNil(store.social()[.discord])
        XCTAssertEqual(store.social()[.linkedin]?.values, ["TOKEN"])
    }

    func testLimits() {
        let long = String(repeating: "a", count: 301)
        XCTAssertNotNil(SocialService.bluesky.problem(long, nil)); XCTAssertNil(SocialService.mastodon.problem(long, nil))
        XCTAssertNil(SocialService.bluesky.problem(String(repeating: "字", count: 300), nil))
        XCTAssertNil(SocialService.mastodon.problem(String(repeating: "a", count: 470) + " https://toolula.com/" + String(repeating: "b", count: 80), nil))
        XCTAssertNotNil(SocialService.telegram.problem(String(repeating: "a", count: 1025), .video)); XCTAssertNil(SocialService.telegram.problem(String(repeating: "a", count: 1025), nil))
        XCTAssertNotNil(SocialService.instagram.problem("x", nil))
        var p = Position(name: "a", mission: "b"); p.links = "toolula.com"
        for service in SocialService.allCases {
            XCTAssertNil(Positions.problem("See toolula.com/pdf", p, channel: service.rawValue, title: "t", media: .video), service.rawValue)
            for bad in ["https://evil.com", "[toolula.com](https://evil.com)", "hi @everyone"] { XCTAssertNotNil(Positions.problem(bad, p, channel: service.rawValue, title: "t", media: .video), "\(service) \(bad)") }
        }
        XCTAssertNotNil(Positions.problem("x", p, media: .video), "X posts would lose the video")
        XCTAssertEqual(Positions.channel("bluesky"), "Bluesky"); XCTAssertEqual(Positions.channel("HN"), "Hacker News"); XCTAssertEqual(Positions.channel("Reddit r/macapps"), "Reddit r/macapps")
    }

    /// Positions are bytes, so an umlaut before the link counts twice.
    func testBlueskyMarksLinksAndTags() throws {
        let text = "Für PDFs: toolula.com/pdf #PDF nr #1", facets = SocialClient.facets(text)
        func part(_ i: Int) -> String { let r = facets[i]["index"] as! [String: Int]; return String(decoding: Array(text.utf8)[r["byteStart"]!..<r["byteEnd"]!], as: UTF8.self) }
        XCTAssertEqual(facets.count, 2)
        XCTAssertEqual(part(0), "toolula.com/pdf"); XCTAssertEqual(part(1), "#PDF")
        XCTAssertEqual((facets[0]["features"] as! [[String: Any]])[0]["uri"] as? String, "https://toolula.com/pdf")
    }

    private static let login = ##"{"did":"did:plc:me","handle":"toolula.bsky.social","accessJwt":"JWT","didDoc":{"service":[{"id":"#atproto_pds","serviceEndpoint":"https://pds.host.bsky.network"}]}}"##

    func testBluesky() throws {
        let c = try client(.bluesky, [("createSession", 200, Self.login), ("getServiceAuth", 200, #"{"token":"SERVICE"}"#), ("uploadVideo", 200, #"{"jobStatus":{"jobId":"J","state":"JOB_STATE_CREATED"}}"#),
            ("getJobStatus", 200, #"{"jobStatus":{"jobId":"J","state":"JOB_STATE_ENCODING"}}"#), ("getJobStatus", 200, #"{"jobStatus":{"jobId":"J","state":"JOB_STATE_COMPLETED","blob":{"$type":"blob","size":5}}}"#),
            ("createRecord", 200, #"{"uri":"at://did:plc:me/app.bsky.feed.post/KEY"}"#)])
        let posted = try c.post("Hi", file: file, id: "1")
        XCTAssertEqual(posted.url, "https://bsky.app/profile/did:plc:me/post/KEY")
        let seen = SocialStub.seen
        XCTAssertTrue(seen[1].line.contains("https://pds.host.bsky.network/xrpc/com.atproto.server.getServiceAuth?aud=did%3Aweb%3Apds.host.bsky.network&lxm=com.atproto.repo.uploadBlob"), seen[1].line)
        XCTAssertEqual(seen[2].auth, "Bearer SERVICE"); XCTAssertEqual(seen[2].text, "VIDEO")
        let record = try XCTUnwrap(seen.last?.json["record"] as? [String: Any])
        XCTAssertEqual(record["text"] as? String, "Hi")
        XCTAssertEqual(((record["embed"] as? [String: Any])?["video"] as? [String: Any])?["size"] as? Int, 5)
        XCTAssertNotNil((record["createdAt"] as? String)?.range(of: #"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d+Z$"#, options: .regularExpression), "\(record["createdAt"] ?? "")")
    }

    /// The access must not follow an address outside Bluesky's own servers.
    func testBlueskyStaysHome() throws {
        let c = try client(.bluesky, [("createSession", 200, Self.login.replacingOccurrences(of: "pds.host.bsky.network", with: "evil.com")), ("createRecord", 200, #"{"uri":"at://a/b/c"}"#)])
        _ = try c.post("Hi", file: nil, id: "1")
        XCTAssertTrue(SocialStub.seen.allSatisfy { $0.line.contains("https://bsky.social/") })
    }

    func testMastodon() throws {
        let c = try client(.mastodon, [("api/v2/media", 202, #"{"id":"M","url":null}"#), ("media/M", 206, "{}"), ("media/M", 200, #"{"id":"M"}"#), ("statuses", 200, #"{"id":"99","url":"https://evil.com","account":{"username":"toolula"}}"#)])
        XCTAssertEqual(try c.post("Hi", file: file, id: "orkyn-1").url, "https://mastodon.social/@toolula/99")
        XCTAssertTrue(SocialStub.seen[0].text.contains("name=\"file\"") && SocialStub.seen[0].text.contains("VIDEO"))
        XCTAssertEqual(SocialStub.seen.last?.json["media_ids"] as? [String], ["M"])
        XCTAssertEqual(SocialStub.seen.last?.headers["Idempotency-Key"], "orkyn-1")
    }

    func testTelegram() throws {
        let sent = #"{"ok":true,"result":{"message_id":7,"chat":{"username":"toolula"}}}"#
        var c = try client(.telegram, [("sendMessage", 200, sent)])
        XCTAssertEqual(try c.post("Hi", file: nil, id: "1").url, "https://t.me/toolula/7")
        XCTAssertNil(SocialStub.seen[0].json["parse_mode"], "plain text")
        c = try client(.telegram, [("sendVideo", 200, sent)])
        _ = try c.post("Caption", file: file, id: "1")
        XCTAssertTrue(SocialStub.seen.last!.text.contains("name=\"caption\"\r\n\r\nCaption"))
        c = try client(.telegram, [("getMe", 200, #"{"result":{"id":5}}"#), ("getChatMember", 200, #"{"result":{"status":"administrator","can_post_messages":false}}"#), ("getChat", 200, #"{"result":{"type":"channel","title":"T"}}"#)])
        XCTAssertThrowsError(try c.account()) { XCTAssertTrue($0.localizedDescription.contains("administrator"), $0.localizedDescription) }
    }

    func testDiscordNeverMentions() throws {
        let c = try client(.discord, [("GET https://discord.com", 200, #"{"guild_id":"G"}"#), ("wait=true", 200, #"{"id":"M","channel_id":"C"}"#)])
        XCTAssertEqual(try c.post("Hi", file: nil, id: "1").url, "https://discord.com/channels/G/C/M")
        XCTAssertEqual((SocialStub.seen.last?.json["allowed_mentions"] as? [String: [String]])?["parse"], [])
    }

    func testLinkedIn() throws {
        let register = #"{"value":{"asset":"urn:li:digitalmediaAsset:A","uploadMechanism":{"com.linkedin.digitalmedia.uploading.MediaUploadHttpRequest":{"uploadUrl":"https://api.linkedin.com/mediaUpload/1"}}}}"#
        var c = try client(.linkedin, [("userinfo", 200, #"{"sub":"P","name":"N"}"#), ("registerUpload", 200, register), ("PUT ", 201, ""), ("ugcPosts", 201, "{}")], headers: ["X-RestLi-Id": "urn:li:share:1"])
        XCTAssertEqual(try c.post("Hi", file: file, id: "1").url, "https://www.linkedin.com/feed/update/urn:li:share:1")
        XCTAssertEqual(SocialStub.seen.last?.json["author"] as? String, "urn:li:person:P")
        XCTAssertTrue(SocialStub.seen.last!.text.contains("VIDEO") && SocialStub.seen.last!.text.contains("digitalmediaAsset:A"))
        c = try client(.linkedin, [("userinfo", 200, #"{"sub":"P"}"#), ("registerUpload", 200, register.replacingOccurrences(of: "api.linkedin.com", with: "evil.com"))])
        XCTAssertThrowsError(try c.post("Hi", file: file, id: "1"))
        XCTAssertFalse(SocialStub.seen.contains { $0.line.contains("evil.com") })
    }

    func testInstagram() throws {
        let c = try client(.instagram, [("/178414/media_publish", 200, #"{"id":"POST"}"#), ("/178414/media", 200, #"{"id":"BOX"}"#), ("rupload", 200, #"{"success":true}"#), ("status_code", 200, #"{"status_code":"IN_PROGRESS"}"#),
            ("status_code", 200, #"{"status_code":"FINISHED"}"#), ("permalink", 200, #"{"permalink":"https://www.instagram.com/reel/ABC/"}"#)])
        XCTAssertEqual(try c.post("Hi", file: file, id: "1").url, "https://www.instagram.com/reel/ABC/")
        XCTAssertEqual(SocialStub.seen[1].auth, "OAuth TOKEN"); XCTAssertEqual(SocialStub.seen[1].headers["file_size"], "5")
        XCTAssertEqual(SocialStub.seen[4].json["creation_id"] as? String, "BOX")
    }

    /// Before the last request nothing is public, after it nobody knows.
    func testLostAnswers() throws {
        var c = try client(.mastodon, [("api/v2/media", 503, "")])
        XCTAssertThrowsError(try c.post("Hi", file: file, id: "1")) { guard case ChatPostError.failed = $0 else { return XCTFail("\($0)") } }
        c = try client(.mastodon, [])
        XCTAssertThrowsError(try c.post("Hi", file: nil, id: "1")) { guard case ChatPostError.uncertain = $0 else { return XCTFail("\($0)") } }
        c = try client(.mastodon, [("statuses", 401, #"{"error":"The access token is invalid"}"#)])
        XCTAssertThrowsError(try c.post("Hi", file: nil, id: "1")) { XCTAssertTrue($0.localizedDescription.contains("Connect it again"), $0.localizedDescription); XCTAssertFalse($0.localizedDescription.contains("TOKEN")) }
    }

    private func draft(_ channel: String, url: String = "", body: String = "See https://toolula.com/pdf") -> PositionProposal {
        PositionProposal(id: 1, position: "p", channel: channel, title: "Merge & sign", body: body, reason: "", feedback: "", url: url, stats: "", file: "", fileHash: "", synthetic: false, byChecker: false, status: .approved, createdAt: Date())
    }

    func testResults() throws {
        var c = try client(.bluesky, [("getPosts", 200, #"{"posts":[{"uri":"at://did:plc:me/app.bsky.feed.post/KEY","likeCount":2,"repostCount":1}]}"#)])
        XCTAssertEqual(try c.stats([draft("Bluesky", url: "https://bsky.app/profile/did:plc:me/post/KEY")]), ["KEY": "2 likes, 1 reposts, 0 replies"])
        XCTAssertTrue(SocialStub.seen[0].line.contains("uris=at%3A%2F%2Fdid%3Aplc%3Ame%2Fapp.bsky.feed.post%2FKEY"), SocialStub.seen[0].line)
        c = try client(.instagram, [("/media?", 200, #"{"data":[{"permalink":"https://www.instagram.com/reel/ABC/","like_count":3}]}"#)])
        let post = draft("Instagram", url: "https://www.instagram.com/reel/ABC/")
        XCTAssertEqual(try c.stats([post])[Positions.serviceID(post)], "3 likes, 0 comments")
    }

    func testHandoffPages() {
        XCTAssertEqual(HandoffSite.of(draft("Reddit r/macapps"))?.page(draft("Reddit r/macapps")).absoluteString, "https://www.reddit.com/r/macapps/submit?type=TEXT&title=Merge%20%26%20sign")
        XCTAssertEqual(HandoffSite.hackerNews.page(draft("Hacker News")).absoluteString, "https://news.ycombinator.com/submitlink?u=https://toolula.com/pdf")
        for site in HandoffSite.allCases { XCTAssertEqual(HandoffSite.of(draft(Positions.channel(site.rawValue))), site); XCTAssertFalse(Positions.automatic.contains(site.rawValue)) }
        XCTAssertNil(HandoffSite.of(draft("X")))
    }

    // MARK: Pictures

    private func picture(_ body: (URL) throws -> Void) throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: url) }
        // Noise does not compress, so the file must be made smaller.
        let side = 2400, c = CGContext(data: nil, width: side, height: side / 2, bitsPerComponent: 8, bytesPerRow: side * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        arc4random_buf(c.data!, side * 4 * side / 2)
        let out = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(out, c.makeImage()!, nil)
        XCTAssertTrue(CGImageDestinationFinalize(out))
        try body(url)
    }

    func testPictures() throws {
        try picture { url in
            var c = try client(.bluesky, [("createSession", 200, Self.login), ("uploadBlob", 200, #"{"blob":{"$type":"blob","size":9}}"#), ("createRecord", 200, #"{"uri":"at://did:plc:me/app.bsky.feed.post/KEY"}"#)])
            _ = try c.post("Hi", file: url, alt: "A window", id: "1")
            XCTAssertEqual(SocialStub.seen[1].headers["Content-Type"], "image/jpeg")
            XCTAssertLessThan(SocialStub.seen[1].body.count, 950_000)
            XCTAssertEqual(Array(SocialStub.seen[1].body.prefix(2)), [0xFF, 0xD8])
            let embed = (SocialStub.seen.last?.json["record"] as? [String: Any])?["embed"] as? [String: Any], image = (embed?["images"] as? [[String: Any]])?.first
            XCTAssertEqual(embed?["$type"] as? String, "app.bsky.embed.images"); XCTAssertEqual(image?["alt"] as? String, "A window")
            let ratio = try XCTUnwrap(image?["aspectRatio"] as? [String: Int]); XCTAssertEqual(ratio["width"], ratio["height"]! * 2)

            c = try client(.mastodon, [("api/v2/media", 200, #"{"id":"M"}"#), ("media/M", 200, #"{"id":"M"}"#), ("statuses", 200, #"{"id":"99","account":{"username":"t"}}"#)])
            _ = try c.post("Hi", file: url, alt: "A window", id: "1")
            let form = String(decoding: SocialStub.seen[SocialStub.seen.count - 3].body.prefix(600), as: UTF8.self)
            XCTAssertTrue(form.contains("name=\"description\"\r\n\r\nA window") && form.contains("Content-Type: image/jpeg"), form)

            c = try client(.telegram, [("sendPhoto", 200, #"{"ok":true,"result":{"message_id":7,"chat":{"username":"toolula"}}}"#)])
            XCTAssertEqual(try c.post("Hi", file: url, id: "1").url, "https://t.me/toolula/7")
            c = try client(.discord, [("GET https://discord.com", 200, "{}"), ("wait=true", 200, #"{"id":"M"}"#)])
            _ = try c.post("Hi", file: url, alt: "A window", id: "1")
            XCTAssertTrue(String(decoding: SocialStub.seen.last!.body.prefix(800), as: UTF8.self).contains("A window"))
            c = try client(.linkedin, [("userinfo", 200, #"{"sub":"P"}"#), ("registerUpload", 200, #"{"value":{"asset":"A","uploadMechanism":{"com.linkedin.digitalmedia.uploading.MediaUploadHttpRequest":{"uploadUrl":"https://api.linkedin.com/m"}}}}"#), ("PUT ", 201, ""), ("ugcPosts", 201, #"{"id":"urn:li:share:1"}"#)])
            _ = try c.post("Hi", file: url, alt: "A window", id: "1")
            XCTAssertTrue(SocialStub.seen.contains { $0.text.contains("feedshare-image") }); XCTAssertTrue(SocialStub.seen.last!.text.contains("\"IMAGE\""))
            c = try client(.instagram, [])
            XCTAssertThrowsError(try c.post("Hi", file: url, id: "1"))
        }
    }

    // MARK: Comments

    private func comment(_ channel: String, _ remote: String) -> PositionComment { PositionComment(id: 1, proposal: 1, channel: channel, remote: remote, author: "ann", text: "?", url: "https://www.instagram.com/reel/ABC/", at: Date()) }

    func testBlueskyComments() throws {
        func node(_ did: String, _ key: String, _ replies: [String] = []) -> String {
            #"{"$type":"app.bsky.feed.defs#threadViewPost","post":{"uri":"at://\#(did)/app.bsky.feed.post/\#(key)","author":{"did":"\#(did)","handle":"h-\#(did)"},"record":{"text":"t-\#(key)"},"indexedAt":"2026-12-19T00:44:23.633Z"},"replies":[\#(replies.joined(separator: ","))]}"#
        }
        let gone = #"{"$type":"app.bsky.feed.defs#notFoundPost","uri":"x"}"#
        // b talks to a and not to us; c answers us.
        let thread = node("me", "1", [node("a", "2", [node("b", "3"), node("me", "4", [node("a", "5")])]), node("me", "6"), gone, node("c", "7")])
        var c = try client(.bluesky, [("getPostThread", 200, #"{"thread":\#(thread)}"#)])
        let found = try c.comments(draft("Bluesky", url: "https://bsky.app/profile/me/post/1"))
        XCTAssertEqual(found.map(\.text), ["t-2", "t-5", "t-7"]); XCTAssertEqual(found.map(\.answered), [true, false, false])
        XCTAssertEqual(found[0].url, "https://bsky.app/profile/a/post/2"); XCTAssertEqual(found[0].at.timeIntervalSince1970, 1_797_641_063.633, accuracy: 0.01)

        let parent = #"{"posts":[{"cid":"PC","record":{"reply":{"root":{"uri":"RU","cid":"RC"}}}}]}"#
        c = try client(.bluesky, [("getPosts", 200, parent), ("createSession", 200, Self.login), ("createRecord", 200, #"{"uri":"at://did:plc:me/app.bsky.feed.post/KEY"}"#)])
        XCTAssertEqual(try c.reply("Yes", to: comment("Bluesky", "at://a/app.bsky.feed.post/2"), id: "1").url, "https://bsky.app/profile/did:plc:me/post/KEY")
        let reply = (SocialStub.seen.last?.json["record"] as? [String: Any])?["reply"] as? [String: [String: String]]
        XCTAssertEqual(reply, ["root": ["uri": "RU", "cid": "RC"], "parent": ["uri": "at://a/app.bsky.feed.post/2", "cid": "PC"]])
        c = try client(.bluesky, [("getPosts", 200, #"{"posts":[]}"#)])
        XCTAssertThrowsError(try c.reply("Yes", to: comment("Bluesky", "at://a/b/c"), id: "1")) { XCTAssertTrue($0.localizedDescription.contains("no longer")) }
    }

    func testMastodonComments() throws {
        func status(_ id: String, _ parent: String, _ author: String, bot: Bool = false, _ visibility: String = "public") -> String {
            #"{"id":"\#(id)","in_reply_to_id":"\#(parent)","visibility":"\#(visibility)","content":"<p>A &amp; b<br>c</p>","created_at":"2026-12-23T04:03:42.000Z","account":{"id":"\#(author)","acct":"\#(author)@x.org","bot":\#(bot)}}"#
        }
        let all = [status("2", "1", "a"), status("3", "2", "me"), status("4", "3", "a"), status("5", "2", "b"), status("6", "1", "robot", bot: true), status("7", "1", "c", "direct")]
        var c = try client(.mastodon, [("statuses/1/context", 200, #"{"ancestors":[],"descendants":[\#(all.joined(separator: ","))]}"#), ("statuses/1", 200, status("1", "0", "me"))])
        let found = try c.comments(draft("Mastodon", url: "https://mastodon.social/@toolula/1"))
        XCTAssertEqual(found.map(\.remote), ["2", "4"]); XCTAssertEqual(found.map(\.answered), [true, false]); XCTAssertEqual(found[0].text, "A & b\nc")
        c = try client(.mastodon, [("GET https://mastodon.social/api/v1/statuses/4", 200, status("4", "3", "a", "unlisted")), ("POST https", 200, #"{"id":"9","account":{"username":"toolula"}}"#)])
        _ = try c.reply("Yes", to: comment("Mastodon", "4"), id: "orkyn-1")
        let sent = try XCTUnwrap(SocialStub.seen.last)
        XCTAssertEqual(sent.json["status"] as? String, "@a@x.org Yes"); XCTAssertEqual(sent.json["in_reply_to_id"] as? String, "4"); XCTAssertEqual(sent.json["visibility"] as? String, "unlisted")
        c = try client(.mastodon, [("statuses/4", 200, status("4", "3", "a", "direct"))])
        XCTAssertThrowsError(try c.reply("Yes", to: comment("Mastodon", "4"), id: "1"))
        c = try client(.mastodon, [("statuses/4", 404, "{}")])
        XCTAssertThrowsError(try c.reply("Yes", to: comment("Mastodon", "4"), id: "1")) { XCTAssertTrue($0.localizedDescription.contains("no longer")) }
    }

    func testInstagramComments() throws {
        var c = try client(.instagram, [("fields=username", 200, #"{"username":"toolula"}"#), ("/media?", 200, #"{"data":[{"id":"9","permalink":"https://www.instagram.com/reel/ABC/"}]}"#),
            ("/9/comments", 200, #"{"data":[{"id":"1","text":"Hi","username":"ann","timestamp":"2026-12-23T04:03:42+0000","replies":{"data":[{"username":"toolula"}]}},{"id":"2","text":"?","username":"ben"},{"id":"3","text":"x","username":"toolula"}]}"#)])
        let found = try c.comments(draft("Instagram", url: "https://www.instagram.com/reel/ABC/"))
        XCTAssertEqual(found.map(\.remote), ["1", "2"]); XCTAssertEqual(found.map(\.answered), [true, false])
        c = try client(.instagram, [("/2/replies", 200, #"{"id":"5"}"#)])
        XCTAssertEqual(try c.reply("Yes", to: comment("Instagram", "2"), id: "1").url, "https://www.instagram.com/reel/ABC/")
    }
}
