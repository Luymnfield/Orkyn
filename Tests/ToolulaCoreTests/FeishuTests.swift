import Foundation
import XCTest
@testable import ToolulaCore

final class FeishuTests: XCTestCase {
    private let chat = "oc_0123456789abcdef", me = "ou_bot000000000", ann = "ou_ann000000000"

    private func event(_ content: String, type: String = "text", chat kind: String = "group", mentions: String = "", sender: String = "user") -> Data {
        let object: [String: Any] = [
            "schema": "2.0", "header": ["event_type": "im.message.receive_v1"],
            "event": ["sender": ["sender_id": ["open_id": ann], "sender_type": sender],
                      "message": ["message_id": "om_1234567890", "chat_id": chat, "chat_type": kind, "message_type": type, "content": content,
                                  "mentions": (try? JSONSerialization.jsonObject(with: Data("[\(mentions)]".utf8))) ?? []]]]
        return try! JSONSerialization.data(withJSONObject: object)
    }
    private func mention(_ key: String, _ id: String, _ name: String) -> String { #"{"key":"\#(key)","id":{"open_id":"\#(id)"},"name":"\#(name)"}"# }

    func testPackets() throws {
        let packet = FeishuPacket(sequence: 300, log: 1 << 40, service: 33554678, method: 1, headers: [["type", "event"], ["message_id", "消息"]], payload: Data(repeating: 7, count: 500))
        XCTAssertEqual(FeishuPacket(packet.data), packet)
        // Written by hand from the published format: ping for service 1.
        XCTAssertEqual(FeishuPacket.ping(1).data, Data([8, 0, 16, 0, 24, 1, 32, 0, 42, 12, 10, 4]) + Data("type".utf8) + Data([18, 4]) + Data("ping".utf8))
        XCTAssertEqual(packet.receipt.headers, packet.headers)
        XCTAssertEqual(packet.receipt.payload, Data(#"{"code":200}"#.utf8))
        for bad in [Data([8]), Data([66, 200, 1, 0]), Data([42, 255, 255, 255, 255, 255, 255, 255, 255, 255, 1]), Data([13, 0, 0, 0, 0])] { XCTAssertNil(FeishuPacket(bad)) }
    }

    func testMessages() throws {
        let named = event(#"{"text":"@_user_1 ask @_user_10 to fix imports"}"#, mentions: mention("@_user_1", me, "Orkyn") + "," + mention("@_user_10", ann, "Ann"))
        let message = try XCTUnwrap(FeishuFrame.message(named, bot: me))
        XCTAssertEqual(message.text, "ask @Ann to fix imports")
        XCTAssertEqual(message.thread, "om_1234567890")
        XCTAssertTrue(message.addressed && !message.direct && !message.fromBot)
        // A group message that names someone else is none of our business.
        XCTAssertNil(FeishuFrame.message(event(#"{"text":"@_user_1 hi"}"#, mentions: mention("@_user_1", ann, "Ann")), bot: me))
        XCTAssertNil(FeishuFrame.message(event(#"{"text":"hi"}"#), bot: me))
        XCTAssertNil(FeishuFrame.message(event(#"{"image_key":"x"}"#, type: "image", chat: "p2p"), bot: me))
        XCTAssertNil(FeishuFrame.message(Data("no".utf8), bot: me))
        XCTAssertTrue(try XCTUnwrap(FeishuFrame.message(event(#"{"text":"hi"}"#, chat: "p2p", sender: "app"), bot: me)).fromBot)
        let post = event(#"{"title":"Plan","content":[[{"tag":"at","user_id":"@_user_1"},{"tag":"text","text":" see "},{"tag":"a","text":"docs","href":"https://example.com"}]]}"#, type: "post",
                         mentions: mention("@_user_1", me, "Orkyn"))
        XCTAssertEqual(FeishuFrame.message(post, bot: me)?.text, "Plan\n see docs (https://example.com)")
    }

    /// Long events arrive in pieces and in any order.
    func testConnection() {
        let queue = DispatchQueue(label: "test"), client = FeishuSocketClient(tokens: [FeishuKeys(id: "cli_a1b2c3d4e5", secret: "SecretSecret1").token], queue: queue)
        var heard: [ChatInbound] = [], states: [ChatGateway.State] = []
        client.onMessage = { heard.append($0) }
        client.onState = { states.append($0) }
        let data = event(#"{"text":"fix imports"}"#, chat: "p2p"), half = data.count / 2
        func piece(_ index: Int, _ payload: Data) -> Data {
            FeishuPacket(service: 1, method: 1, headers: [["type", "event"], ["message_id", "m"], ["sum", "2"], ["seq", "\(index)"]], payload: payload).data
        }
        queue.sync {
            client.handle(FeishuPacket(headers: [["type", "pong"]]).data)
            client.handle(piece(1, data.suffix(from: half)))
            XCTAssertTrue(heard.isEmpty)
            client.handle(piece(0, data.prefix(half)))
            client.handle(piece(7, data))
            client.handle(Data("noise".utf8))
        }
        XCTAssertEqual(states, [.connected])
        XCTAssertEqual(heard.map(\.text), ["fix imports"])
        XCTAssertEqual(heard.first?.direct, true)
    }

    func testReplyNotifiesNobody() throws {
        let body = try FeishuAPI.reply("Done **well** <at user_id=\"all\">all</at> < AT id=1> a<b", to: "om_1")
        let content = try XCTUnwrap(body["content"] as? String)
        XCTAssertNil(content.range(of: #"<\\?/?\s*at\b"#, options: [.regularExpression, .caseInsensitive]))
        XCTAssertTrue(content.contains("Done **well**") && content.contains("a<b"))
        XCTAssertEqual(body["uuid"] as? String, try FeishuAPI.reply("Done **well** <at user_id=\"all\">all</at> < AT id=1> a<b", to: "om_1")["uuid"] as? String)
        XCTAssertEqual((body["uuid"] as? String)?.count, 32)
        XCTAssertThrowsError(try FeishuAPI.read(Data(#"{"code":10014,"msg":"app id not exists"}"#.utf8))) { XCTAssertTrue($0 is FatalChatError) }
        XCTAssertThrowsError(try FeishuAPI.read(Data(#"{"code":99991400,"msg":"busy"}"#.utf8))) { XCTAssertFalse($0 is FatalChatError) }
    }

    func testScan() async throws {
        actor Server {
            var replies = [#"{"error":"authorization_pending"}"#, #"{"user_info":{"tenant_brand":"lark"}}"#,
                           #"{"client_id":"cli_a1b2c3d4e5","client_secret":"SecretSecret1","user_info":{"open_id":"ou_me00000000","tenant_brand":"lark"}}"#]
            var hosts: [String] = []
            func answer(_ request: URLRequest) -> Data {
                let form = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
                hosts.append(request.url?.host ?? "")
                if form.contains("action=begin") {
                    return Data(#"{"device_code":"v1:a+b","verification_uri_complete":"https://open.feishu.cn/page/launcher?user_code=AB-CD","expires_in":60,"interval":1}"#.utf8)
                }
                XCTAssertTrue(form.contains("device_code=v1%3Aa%2Bb"), form)
                return Data(replies.removeFirst().utf8)
            }
        }
        let server = Server()
        let setup = try await FeishuSetup.begin { await server.answer($0) }
        XCTAssertTrue(setup.page.absoluteString.hasPrefix("https://open.feishu.cn/page/launcher?user_code=AB-CD&"))
        let keys = try await setup.keys()
        XCTAssertEqual(keys, FeishuKeys(id: "cli_a1b2c3d4e5", secret: "SecretSecret1", lark: true, owner: "ou_me00000000"))
        XCTAssertEqual(FeishuKeys(token: keys.token), keys)
        let hosts = await server.hosts
        XCTAssertEqual(hosts, ["accounts.feishu.cn", "accounts.feishu.cn", "accounts.feishu.cn", "accounts.larksuite.com"])
        do { _ = try await FeishuSetup.begin { _ in Data(#"{"device_code":"x","verification_uri_complete":"https://evil.example/"}"#.utf8) }; XCTFail() }
        catch let error as FeishuSetup.Failure { XCTAssertEqual(error, .unreadable) }
    }

    func testTheSettingsOfTheNewAppAreRealGzip() throws {
        let text = try FeishuSetup.gzip(JSONSerialization.data(withJSONObject: FeishuSetup.addons))
        var base = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base += String(repeating: "=", count: (4 - base.count % 4) % 4)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("orkyn-\(UUID()).gz")
        defer { try? FileManager.default.removeItem(at: file) }
        try XCTUnwrap(Data(base64Encoded: base)).write(to: file)
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
        process.arguments = ["-dc", file.path]
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "gzip checks length and checksum")
        XCTAssertEqual(try JSONSerialization.jsonObject(with: data) as? NSDictionary, FeishuSetup.addons as NSDictionary)
    }

    func testOneClickLetsAPersonIn() throws {
        let layout = CorePathLayout(root: FileManager.default.temporaryDirectory.appendingPathComponent("orkyn-feishu-\(UUID())"))
        defer { try? FileManager.default.removeItem(at: layout.root) }
        let store = try ToolulaDatabase(layout: layout)
        let project = try WorkspaceManager(store: store, layout: layout).addProject(path: layout.root.path, kind: .folder)
        let bot = BotRecord(name: "Fixer", role: "", preamble: "", projectId: project.id, runner: .codex, workspaceMode: .mainCheckout, connectors: [])
        try store.upsertBot(bot)
        let local = BotRecord(name: "Local", role: "", preamble: "", projectId: project.id, runner: .pelorusLocal, workspaceMode: .mainCheckout, connectors: [])
        try store.upsertBot(local)
        func message(_ author: String, _ id: String) -> ChatInbound {
            ChatInbound(platform: .feishu, workspace: "feishu", channel: chat, id: id, thread: id, author: author, authorName: "", text: "fix imports", addressed: true)
        }
        let first = message(ann, "om_first")
        XCTAssertEqual(try store.ingestChat(first), .unconfigured)
        XCTAssertFalse(try store.chatWelcomes(first))
        XCTAssertThrowsError(try store.welcome(ChatKnock(message: first), bot: local.id, label: "Photos"), "It cannot work on code")
        XCTAssertNil(try store.chatTrigger(platform: .feishu, channel: chat))
        guard case .queued(let runs) = try store.welcome(ChatKnock(message: first), bot: bot.id, label: "Photos") else { return XCTFail() }
        XCTAssertTrue(runs[0].summary.hasSuffix("fix imports"))
        XCTAssertEqual(runs[0].status, .queued)
        XCTAssertTrue(try store.chatWelcomes(first))
        XCTAssertEqual(try store.ingestChat(first), .ignored("Message already queued"))
        // Another person in the same group still has to be let in, and the first one stays.
        let second = message("ou_bob000000000", "om_second")
        guard case .rejected = try store.ingestChat(second) else { return XCTFail() }
        XCTAssertFalse(try store.chatWelcomes(second))
        try store.welcome(ChatKnock(message: second), bot: nil, label: "")
        let trigger = try XCTUnwrap(store.chatTrigger(platform: .feishu, channel: chat))
        XCTAssertEqual(trigger.allowed, [ann, "ou_bob000000000"])
        XCTAssertEqual(trigger.name, "Photos")
        XCTAssertEqual(try store.listBots().first { $0.id == bot.id }?.connectors.count, 1)
    }

    /// The real servers, without an account: a code is handed out, and a made-up app is refused for good.
    func testRealServers() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["ORKYN_LIVE_TASKS"] == "1")
        let setup = try await FeishuSetup.begin()
        XCTAssertEqual(setup.page.host, "open.feishu.cn")
        let keys = FeishuKeys(id: "cli_a000000000000000", secret: "wrongwrong")
        for request in [try FeishuAPI.token(keys), try FeishuAPI.request(keys, "/callback/ws/endpoint", body: ["AppID": keys.id, "AppSecret": keys.secret])] {
            do { _ = try await FeishuAPI.call(request); XCTFail() } catch { XCTAssertTrue(error is FatalChatError, "\(error)") }
        }
    }
}
