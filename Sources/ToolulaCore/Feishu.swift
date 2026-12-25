import CryptoKit
import Foundation

/// The app inside the owner's own Feishu (or Lark, outside China) that Orkyn speaks through.
public struct FeishuKeys: Codable, Equatable, Sendable {
    public let id: String
    public let secret: String
    public var lark: Bool
    /// The person who scanned the code, by the ID this app sees.
    public var owner: String?

    public init(id: String, secret: String, lark: Bool = false, owner: String? = nil) {
        self.id = id
        self.secret = secret
        self.lark = lark
        self.owner = owner
    }

    var valid: Bool {
        id.wholeMatch(of: #/cli_[A-Za-z0-9]{8,40}/#) != nil && secret.wholeMatch(of: #/[A-Za-z0-9_-]{8,100}/#) != nil
    }
    var token: String { String(decoding: (try? JSONEncoder().encode(self)) ?? Data(), as: UTF8.self) }
    init?(token: String) {
        guard let keys = try? JSONDecoder().decode(FeishuKeys.self, from: Data(token.utf8)) else { return nil }
        self = keys
    }
}

/// Requests to the Feishu servers.
enum FeishuAPI {
    static func host(_ lark: Bool, _ name: String = "open") -> String { "https://\(name)." + (lark ? "larksuite.com" : "feishu.cn") }

    static func request(_ keys: FeishuKeys, _ path: String, token: String? = nil, body: [String: Any]? = nil) throws -> URLRequest {
        var request = URLRequest(url: URL(string: host(keys.lark) + path)!, timeoutInterval: 20)
        if let token { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        return request
    }

    static func token(_ keys: FeishuKeys) throws -> URLRequest {
        try request(keys, "/open-apis/auth/v3/tenant_access_token/internal", body: ["app_id": keys.id, "app_secret": keys.secret])
    }

    /// Every answer carries its own code. Zero means done.
    static func read(_ data: Data) throws -> [String: Any] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let code = json["code"] as? Int else {
            throw BotRuntime.Failure("Feishu sent an unreadable response.")
        }
        guard code != 0 else { return json }
        // The app is unknown, its secret is wrong, or it was turned off.
        if [10003, 10012, 10013, 10014, 10015, 1000040345, 403].contains(code) { throw FatalChatError("Feishu rejected the app. Connect it again.") }
        throw BotRuntime.Failure("Feishu: \((json["msg"] as? String).flatMap { $0.isEmpty ? nil : String($0.prefix(200)) } ?? "error") (\(code))")
    }

    static func call(_ request: URLRequest) async throws -> [String: Any] { try read(await URLSession.shared.data(for: request).0) }

