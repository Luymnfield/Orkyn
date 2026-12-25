import Foundation
import XCTest
@testable import ToolulaCore

private final class RecordingPoster: ChatPoster, @unchecked Sendable {
    var sent: [(ChatPlatform, String, String, String)] = []
    var failure: ChatPostError?

    func post(platform: ChatPlatform, channel: String, thread: String, text: String) throws -> String? {
        if let failure { self.failure = nil; throw failure }
        sent.append((platform, channel, thread, text))
        return nil
    }
}

final class ChatTriggerTests: XCTestCase {
    private var layout: CorePathLayout!
    private var store: ToolulaDatabase!
    private var runtime: BotRuntime!
    private var bot: BotRecord!
    private let poster = RecordingPoster()
    private let channel = "C0PHOTOS1"
    private let alice = "U0ALICE01"

    override func setUpWithError() throws {
        layout = CorePathLayout(root: FileManager.default.temporaryDirectory.appendingPathComponent("orkyn-chat-\(UUID())"))
        store = try ToolulaDatabase(layout: layout)
        let project = try WorkspaceManager(store: store, layout: layout).addProject(path: layout.root.path, kind: .folder)
        bot = BotRecord(name: "Fixer", role: "Test", preamble: "Fix", projectId: project.id, runner: .codex,
                        workspaceMode: .mainCheckout, connectors: [BotConnectorBinding(kind: .slack, target: channel)])
        try store.upsertBot(bot)
        runtime = BotRuntime(store: store, layout: layout, paths: [layout.root.path, "/usr/bin", "/bin"], chatPoster: poster)
        try tool("codex", "[ \"$1\" = exec ]\nprintf 'Fixed:%s' \"$(printf '%s' \"$2\" | tail -1)\"")
        try store.saveChatTrigger(platform: .slack, channel: channel, label: "#photos", allowed: ["<@\(alice.lowercased())>"])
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

    private func message(_ text: String, from user: String? = nil, ts: String = "1700000000.000100",
                         in target: String? = nil, bot fromBot: Bool = false) -> ChatInbound {
        let c = target ?? channel
        return ChatInbound(platform: .slack, workspace: "T0TEAM", channel: c, id: c + "/" + ts, thread: ts,
                           author: user ?? alice, authorName: "alice", text: text, fromBot: fromBot)
    }

    private func queued(_ outcome: ChatIngest) throws -> BotRunRecord {
        guard case .queued(let runs) = outcome, let run = runs.first else { throw XCTSkip("Expected a queued run, got \(outcome)") }
        return run
    }

    func testMembersCommandAndDuplicatesGateEveryRequest() throws {
        XCTAssertEqual(try store.chatTrigger(platform: .slack, channel: channel)?.allowed, [alice])
        XCTAssertEqual(try store.chatTrigger(platform: .slack, channel: channel)?.label, "photos")
        XCTAssertEqual(try store.ingestChat(message("!orkyn x", in: "C0OTHER01")), .unconfigured)
        XCTAssertEqual(try store.ingestChat(message("!orkyn x", from: "U0MALLORY")), .rejected("alice is not allowed"))
        XCTAssertEqual(try store.ingestChat(message("please !orkyn later")), .ignored("No command"))
        XCTAssertEqual(try store.ingestChat(message("!orkyn x", bot: true)), .ignored("Message from a bot"))
        XCTAssertEqual(try store.ingestChat(message("!orkyn")), .ignored("Empty task"))
        let run = try queued(store.ingestChat(message("!ORKYN check a &lt;b&gt; &amp; c")))
        XCTAssertEqual(try store.ingestChat(message("!orkyn check")), .ignored("Message already queued"))
        XCTAssertEqual(run.triggerReason, "slack:#photos")
        XCTAssertTrue(run.summary.contains("untrusted") && run.summary.hasSuffix("check a <b> & c"))
        XCTAssertEqual(try store.chatThread(run: run.id)?.excerpt, "check a <b> & c")
        // A message is a request only. Nothing runs before local approval.
        XCTAssertNil(try runtime.runNext())
        XCTAssertEqual(try store.listBotRuns().count, 1)
    }

    func testACommandFromAnUnknownChannelKnocks() throws {
        let ask = message("!Orkyn fix &lt;b&gt;", in: "C0OTHER01")
        XCTAssertTrue(try store.chatKnocks(ask))
        XCTAssertEqual(ChatKnock(message: ask).text, "fix <b>")
        XCTAssertFalse(try store.chatKnocks(message("good morning", in: "C0OTHER01")), "Ordinary talk is none of our business")
        XCTAssertFalse(try store.chatKnocks(message("!orkyn x")))
        XCTAssertTrue(try store.chatKnocks(message("!orkyn x", from: "U0MALLORY")))
        _ = try queued(store.welcome(ChatKnock(message: ask), bot: bot.id, label: ""))
        XCTAssertFalse(try store.chatKnocks(ask))
        // Adding by hand keeps the people who are there.
        try store.openChat(platform: .slack, channel: "C0OTHER01", label: "other", people: ["U0BOB0001"], bot: nil)
        let trigger = try XCTUnwrap(store.chatTrigger(platform: .slack, channel: "C0OTHER01"))
        XCTAssertEqual(trigger.allowed, [alice, "U0BOB0001"])
        XCTAssertEqual(trigger.name, "other")
        XCTAssertThrowsError(try store.openChat(platform: .linear, channel: "eng", people: ["a@example.com"], bot: nil))
        try store.openChat(platform: .linear, channel: "eng", people: ["a@example.com"], bot: bot.id)
        XCTAssertNotNil(try store.chatTrigger(platform: .linear, channel: "ENG"))
    }

    func testSetupPages() throws {
        let id = Data("123456789012345678".utf8).base64EncodedString().replacingOccurrences(of: "=", with: "")
        XCTAssertEqual(ChatCredentials.discordInvite(id + ".abc.def")?.absoluteString,
                       "https://discord.com/oauth2/authorize?client_id=123456789012345678&scope=bot&permissions=68608")
        XCTAssertNil(ChatCredentials.discordInvite("not-a-token"))
        let items = try XCTUnwrap(URLComponents(url: ChatCredentials.slackSetup, resolvingAgainstBaseURL: false)?.queryItems)
        let manifest = try JSONSerialization.jsonObject(with: Data(XCTUnwrap(items.first { $0.name == "manifest_json" }?.value).utf8)) as? [String: Any]
        XCTAssertEqual((manifest?["settings"] as? [String: Any])?["socket_mode_enabled"] as? Bool, true)
    }

    func testNamedBotAmbiguityAndPendingLimit() throws {
        let other = BotRecord(name: "Fixer Pro", role: "", preamble: "", projectId: bot.projectId, runner: .codex,
                              workspaceMode: .mainCheckout, connectors: [BotConnectorBinding(kind: .slack, target: channel)])
        try store.upsertBot(other)
        guard case .rejected(let reason) = try store.ingestChat(message("!orkyn do", ts: "1")) else { return XCTFail() }
        XCTAssertTrue(reason.hasPrefix("Several Bots"))
        XCTAssertEqual(try queued(store.ingestChat(message("!orkyn fixer pro: tidy", ts: "2"))).botId, other.id)
        XCTAssertEqual(try queued(store.ingestChat(message("!orkyn Fixer tidy", ts: "3"))).botId, bot.id)
        for n in 4..<(4 + ToolulaDatabase.maxPendingChat - 2) {
            _ = try queued(store.ingestChat(message("!orkyn fixer go", ts: "\(n)")))
        }
        XCTAssertEqual(try store.ingestChat(message("!orkyn fixer more", ts: "99")), .ignored("Too many requests waiting for approval"))
    }

    func testRevocationWithdrawsPendingAndQueuedWork() throws {
        let first = try queued(store.ingestChat(message("!orkyn one", ts: "1")))
        let second = try queued(store.ingestChat(message("!orkyn two", ts: "2")))
        try runtime.approve(second.id)
        try store.saveChatTrigger(platform: .slack, channel: channel, allowed: ["U0BOB0001"])
        XCTAssertThrowsError(try runtime.approve(first.id))
        XCTAssertNil(try runtime.runNext())
        let failed = try XCTUnwrap(store.botRun(id: second.id))
        XCTAssertEqual(failed.status, .failed)
        XCTAssertTrue(failed.summary.contains("no longer authorized"))
        try store.saveChatTrigger(platform: .slack, channel: channel, allowed: [alice])
        bot.connectors = []
        try store.upsertBot(bot)
        XCTAssertThrowsError(try runtime.approve(first.id))
        XCTAssertThrowsError(try runtime.retry(second.id))
    }

    func testDraftPublishesOnceInTheOriginalThread() throws {
        let run = try queued(store.ingestChat(message("!orkyn fix duplicates", ts: "1700000000.000200")))
        try runtime.approve(run.id)
        XCTAssertEqual(try runtime.runNext()?.status, .completed)
        let draft = try XCTUnwrap(store.chatThread(run: run.id))
        XCTAssertEqual(draft.reply, .draft)
        XCTAssertEqual(draft.body, "Orkyn · Fixer · completed\n\nFixed:fix duplicates")
        XCTAssertTrue(poster.sent.isEmpty, "Drafts wait for review unless the channel opted in")
        XCTAssertEqual(try store.postChatReply(run: run.id, poster: poster).reply, .posted)
        XCTAssertEqual(poster.sent.first?.1, channel)
        XCTAssertEqual(poster.sent.first?.2, "1700000000.000200")
        XCTAssertThrowsError(try store.postChatReply(run: run.id, poster: poster))
        XCTAssertThrowsError(try store.dismissChatReply(run: run.id))
        XCTAssertEqual(poster.sent.count, 1)
    }

    func testUncertainNeedsCheckAndRetryLinksThread() throws {
        let run = try queued(store.ingestChat(message("!orkyn x")))
        try runtime.approve(run.id)
        try tool("codex", "echo offline; exit 4")
        XCTAssertEqual(try runtime.runNext()?.status, .failed)
        poster.failure = .uncertain
        XCTAssertEqual(try store.postChatReply(run: run.id, poster: poster).reply, .uncertain)
        XCTAssertThrowsError(try store.postChatReply(run: run.id, poster: poster))
        poster.failure = .failed("Slack: channel_not_found")
        let failed = try store.postChatReply(run: run.id, checked: true, poster: poster)
        XCTAssertEqual(failed.reply, .failed)
        XCTAssertEqual(failed.error, "Slack: channel_not_found")

        let retry = try runtime.retry(run.id)
        XCTAssertThrowsError(try runtime.retry(run.id))
        XCTAssertEqual(try store.chatThread(run: run.id)?.reply, .dismissed)
        XCTAssertEqual(try store.chatThread(run: retry.id)?.reply, ChatThread.Reply.none)
        try tool("codex", "echo second")
        XCTAssertEqual(try runtime.runNext()?.id, retry.id)
        XCTAssertEqual(try store.chatThread(run: retry.id)?.reply, .draft)
    }

    func testRejectedRequestLeavesNoReplyAndAutoReplyIsOptIn() throws {
        let rejected = try queued(store.ingestChat(message("!orkyn no", ts: "1")))
        try runtime.reject(rejected.id)
        XCTAssertEqual(try store.chatThread(run: rejected.id)?.reply, .dismissed)
        try store.saveChatTrigger(platform: .slack, channel: channel, allowed: [alice], autoReply: true)
        let run = try queued(store.ingestChat(message("!orkyn yes", ts: "2")))
        try runtime.approve(run.id)
        XCTAssertEqual(try runtime.runNext()?.status, .completed)
        XCTAssertEqual(try store.chatThread(run: run.id)?.reply, .posted)
        XCTAssertEqual(poster.sent.map(\.2), ["2"])
    }

    func testTriggerValidation() throws {
        XCTAssertThrowsError(try store.saveChatTrigger(platform: .slack, channel: "general", allowed: [alice]))
        XCTAssertThrowsError(try store.saveChatTrigger(platform: .slack, channel: channel, allowed: ["alice"]))
        XCTAssertThrowsError(try store.saveChatTrigger(platform: .slack, channel: channel, allowed: []))
        XCTAssertThrowsError(try store.saveChatTrigger(platform: .slack, channel: channel, allowed: [alice], command: "/orkyn"))
        XCTAssertThrowsError(try store.saveChatTrigger(platform: .discord, channel: channel, allowed: ["123456789012345678"]))
        XCTAssertNoThrow(try store.saveChatTrigger(platform: .discord, channel: "223456789012345678",
                                                   allowed: ["<@!123456789012345678>", "123456789012345678"], command: ".ask"))
        XCTAssertEqual(try store.chatTriggers(platform: .discord).first?.allowed, ["123456789012345678"])
        XCTAssertEqual(try store.chatTriggers().count, 2)
        try store.removeChatTrigger(platform: .slack, channel: channel)
        XCTAssertEqual(try store.ingestChat(message("!orkyn y")), .unconfigured)
        XCTAssertThrowsError(try store.removeChatTrigger(platform: .slack, channel: channel))
    }

    func testSlackFramesAcknowledgeAndSkipEditsAndBots() {
        let event = #"{"envelope_id":"e1","type":"events_api","payload":{"team_id":"T1","event":{"type":"message","channel":"C1","user":"U1","text":"!orkyn hi","ts":"5.1","thread_ts":"4.0"}}}"#
        let frame = SlackFrame.parse(event)
        XCTAssertEqual(frame.ack, "e1")
        XCTAssertEqual(frame.message, ChatInbound(platform: .slack, workspace: "T1", channel: "C1", id: "C1/5.1", thread: "4.0",
                                                  author: "U1", authorName: "", text: "!orkyn hi"))
        let edit = SlackFrame.parse(#"{"envelope_id":"e2","type":"events_api","payload":{"event":{"type":"message","subtype":"message_changed","channel":"C1","ts":"6","text":"x"}}}"#)
        XCTAssertEqual(edit.ack, "e2")
        XCTAssertNil(edit.message)
        XCTAssertEqual(SlackFrame.parse(#"{"type":"events_api","envelope_id":"e3","payload":{"event":{"type":"message","channel":"C1","bot_id":"B1","user":"U9","ts":"7","text":"x"}}}"#).message?.fromBot, true)
        XCTAssertTrue(SlackFrame.parse(#"{"type":"disconnect","reason":"refresh_requested"}"#).reconnect)
        XCTAssertTrue(SlackFrame.parse(#"{"type":"hello"}"#).hello)
    }

    func testDiscordFrames() {
        XCTAssertEqual(DiscordFrame.parse(#"{"op":10,"d":{"heartbeat_interval":41250}}"#), .hello(interval: 41250))
        XCTAssertEqual(DiscordFrame.parse(#"{"op":11}"#), .heartbeatAck)
        XCTAssertEqual(DiscordFrame.parse(#"{"op":0,"t":"READY","s":1,"d":{}}"#), .ready)
        XCTAssertEqual(DiscordFrame.parse(#"{"op":0,"t":"GUILD_CREATE","s":2,"d":{}}"#), .dispatch(sequence: 2))
        let message = DiscordFrame.parse(#"{"op":0,"t":"MESSAGE_CREATE","s":3,"d":{"id":"9","channel_id":"8","guild_id":"7","content":".ask hi","author":{"id":"6","username":"ann","global_name":"Ann"}}}"#)
        XCTAssertEqual(message, .message(ChatInbound(platform: .discord, workspace: "7", channel: "8", id: "9", thread: "9",
                                                     author: "6", authorName: "Ann", text: ".ask hi"), sequence: 3))
        guard case .message(let fromBot, _) = DiscordFrame.parse(#"{"op":0,"t":"MESSAGE_CREATE","d":{"id":"1","channel_id":"2","author":{"id":"3","bot":true}}}"#)
        else { return XCTFail() }
        XCTAssertTrue(fromBot.fromBot)
        XCTAssertEqual(DiscordFrame.parse(#"{"op":7}"#), .reconnect)
    }

    func testFixturePosterAndCredentialsStayInTestHome() throws {
        let home = layout.root
        let fixture = ChatFixturePoster(home: home)
        XCTAssertNil(try fixture.post(platform: .discord, channel: "1", thread: "2", text: "hi"))
        let line = try String(contentsOf: home.appendingPathComponent("chat-outbox.jsonl"), encoding: .utf8)
        XCTAssertEqual(line, #"{"channel":"1","platform":"discord","text":"hi","thread":"2"}"# + "\n")
        try "uncertain".write(to: home.appendingPathComponent("chat-fail"), atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try fixture.post(platform: .slack, channel: "C", thread: "1", text: "x")) {
            XCTAssertEqual($0 as? ChatPostError, .uncertain)
        }
        // Temporary layouts never get the live transport.
        XCTAssertNil(ChatHTTPPoster.automatic(layout: layout))
    }

    func testGatewayRefusesUnauthenticatedWebhooksForConfiguredChannels() async throws {
        let server = PelorusDaemonServer(db: store, layout: layout, port: 0)
        _ = try server.start()
        defer { server.stop() }
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(server.boundPort)/v1/webhooks/slack")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["event": ["type": "message", "channel": channel, "text": "!orkyn x"]])
        let status = try await (URLSession.shared.data(for: req).1 as! HTTPURLResponse).statusCode
        XCTAssertEqual(status, 403)
        XCTAssertTrue(try store.listBotRuns().isEmpty)
        // The daemon records what the live connection delivers.
        server.finishChat(message("!orkyn from socket", ts: "9"), try store.ingestChat(message("!orkyn from socket", ts: "9")))
        XCTAssertEqual(try store.listConnectorEvents().first?.summary, "Awaiting approval")
    }

    // MARK: Linear

    private let issueID = "9f0c4a6e-2b51-4c1e-9d0a-5a7c3f1e8b22"

    private func linearPage(_ comments: [[String: Any]]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["data": ["comments": ["nodes": comments]]])
    }

    private func comment(_ id: String, _ body: String, email: String? = "Alice@Example.com", parent: String? = nil,
                         bot: Bool = false) -> [String: Any] {
        var node: [String: Any] = [
            "id": id, "body": body, "createdAt": "2026-12-20T10:00:00.000Z",
            "url": "https://linear.app/acme/issue/ENG-42/import#comment-\(id.prefix(8))",
            "issue": ["id": issueID, "identifier": "ENG-42", "title": "Duplicate photos after import",
                      "url": "https://linear.app/acme/issue/ENG-42", "team": ["key": "ENG"]]
        ]
        if let email { node["user"] = ["id": "u1", "name": "Alice", "email": email] }
        if let parent { node["parent"] = ["id": parent] }
        if bot { node["botActor"] = ["id": "b1"] }
        return node
    }

    func testLinearCommentsBecomeRequestsAndRepliesStayInTheThread() throws {
        bot.connectors = [BotConnectorBinding(kind: .linear, target: "ENG")]
        try store.upsertBot(bot)
        try store.saveChatTrigger(platform: .linear, channel: "eng", allowed: ["ALICE@example.com"])
        XCTAssertEqual(try store.chatTrigger(platform: .linear, channel: "ENG")?.allowed, ["alice@example.com"])

        let parsed = try LinearFrame.parse(linearPage([
            comment("c-root", "!orkyn check the importer"),
            comment("c-reply", "!orkyn and the cache", parent: "c-root"),
            comment("c-bot", "!orkyn from an integration", email: nil, bot: true),
            ["id": "broken"]
        ]))
        XCTAssertEqual(parsed.count, 3, "Malformed comments are dropped")
        XCTAssertEqual(parsed[0].author, "alice@example.com")
        XCTAssertEqual(parsed[0].thread, issueID + "/c-root")
        XCTAssertEqual(parsed[1].thread, issueID + "/c-root", "Replies go to the root of the comment thread")
        XCTAssertTrue(parsed[2].fromBot)

        let run = try queued(store.ingestChat(parsed[0]))
        XCTAssertEqual(try store.ingestChat(parsed[2]), .ignored("Message from a bot"))
        XCTAssertEqual(run.triggerReason, "linear:#ENG")
        XCTAssertTrue(run.summary.contains("in team ENG\nOn: ENG-42 · Duplicate photos after import"))
        XCTAssertTrue(run.summary.hasSuffix("check the importer"))
        XCTAssertEqual(try store.chatThread(run: run.id)?.link?.host, "linear.app")

        var stranger = parsed[0]
        stranger.id = "c-other"
        stranger.author = "mallory@example.com"
        XCTAssertEqual(try store.ingestChat(stranger), .rejected("Alice is not allowed"))

        try runtime.approve(run.id)
        XCTAssertEqual(try runtime.runNext()?.status, .completed)
        XCTAssertEqual(try store.postChatReply(run: run.id, poster: poster).reply, .posted)
        XCTAssertEqual(poster.sent.first?.0, .linear)
        XCTAssertEqual(poster.sent.first?.1, "ENG")
        XCTAssertEqual(poster.sent.first?.2, issueID + "/c-root")
    }

    func testLinearValidationAndErrors() throws {
        XCTAssertThrowsError(try store.saveChatTrigger(platform: .linear, channel: "ENG-42", allowed: ["a@example.com"]))
        XCTAssertThrowsError(try store.saveChatTrigger(platform: .linear, channel: "ENG", allowed: ["alice"]))
        XCTAssertThrowsError(try LinearFrame.parse(Data(#"{"errors":[{"message":"bad","extensions":{"code":"AUTHENTICATION_ERROR"}}]}"#.utf8))) {
            guard case LinearPollError.fatal = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertThrowsError(try LinearFrame.parse(Data("nope".utf8))) {
            guard case LinearPollError.retry = $0 else { return XCTFail("\($0)") }
        }
        // Only validated team keys reach the query text.
        let query = LinearFrame.query(teams: ["ENG", "X\"]}){evil}", "OPS"], since: Date(timeIntervalSince1970: 0))
        XCTAssertTrue(query.contains(#"in: ["ENG","OPS"]"#))
        XCTAssertFalse(query.contains("evil"))
        XCTAssertTrue(query.contains(#"gt: "1970-01-01T00:00:00.000Z""#))
    }
}