    /// Agents answer in Markdown. A tag in the answer must not notify anyone.
    static func reply(_ text: String, to message: String) throws -> [String: Any] {
        let safe = text.replacingOccurrences(of: #"<(?=/?\s*at\b)"#, with: "<\u{200B}", options: [.regularExpression, .caseInsensitive])
        let content = try JSONSerialization.data(withJSONObject: ["zh_cn": ["content": [[["tag": "md", "text": safe]]]]])
        // The same answer sent twice within an hour is posted once.
        let id = SHA256.hash(data: Data((message + "\n" + text).utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        return ["msg_type": "post", "content": String(decoding: content, as: UTF8.self), "uuid": id]
    }
}

/// Makes the app: the owner scans a code with Feishu and confirms. Orkyn never sees their password.
public struct FeishuSetup: Sendable {
    public enum Failure: LocalizedError, Equatable {
        case refused, expired, unreadable
        public var errorDescription: String? {
            switch self {
            case .refused: return String(localized: "飞书没有同意创建。可能是你取消了，或公司需要管理员批准。")
            case .expired: return String(localized: "二维码已过期。")
            case .unreadable: return String(localized: "飞书没有正常回应，请稍后再试。")
            }
        }
    }
    public let page: URL
    let device: String
    let interval: Double
    let ends: Date
    let send: @Sendable (URLRequest) async throws -> Data

    /// Only what a chat needs: read messages sent to the app, answer them, and show names of groups and members.
    static let addons: [String: Any] = [
        "preset": false,
        "scopes": ["tenant": ["im:message:send_as_bot", "im:message.p2p_msg:readonly", "im:message.group_at_msg:readonly",
                              "im:message.reactions:write_only", "im:chat:read", "im:chat.members:read"]],
        "events": ["items": ["tenant": ["im.message.receive_v1"]]]
    ]

    public static func begin() async throws -> FeishuSetup {
        try await begin { try await URLSession.shared.data(for: $0).0 }
    }

    static func begin(_ send: @escaping @Sendable (URLRequest) async throws -> Data) async throws -> FeishuSetup {
        let form = ["action": "begin", "archetype": "PersonalAgent", "auth_method": "client_secret", "request_user_info": "open_id tenant_brand"]
        let json = try JSONSerialization.jsonObject(with: await send(request(form, lark: false))) as? [String: Any]
        guard let json, let device = json["device_code"] as? String, let link = json["verification_uri_complete"] as? String,
              var parts = URLComponents(string: link), parts.scheme == "https", parts.host?.hasSuffix(".feishu.cn") == true else { throw Failure.unreadable }
        parts.queryItems = (parts.queryItems ?? []) + [
            URLQueryItem(name: "from", value: "sdk"), URLQueryItem(name: "tp", value: "sdk"), URLQueryItem(name: "source", value: "go-sdk/orkyn"),
            URLQueryItem(name: "name", value: "Orkyn"),
            URLQueryItem(name: "addons", value: try gzip(JSONSerialization.data(withJSONObject: addons, options: [.sortedKeys]))),
            URLQueryItem(name: "createOnly", value: "true")
        ]
        let life = (json["expire_in"] ?? json["expires_in"]) as? Double ?? 600
        return FeishuSetup(page: parts.url!, device: device, interval: max(1, json["interval"] as? Double ?? 5),
                           ends: Date().addingTimeInterval(min(max(life, 60), 3600)), send: send)
    }

    /// Waits until the owner has confirmed. Cancel the task to give up.
    public func keys() async throws -> FeishuKeys {
        var lark = false, wait = interval
        while Date() < ends {
            try await Task.sleep(for: .seconds(wait))
            // A lost connection for a moment must not lose the app that is just being made.
            guard let data = try? await send(Self.request(["action": "poll", "device_code": device], lark: lark)),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                try Task.checkCancellation()
                continue
            }
            let person = json["user_info"] as? [String: Any]
            if let id = json["client_id"] as? String, let secret = json["client_secret"] as? String, !secret.isEmpty {
                let keys = FeishuKeys(id: id, secret: secret, lark: lark || person?["tenant_brand"] as? String == "lark", owner: person?["open_id"] as? String)
                guard keys.valid else { throw Failure.unreadable }
                return keys
            }
            // Accounts outside China are kept on other servers.
            if person?["tenant_brand"] as? String == "lark" { lark = true }
            switch json["error"] as? String {
            case nil, "authorization_pending": break
            case "slow_down": wait += 5
            case "expired_token": throw Failure.expired
            case "access_denied": throw Failure.refused
            default: throw Failure.unreadable
            }
        }
        throw Failure.expired
    }

    private static func request(_ form: [String: String], lark: Bool) -> URLRequest {
        var request = URLRequest(url: URL(string: FeishuAPI.host(lark, "accounts") + "/oauth/v1/app/registration")!, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var safe = CharacterSet.alphanumerics
        safe.insert(charactersIn: "-._")
        request.httpBody = Data(form.sorted { $0.key < $1.key }
            .map { $0.key + "=" + ($0.value.addingPercentEncoding(withAllowedCharacters: safe) ?? "") }.joined(separator: "&").utf8)
        return request
    }

    /// The page reads its settings as gzip in URL-safe Base64.
    static func gzip(_ data: Data) throws -> String {
        var crc: UInt32 = ~0
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = crc & 1 == 1 ? crc >> 1 ^ 0xEDB8_8320 : crc >> 1 }
        }
        var file = Data([0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 0xff])
        file.append(try (data as NSData).compressed(using: .zlib) as Data)
        withUnsafeBytes(of: (~crc).littleEndian) { file.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt32(data.count).littleEndian) { file.append(contentsOf: $0) }
        return file.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// One packet of the long connection, in Protocol Buffers form.
struct FeishuPacket: Equatable {
    var sequence: UInt64 = 0
    var log: UInt64 = 0
    var service: UInt64 = 0
    /// 0 keeps the connection alive, 1 carries an event.
    var method: UInt64 = 0
    var headers: [[String]] = []
    var payload = Data()

    func header(_ name: String) -> String? { headers.first { $0[0] == name }?[1] }

    static func ping(_ service: UInt64) -> FeishuPacket { FeishuPacket(service: service, headers: [["type", "ping"]]) }
    /// Without this answer within three seconds the server sends the event again.
    var receipt: FeishuPacket {
        var next = self
        next.payload = Data(#"{"code":200}"#.utf8)
        return next
    }

    var data: Data {
        var out = Data()
        func number(_ value: UInt64) {
            var value = value
            while value > 127 { out.append(UInt8(value & 127 | 128)); value >>= 7 }
            out.append(UInt8(value))
        }
        func bytes(_ field: UInt64, _ value: Data) { number(field << 3 | 2); number(UInt64(value.count)); out.append(value) }
        for (field, value) in [(1, sequence), (2, log), (3, service), (4, method)] as [(UInt64, UInt64)] { number(field << 3); number(value) }
        for header in headers {
            let main = out
            out = Data()
            bytes(1, Data(header[0].utf8)); bytes(2, Data(header[1].utf8))
            let pair = out
            out = main
            bytes(5, pair)
        }
        if !payload.isEmpty { bytes(8, payload) }
        return out
    }

    init(sequence: UInt64 = 0, log: UInt64 = 0, service: UInt64 = 0, method: UInt64 = 0, headers: [[String]] = [], payload: Data = Data()) {
        self.sequence = sequence; self.log = log; self.service = service; self.method = method; self.headers = headers; self.payload = payload
    }

    init?(_ data: Data) {
        guard let fields = Self.fields(data) else { return nil }
        for (field, number, bytes) in fields {
            switch field {
            case 1: sequence = number
            case 2: log = number
            case 3: service = number
            case 4: method = number
            case 5:
                guard let pair = Self.fields(bytes), let key = pair.first(where: { $0.0 == 1 })?.2, let value = pair.first(where: { $0.0 == 2 })?.2 else { return nil }
                headers.append([String(decoding: key, as: UTF8.self), String(decoding: value, as: UTF8.self)])
            case 8: payload = bytes
            default: break
            }
        }
    }

    private static func fields(_ data: Data) -> [(UInt64, UInt64, Data)]? {
        let bytes = [UInt8](data)
        var at = 0, found: [(UInt64, UInt64, Data)] = []
        func number() -> UInt64? {
            var value: UInt64 = 0, shift: UInt64 = 0
            while at < bytes.count, shift < 64 {
                let byte = bytes[at]
                at += 1
                value |= UInt64(byte & 127) << shift
                if byte < 128 { return value }
                shift += 7
            }
            return nil
        }
        while at < bytes.count {
            guard let key = number() else { return nil }
            switch key & 7 {
            case 0:
                guard let value = number() else { return nil }
                found.append((key >> 3, value, Data()))
            case 2:
                guard let count = number(), count <= UInt64(bytes.count - at) else { return nil }
                found.append((key >> 3, 0, Data(bytes[at..<at + Int(count)])))
                at += Int(count)
            default: return nil
            }
        }
        return found
    }
}

enum FeishuFrame {
    /// A message for the app `bot`: written to it directly, or naming it in a group. Everything else is left alone.
    static func message(_ data: Data, bot: String, lark: Bool = false) -> ChatInbound? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (root["header"] as? [String: Any])?["event_type"] as? String == "im.message.receive_v1",
              let event = root["event"] as? [String: Any], let message = event["message"] as? [String: Any],
              let id = message["message_id"] as? String, let chat = message["chat_id"] as? String,
              let sender = event["sender"] as? [String: Any], let author = (sender["sender_id"] as? [String: Any])?["open_id"] as? String,
              let raw = message["content"] as? String, let content = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any]
        else { return nil }
        var text: String
        switch message["message_type"] as? String {
        case "text": text = content["text"] as? String ?? ""
        case "post":
            let lines = content["content"] as? [[[String: Any]]] ?? []
            text = ([content["title"] as? String ?? ""] + lines.map { line in
                line.map { part in
                    let words = part["text"] as? String ?? ""
                    if part["tag"] as? String == "at" { return part["user_id"] as? String ?? "" }
                    if let link = part["href"] as? String, link != words { return "\(words) (\(link))" }
                    return words
                }.joined()
            }).filter { !$0.isEmpty }.joined(separator: "\n")
        default: return nil
        }
        let direct = message["chat_type"] as? String == "p2p"
        var named = false
        // Longest first: "@_user_1" is also the beginning of "@_user_10".
        let mentions = (message["mentions"] as? [[String: Any]] ?? []).sorted { ($0["key"] as? String ?? "").count > ($1["key"] as? String ?? "").count }
        for mention in mentions {
            guard let key = mention["key"] as? String, !key.isEmpty else { continue }
            let me = (mention["id"] as? [String: Any])?["open_id"] as? String == bot
            named = named || me
            text = text.replacingOccurrences(of: key, with: me ? "" : "@" + (mention["name"] as? String ?? ""))
        }
        guard direct || named else { return nil }
        return ChatInbound(platform: .feishu, workspace: lark ? "lark" : "feishu", channel: chat, id: id, thread: id, author: author, authorName: "",
                           text: text.trimmingCharacters(in: .whitespacesAndNewlines), fromBot: sender["sender_type"] as? String != "user",
                           addressed: true, direct: direct)
    }
}

/// Feishu's long connection: one outgoing WebSocket, so no public address is needed.
final class FeishuSocketClient: ChatSocketClient, @unchecked Sendable {
    private let keys: FeishuKeys?
    private var bot = ""
    private var service: UInt64 = 0
    private var interval = 120.0
    private var heard = Date()
    private var heartbeat: DispatchSourceTimer?
    private var token: (value: String, until: Date)?
    private var parts: [String: [Int: Data]] = [:]
    private var people: [String: String] = [:]
    private var places: [String: String] = [:]

    override init(tokens: [String], queue: DispatchQueue) {
        keys = tokens.first.flatMap(FeishuKeys.init(token:))
        super.init(tokens: tokens, queue: queue)
    }

    override func open(_ done: @escaping (Result<URL, Error>) -> Void) {
        guard let keys else { return done(.failure(FatalChatError("Feishu rejected the app. Connect it again."))) }
        Task {
            do {
                let token = try await self.access(keys)
                let me = try await FeishuAPI.call(FeishuAPI.request(keys, "/open-apis/bot/v3/info", token: token))
                guard let bot = (me["bot"] as? [String: Any])?["open_id"] as? String else { throw BotRuntime.Failure("Feishu: the app has no bot.") }
                let answer = try await FeishuAPI.call(FeishuAPI.request(keys, "/callback/ws/endpoint", body: ["AppID": keys.id, "AppSecret": keys.secret]))
                let data = answer["data"] as? [String: Any]
                guard let url = (data?["URL"] as? String).flatMap(URL.init(string:)), url.scheme == "wss" else {
                    throw BotRuntime.Failure("Feishu sent an unreadable response.")
                }
                let pause = (data?["ClientConfig"] as? [String: Any])?["PingInterval"] as? Double ?? 120
                let number = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "service_id" }?.value
                self.queue.async {
                    self.bot = bot
                    self.interval = min(max(pause, 10), 600)
                    self.service = number.flatMap(UInt64.init) ?? 0
                    done(.success(url))
                }
            } catch { done(.failure(error)) }
        }
    }

    private func access(_ keys: FeishuKeys) async throws -> String {
        if let known = queue.sync(execute: { token }), known.until > Date() { return known.value }
        let answer = try await FeishuAPI.call(FeishuAPI.token(keys))
        guard let value = answer["tenant_access_token"] as? String else { throw BotRuntime.Failure("Feishu sent an unreadable response.") }
        let until = Date().addingTimeInterval((answer["expire"] as? Double ?? 600) - 300)
        queue.async { self.token = (value, until) }
        return value
    }

    override func opened() {
        heard = Date()
        parts = [:]
        heartbeat?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: interval)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            // Two missed answers mean that the connection is dead, for example after sleep.
            if Date().timeIntervalSince(self.heard) > self.interval * 2 + 5 { return self.reconnect() }
            self.send(FeishuPacket.ping(self.service).data)
        }
        heartbeat = timer
        timer.resume()
    }

    override func ended() {
        heartbeat?.cancel()
        heartbeat = nil
    }

    override func handle(_ data: Data) {
        guard let packet = FeishuPacket(data) else { return }
        heard = Date()
        guard packet.method == 1 else { return connected() }
        guard let payload = join(packet) else { return }
        send(packet.receipt.data)
        guard packet.header("type") == "event", let message = FeishuFrame.message(payload, bot: bot, lark: keys?.lark == true) else { return }
        introduce(message)
    }

    /// Long events arrive in several packets.
    private func join(_ packet: FeishuPacket) -> Data? {
        guard let count = packet.header("sum").flatMap(Int.init), count > 1 else { return packet.payload }
        guard count <= 64, let id = packet.header("message_id"), let at = packet.header("seq").flatMap(Int.init), (0..<count).contains(at) else { return nil }
        if parts.count > 20 { parts = [:] }
        parts[id, default: [:]][at] = packet.payload
        guard let all = parts[id], all.count == count else { return nil }
        parts[id] = nil
        return (0..<count).reduce(into: Data()) { $0.append(all[$1] ?? Data()) }
    }

    /// Events carry IDs only, so the names of the group and the person are asked for once. Without them the message still arrives.
    private func introduce(_ message: ChatInbound) {
        var message = message
        message.authorName = people[message.author] ?? ""
        message.place = places[message.channel] ?? ""
        guard !message.direct, message.authorName.isEmpty || message.place.isEmpty, let keys else { onMessage?(message); return }
        Task { [message] in
            var names: [String: String] = [:], place: String?
            if let token = try? await self.access(keys) {
                async let chat = FeishuAPI.call(FeishuAPI.request(keys, "/open-apis/im/v1/chats/\(message.channel)", token: token))
                async let members = FeishuAPI.call(FeishuAPI.request(keys, "/open-apis/im/v1/chats/\(message.channel)/members?page_size=100", token: token))
                place = ((try? await chat)?["data"] as? [String: Any])?["name"] as? String
                for member in ((try? await members)?["data"] as? [String: Any])?["items"] as? [[String: Any]] ?? [] {
                    if let id = member["member_id"] as? String, let name = member["name"] as? String { names[id] = name }
                }
            }
            self.queue.async { [names, place] in
                self.people.merge(names) { $1 }
                if let place { self.places[message.channel] = place }
                var known = message
                known.authorName = self.people[message.author] ?? ""
                known.place = place ?? ""
                self.onMessage?(known)
            }
        }
    }

    /// A small sign on the message, so that its writer knows it has arrived.
    override func accepted(_ message: ChatInbound) {
        guard let keys else { return }
        Task {
            guard let token = try? await self.access(keys) else { return }
            _ = try? await FeishuAPI.call(FeishuAPI.request(keys, "/open-apis/im/v1/messages/\(message.id)/reactions", token: token,
                                                            body: ["reaction_type": ["emoji_type": "Get"]]))
        }
    }
}

/// Someone wrote to Orkyn from a chat, or as a person, that is not allowed yet. Kept in memory only.
public struct ChatKnock: Identifiable, Equatable, Sendable {
    public var id: String { message.platform.rawValue + message.channel + ":" + message.author }
    public let message: ChatInbound

    public init(message: ChatInbound) { self.message = message }

    /// What was asked, without the command word.
    public var text: String {
        let text = ToolulaDatabase.plainChatText(message.text, platform: message.platform), head = text.prefix { !$0.isWhitespace }
        return head.lowercased() == "!orkyn" ? text.dropFirst(head.count).trimmingCharacters(in: .whitespacesAndNewlines) : text
    }
}
