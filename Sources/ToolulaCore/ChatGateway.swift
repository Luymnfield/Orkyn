import Foundation
import Security

// MARK: - Credentials

/// Bot tokens live in the login Keychain. An isolated test home keeps them in a local file instead.
public struct ChatCredentials: Sendable {
    public enum Key: String, CaseIterable, Sendable {
        case slackApp = "slack.app", slackBot = "slack.bot", discordBot = "discord.bot"
        /// Shared with the Linear inbox, which stores it under its own Keychain item.
        case linear = "linear.api"
        case x = "x.api"
        case google = "google.api"
        case office = "google.office"
        case social = "social.api"
        case feishu = "feishu.app"
    }

    private let file: URL?

    public init() {
        if let home = ProcessInfo.processInfo.environment["TOOLULA_TEST_HOME"], !home.isEmpty {
            file = URL(fileURLWithPath: home).appendingPathComponent("chat-credentials.json")
        } else if let home = TestProcess.home {
            file = home.appendingPathComponent("chat-credentials.json")
        } else {
            file = nil
        }
    }

    public func connected(_ platform: ChatPlatform) -> Bool {
        keys(platform).allSatisfy(has)
    }

    func keys(_ platform: ChatPlatform) -> [Key] {
        switch platform {
        case .slack: return [.slackApp, .slackBot]
        case .discord: return [.discordBot]
        case .linear: return [.linear]
        case .feishu: return [.feishu]
        }
    }

    /// Validates the shape only. The gateway reports whether the service accepts the token.
    public func connect(_ platform: ChatPlatform, botToken: String, appToken: String? = nil) throws {
        let bot = botToken.trimmingCharacters(in: .whitespacesAndNewlines)
        switch platform {
        case .slack:
            let app = (appToken ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard bot.hasPrefix("xoxb-"), app.hasPrefix("xapp-"), bot.count < 300, app.count < 300 else {
                throw BotRuntime.Failure("Slack needs a bot token (xoxb-…) and an app-level token with connections:write (xapp-…).")
            }
            try write(.slackBot, bot)
            try write(.slackApp, app)
        case .discord:
            guard bot.count >= 50, bot.count < 200, bot.range(of: #"^[A-Za-z0-9._-]+\z"#, options: .regularExpression) != nil else {
                throw BotRuntime.Failure("Paste the bot token from the Discord Developer Portal (Bot → Reset Token).")
            }
            try write(.discordBot, bot)
        case .linear:
            guard bot.count >= 20, bot.count < 200, bot.utf8.allSatisfy({ (33...126).contains($0) }) else {
                throw BotRuntime.Failure("Paste a personal API key from Linear (Settings → Security & access → API keys).")
            }
            try write(.linear, bot)
        case .feishu:
            try setFeishu(FeishuKeys(id: (appToken ?? "").trimmingCharacters(in: .whitespacesAndNewlines), secret: bot))
        }
    }

    public func setFeishu(_ keys: FeishuKeys) throws {
        guard keys.valid else { throw BotRuntime.Failure("Feishu needs the App ID (cli_…) and the App Secret of your own app.") }
        try write(.feishu, keys.token)
    }

    /// The page that adds the Discord bot to a server. A bot token begins with the ID of its app.
    public func discordInvite() -> URL? { read(.discordBot).flatMap(Self.discordInvite) }
    static func discordInvite(_ token: String) -> URL? {
        var first = String(token.prefix { $0 != "." })
        first += String(repeating: "=", count: (4 - first.count % 4) % 4)
        guard let data = Data(base64Encoded: first), let id = String(data: data, encoding: .utf8),
              id.wholeMatch(of: #/[0-9]{15,21}/#) != nil else { return nil }
        // See channels, send messages, read history.
        return URL(string: "https://discord.com/oauth2/authorize?client_id=\(id)&scope=bot&permissions=68608")
    }

    /// Slack fills in name, permissions and events of the new app from this address.
    public static let slackSetup: URL = {
        let manifest: [String: Any] = [
            "display_information": ["name": "Orkyn"],
            "features": ["bot_user": ["display_name": "Orkyn", "always_online": false] as [String: Any]],
            "oauth_config": ["scopes": ["bot": ["chat:write", "channels:history", "groups:history"]]],
            "settings": ["event_subscriptions": ["bot_events": ["message.channels", "message.groups"]], "socket_mode_enabled": true,
                         "org_deploy_enabled": false, "token_rotation_enabled": false] as [String: Any]
        ]
        let data = (try? JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys])) ?? Data()
        var parts = URLComponents(string: "https://api.slack.com/apps")!
        parts.queryItems = [URLQueryItem(name: "new_app", value: "1"), URLQueryItem(name: "manifest_json", value: String(decoding: data, as: UTF8.self))]
        return parts.url!
    }()

    public func feishu() -> FeishuKeys? { read(.feishu).flatMap(FeishuKeys.init(token:)) }

    public func disconnect(_ platform: ChatPlatform) throws {
        for key in keys(platform) { try remove(key) }
    }

    public func x() -> XKeys? { read(.x).flatMap { try? JSONDecoder().decode(XKeys.self, from: Data($0.utf8)) } }

    public func google() -> GoogleKeys? { read(.google).flatMap { try? JSONDecoder().decode(GoogleKeys.self, from: Data($0.utf8)) } }

    public var hasOffice: Bool { has(.office) }
    public var hasGoogle: Bool { has(.google) }
    /// Whether any place to publish is saved.
    public var hasServices: Bool { has(.x) || has(.google) || has(.social) }

    /// Mail and calendar. A separate permission of its own.
    public func office() -> GoogleKeys? { read(.office).flatMap { try? JSONDecoder().decode(GoogleKeys.self, from: Data($0.utf8)) } }

    public func setOffice(_ keys: GoogleKeys?) throws {
        guard let keys else { return try remove(.office) }
        try write(.office, String(decoding: JSONEncoder().encode(keys), as: UTF8.self))
    }

    public func setGoogle(_ keys: GoogleKeys?) throws {
        guard let keys else { return try remove(.google) }
        try write(.google, String(decoding: JSONEncoder().encode(keys), as: UTF8.self))
    }

    public func social() -> [SocialService: SocialKeys] {
        let list = read(.social).flatMap { try? JSONDecoder().decode([SocialKeys].self, from: Data($0.utf8)) } ?? []
        return Dictionary(list.map { ($0.service, $0) }) { $1 }
    }

    /// `nil` disconnects this service and leaves the others.
    public func setSocial(_ service: SocialService, _ keys: SocialKeys?) throws {
        var all = social()
        all[service] = keys
        guard !all.isEmpty else { return try remove(.social) }
        try write(.social, String(decoding: JSONEncoder().encode(all.values.sorted { $0.service.rawValue < $1.service.rawValue }), as: UTF8.self))
    }

    /// `nil` disconnects.
    public func setX(_ keys: XKeys?) throws {
        guard let keys else { return try remove(.x) }
        try write(.x, String(decoding: JSONEncoder().encode(keys), as: UTF8.self))
    }

    /// Whether something is saved. Never makes macOS ask for a password.
    func has(_ key: Key) -> Bool { file == nil ? KeychainItems.exists(query(key)) : read(key) != nil }

    func read(_ key: Key) -> String? {
        if let file {
            let values = (try? JSONDecoder().decode([String: String].self, from: Data(contentsOf: file))) ?? [:]
            return values[key.rawValue]
        }
        guard let data = KeychainItems.copy(query(key)).data, let value = String(data: data, encoding: .utf8), !value.isEmpty else { return nil }
        return value
    }

    private func write(_ key: Key, _ value: String) throws {
        if let file {
            var values = (try? JSONDecoder().decode([String: String].self, from: Data(contentsOf: file))) ?? [:]
            values[key.rawValue] = value
            try JSONEncoder().encode(values).write(to: file, options: [.atomic])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            return
        }
        try remove(key)
        var item = query(key)
        item[kSecValueData as String] = Data(value.utf8)
        item[kSecAttrLabel as String] = "Orkyn · " + key.rawValue
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else {
            throw BotRuntime.Failure("Could not save the token to the Keychain.")
        }
    }

    private func remove(_ key: Key) throws {
        if let file {
            var values = (try? JSONDecoder().decode([String: String].self, from: Data(contentsOf: file))) ?? [:]
            values[key.rawValue] = nil
            try JSONEncoder().encode(values).write(to: file, options: [.atomic])
            return
        }
        let status = SecItemDelete(query(key) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw BotRuntime.Failure("Could not remove the token from the Keychain.")
        }
    }

    private func query(_ key: Key) -> [String: Any] {
        // The Linear inbox saved its key first; both features use that one item.
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: AppEdition.keychain(key == .linear ? "com.toolula.ai.linear" : "com.toolula.orkyn.chat"),
         kSecAttrAccount as String: key == .linear ? "personal" : key.rawValue,
         kSecAttrSynchronizable as String: false]
    }
}

// MARK: - Posting

/// Posts with the stored bot tokens. In a test home it appends to chat-outbox.jsonl and never touches the network.
public struct ChatHTTPPoster: ChatPoster {
    let credentials: ChatCredentials
    let session: URLSession

    public init(credentials: ChatCredentials = ChatCredentials(), session: URLSession = .shared) {
        self.credentials = credentials
        self.session = session
    }

    /// Live services only for the real data home. A test home gets the outbox fixture; other layouts get nothing.
    public static func automatic(layout: CorePathLayout = .default) -> ChatPoster? {
        if let home = ProcessInfo.processInfo.environment["TOOLULA_TEST_HOME"], !home.isEmpty {
            return ChatFixturePoster(home: URL(fileURLWithPath: home))
        }
        return layout.root == CorePathLayout.default.root ? ChatHTTPPoster() : nil
    }

    public func post(platform: ChatPlatform, channel: String, thread: String, text: String) throws -> String? {
        var request: URLRequest
        switch platform {
        case .slack:
            guard let token = credentials.read(.slackBot) else { throw ChatPostError.missingToken(.slack) }
            request = URLRequest(url: URL(string: "https://slack.com/api/chat.postMessage")!)
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            // Escaping keeps model output from producing @channel or user mentions.
            let safe = text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
            request.httpBody = try JSONSerialization.data(withJSONObject: [
                "channel": channel, "thread_ts": thread, "text": safe, "unfurl_links": false, "unfurl_media": false
            ])
        case .discord:
            guard let token = credentials.read(.discordBot) else { throw ChatPostError.missingToken(.discord) }
            request = URLRequest(url: URL(string: "https://discord.com/api/v10/channels/\(channel)/messages")!)
            request.setValue("Bot " + token, forHTTPHeaderField: "Authorization")
            request.httpBody = try JSONSerialization.data(withJSONObject: [
                "content": text,
                "allowed_mentions": ["parse": [String]()],
                "message_reference": ["message_id": thread, "fail_if_not_exists": false]
            ])
        case .feishu:
            guard let keys = credentials.feishu() else { throw ChatPostError.missingToken(.feishu) }
            guard thread.wholeMatch(of: #/om_[A-Za-z0-9_-]{4,100}/#) != nil else { throw ChatPostError.failed("Missing Feishu message for this reply.") }
            // Nothing has been posted yet, so a failure here is never uncertain.
            guard let answer = try? FeishuAPI.read(Self.send(FeishuAPI.token(keys), session: session).0),
                  let token = answer["tenant_access_token"] as? String else { throw ChatPostError.failed("Could not sign in to Feishu.") }
            request = try FeishuAPI.request(keys, "/open-apis/im/v1/messages/\(thread)/reply", token: token, body: FeishuAPI.reply(text, to: thread))
        case .linear:
            guard let key = credentials.read(.linear) else { throw ChatPostError.missingToken(.linear) }
            let parts = thread.split(separator: "/").map(String.init)
            guard parts.count == 2 else { throw ChatPostError.failed("Missing Linear issue for this reply.") }
            request = URLRequest(url: URL(string: "https://api.linear.app/graphql")!)
            request.setValue(key, forHTTPHeaderField: "Authorization")
            request.httpBody = try JSONSerialization.data(withJSONObject: [
                "query": "mutation OrkynReply($input: CommentCreateInput!) { commentCreate(input: $input) { success comment { url } } }",
                "variables": ["input": ["issueId": parts[0], "parentId": parts[1], "body": text]]
            ])
        }
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        let (data, response) = try Self.send(request, session: session)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        switch platform {
        case .slack:
            guard status == 200 else { throw status >= 500 ? ChatPostError.uncertain : ChatPostError.failed("Slack returned HTTP \(status).") }
            guard json["ok"] as? Bool == true else {
                throw ChatPostError.failed("Slack: " + (json["error"] as? String ?? "unknown error"))
            }
            return nil
        case .discord:
            guard (200..<300).contains(status) else {
                if status >= 500 { throw ChatPostError.uncertain }
                throw ChatPostError.failed("Discord returned HTTP \(status)" + ((json["message"] as? String).map { ": " + $0 } ?? "."))
            }
            return nil
        case .feishu:
            guard status < 500, let code = json["code"] as? Int else { throw ChatPostError.uncertain }
            guard code == 0 else { throw ChatPostError.failed("Feishu: \(json["msg"] as? String ?? "error") (\(code))") }
            return nil
        case .linear:
            if status >= 500 { throw ChatPostError.uncertain }
            if status == 401 || status == 403 { throw ChatPostError.failed("Linear rejected the API key.") }
            let created = (json["data"] as? [String: Any])?["commentCreate"] as? [String: Any]
            guard status == 200, created?["success"] as? Bool == true else {
                let message = ((json["errors"] as? [[String: Any]])?.first?["message"] as? String) ?? "HTTP \(status)"
                throw ChatPostError.failed("Linear: " + message)
            }
            return (created?["comment"] as? [String: Any])?["url"] as? String
        }
    }

    /// Failures after the request may have reached the service are uncertain, not failed.
    static func send(_ request: URLRequest, session: URLSession) throws -> (Data, URLResponse) {
        let done = DispatchSemaphore(value: 0)
        final class Box: @unchecked Sendable { var result: Result<(Data, URLResponse), Error> = .failure(ChatPostError.uncertain) }
        let box = Box()
        session.dataTask(with: request) { data, response, error in
            if let data, let response { box.result = .success((data, response)) } else { box.result = .failure(error ?? ChatPostError.uncertain) }
            done.signal()
        }.resume()
        done.wait()
        switch box.result {
        case .success(let value): return value
        case .failure(let error as URLError):
            switch error.code {
            case .notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .secureConnectionFailed:
                throw ChatPostError.failed("Could not reach the service. Check the network.")
            default:
                throw ChatPostError.uncertain
            }
        case .failure(let error): throw error
        }
    }
}

/// Test transport. `chat-fail` in the home holds "uncertain" or a failure reason for the next post.
struct ChatFixturePoster: ChatPoster {
    let home: URL

    func post(platform: ChatPlatform, channel: String, thread: String, text: String) throws -> String? {
        let fail = home.appendingPathComponent("chat-fail")
        if let reason = try? String(contentsOf: fail, encoding: .utf8) {
            try? FileManager.default.removeItem(at: fail)
            let value = reason.trimmingCharacters(in: .whitespacesAndNewlines)
            throw value == "uncertain" ? ChatPostError.uncertain : ChatPostError.failed(value)
        }
        let line = try JSONSerialization.data(withJSONObject: ["platform": platform.rawValue, "channel": channel,
                                                               "thread": thread, "text": text], options: [.sortedKeys])
        let outbox = home.appendingPathComponent("chat-outbox.jsonl")
        if !FileManager.default.fileExists(atPath: outbox.path) { FileManager.default.createFile(atPath: outbox.path, contents: nil) }
        let handle = try FileHandle(forWritingTo: outbox)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: line + Data("\n".utf8))
        return nil
    }
}

// MARK: - Frames

/// Slack Socket Mode envelopes. Every envelope must be acknowledged within three seconds.
enum SlackFrame {
    struct Result: Equatable { var ack: String?; var message: ChatInbound?; var reconnect = false; var hello = false }

    static func parse(_ text: String) -> Result {
        guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { return Result() }
        var result = Result(ack: object["envelope_id"] as? String)
        switch object["type"] as? String {
        case "hello": result.hello = true
        case "disconnect": result.reconnect = true
        case "events_api":
            guard let payload = object["payload"] as? [String: Any], let event = payload["event"] as? [String: Any],
                  event["type"] as? String == "message", let channel = event["channel"] as? String,
                  let ts = event["ts"] as? String, let text = event["text"] as? String else { break }
            // Edits, joins and other subtypes are not new requests. Bot posts include our own replies.
            let subtype = event["subtype"] as? String
            guard subtype == nil || subtype == "thread_broadcast" else { break }
            let user = event["user"] as? String ?? ""
            result.message = ChatInbound(platform: .slack, workspace: payload["team_id"] as? String ?? "", channel: channel,
                                         id: channel + "/" + ts, thread: event["thread_ts"] as? String ?? ts,
                                         author: user, authorName: "", text: text,
                                         fromBot: event["bot_id"] != nil || user.isEmpty)
        default: break
        }
        return result
    }
}

/// Discord Gateway v10 payloads.
enum DiscordFrame: Equatable {
    case hello(interval: Int)
    case heartbeatAck
    case heartbeatRequest
    case ready
    case message(ChatInbound, sequence: Int?)
    case dispatch(sequence: Int?)
    case reconnect
    case invalidSession
    case other

    /// GUILD_MESSAGES and MESSAGE_CONTENT. The second is privileged and must be enabled in the portal.
    static let intents = (1 << 9) | (1 << 15)

    static func parse(_ text: String) -> DiscordFrame {
        guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let op = object["op"] as? Int else { return .other }
        let data = object["d"] as? [String: Any]
        switch op {
        case 10: return .hello(interval: data?["heartbeat_interval"] as? Int ?? 41_250)
        case 11: return .heartbeatAck
        case 1: return .heartbeatRequest
        case 7: return .reconnect
        case 9: return .invalidSession
        case 0:
            let sequence = object["s"] as? Int
            if object["t"] as? String == "READY" { return .ready }
            guard object["t"] as? String == "MESSAGE_CREATE", let data, let id = data["id"] as? String,
                  let channel = data["channel_id"] as? String, let author = data["author"] as? [String: Any],
                  let user = author["id"] as? String else { return .dispatch(sequence: sequence) }
            let name = author["global_name"] as? String ?? author["username"] as? String ?? ""
            return .message(ChatInbound(platform: .discord, workspace: data["guild_id"] as? String ?? "", channel: channel,
                                        id: id, thread: id, author: user, authorName: name,
                                        text: data["content"] as? String ?? "",
                                        fromBot: author["bot"] as? Bool == true || data["webhook_id"] != nil),
                            sequence: sequence)
        default: return .other
        }
    }
}

/// Linear issue comments from one poll. Comments by integrations are marked as bot messages.
enum LinearFrame {
    static func parse(_ data: Data) throws -> [ChatInbound] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LinearPollError.retry("Linear sent an unreadable response.")
        }
        if let errors = object["errors"] as? [[String: Any]], !errors.isEmpty {
            let codes = errors.compactMap { ($0["extensions"] as? [String: Any])?["code"] as? String }
            if codes.contains("AUTHENTICATION_ERROR") { throw LinearPollError.fatal("Linear rejected the API key.") }
            throw LinearPollError.retry("Linear: " + (errors.first?["message"] as? String ?? "query failed"))
        }
        guard let comments = ((object["data"] as? [String: Any])?["comments"] as? [String: Any])?["nodes"] as? [[String: Any]]
        else { throw LinearPollError.retry("Linear sent an unreadable response.") }
        return comments.compactMap { node in
            guard let id = node["id"] as? String, let body = node["body"] as? String,
                  let issue = node["issue"] as? [String: Any], let issueID = issue["id"] as? String,
                  let team = (issue["team"] as? [String: Any])?["key"] as? String else { return nil }
            let user = node["user"] as? [String: Any]
            let root = (node["parent"] as? [String: Any])?["id"] as? String ?? id
            let title = (issue["identifier"] as? String ?? "") + " · " + (issue["title"] as? String ?? "")
            return ChatInbound(platform: .linear, workspace: node["url"] as? String ?? issue["url"] as? String ?? "",
                               channel: team, id: id, thread: issueID + "/" + root,
                               author: (user?["email"] as? String ?? user?["id"] as? String ?? "").lowercased(),
                               authorName: user?["name"] as? String ?? "", text: body,
                               fromBot: user == nil || node["botActor"] is [String: Any], context: title)
        }
    }

    /// Team keys are validated before they reach the query, and the date is ours.
    static func query(teams: [String], since: Date) -> String {
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let keys = teams.filter { ChatPlatform.linear.validChannel($0) }.map { "\"\($0)\"" }.joined(separator: ",")
        return """
            query OrkynComments { comments(first: 50, orderBy: createdAt, filter: { createdAt: { gt: "\(format.string(from: since))" }, \
            issue: { team: { key: { in: [\(keys)] } } } }) { nodes { id body createdAt url parent { id } user { id name email } \
            botActor { id } issue { id identifier title url team { key } } } } }
            """
    }
}

enum LinearPollError: Error {
    case retry(String)
    case fatal(String)
}

// MARK: - Gateway

/// Keeps one outbound WebSocket per connected service, so no public address is needed.
public final class ChatGateway: @unchecked Sendable {
    public enum State: Equatable, Sendable {
        case off, connecting, connected
        case failed(String)
    }

    public var onMessage: (@Sendable (ChatInbound, ChatIngest) -> Void)?
    /// Someone wrote to the app who has no way in yet.
    public var onKnock: (@Sendable (ChatKnock) -> Void)?
    public var onStateChange: (@Sendable (ChatPlatform, State) -> Void)?

    private let db: ToolulaDatabase
    private let credentials: ChatCredentials
    private let queue = DispatchQueue(label: "orkyn.chat.gateway")
    private var clients: [ChatPlatform: ChatSocketClient] = [:]
    private var states: [ChatPlatform: State] = [:]
    private var timer: DispatchSourceTimer?

    public init(db: ToolulaDatabase, credentials: ChatCredentials = ChatCredentials()) {
        self.db = db
        self.credentials = credentials
    }

    public func state(_ platform: ChatPlatform) -> State { queue.sync { states[platform] ?? .off } }

    /// Reconciles now and every 20 seconds, so changes made by the CLI are picked up too.
    public func start() {
        queue.async { [self] in
            guard timer == nil else { return }
            let source = DispatchSource.makeTimerSource(queue: queue)
            source.schedule(deadline: .now(), repeating: 20)
            source.setEventHandler { [weak self] in self?.reconcile() }
            timer = source
            source.resume()
        }
    }

    public func refresh() { queue.async { [weak self] in self?.reconcile() } }

    public func stop() {
        queue.sync {
            timer?.cancel()
            timer = nil
            for client in clients.values { client.stop() }
            clients.removeAll()
            for platform in ChatPlatform.allCases { set(platform, .off) }
        }
    }

    private func reconcile() {
        for platform in ChatPlatform.allCases {
            let values = credentials.keys(platform).compactMap { credentials.read($0) }
            let tokens: [String]? = values.count == credentials.keys(platform).count ? values : nil
            // A chat is chosen by its first message, so these listen at once. Linear is asked for chosen teams only.
            let wanted = tokens != nil && (platform != .linear || !((try? db.chatTriggers(platform: platform)) ?? []).isEmpty)
            if let client = clients[platform], !wanted || client.tokens != tokens! {
                client.stop()
                clients[platform] = nil
                set(platform, .off)
            }
            guard wanted, clients[platform] == nil, let tokens else { continue }
            let client: ChatSocketClient
            switch platform {
            case .slack: client = SlackSocketClient(tokens: tokens, queue: queue)
            case .discord: client = DiscordGatewayClient(tokens: tokens, queue: queue)
            case .feishu: client = FeishuSocketClient(tokens: tokens, queue: queue)
            case .linear: client = LinearPollClient(tokens: tokens, queue: queue) { [weak self] in
                    ((try? self?.db.chatTriggers(platform: .linear)) ?? []).map(\.channel)
                }
            }
            client.onState = { [weak self] state in self?.set(platform, state) }
            client.onMessage = { [weak self] message in self?.deliver(message) }
            clients[platform] = client
            client.start()
        }
    }

    private func set(_ platform: ChatPlatform, _ state: State) {
        guard states[platform] != state else { return }
        states[platform] = state
        onStateChange?(platform, state)
    }

    private func deliver(_ message: ChatInbound) {
        let outcome: ChatIngest
        do { outcome = try db.ingestChat(message) } catch { outcome = .ignored("Could not record: \(error.localizedDescription)") }
        if case .queued = outcome { clients[message.platform]?.accepted(message) }
        if !message.fromBot, (try? db.chatKnocks(message)) == true { onKnock?(ChatKnock(message: message)) }
        guard outcome != .unconfigured else { return }
        onMessage?(message, outcome)
    }
}

/// Shared reconnect handling. Runs entirely on the gateway queue.
class ChatSocketClient: @unchecked Sendable {
    let tokens: [String]
    let queue: DispatchQueue
    var onState: ((ChatGateway.State) -> Void)?
    var onMessage: ((ChatInbound) -> Void)?
    var task: URLSessionWebSocketTask?
    private var stopped = false
    private var backoff: Double = 2
    private var generation = 0

    init(tokens: [String], queue: DispatchQueue) {
        self.tokens = tokens
        self.queue = queue
    }

    func start() { connect() }

    func stop() {
        stopped = true
        generation += 1
        ended()
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
    }

    func connect() {
        guard !stopped else { return }
        generation += 1
        let current = generation
        onState?(.connecting)
        open { [weak self] result in
            self?.queue.async {
                guard let self, current == self.generation, !self.stopped else { return }
                switch result {
                case .success(let url):
                    let task = URLSession.shared.webSocketTask(with: url)
                    self.task = task
                    task.resume()
                    self.opened()
                    self.receive(task, generation: current)
                case .failure(let error):
                    self.fail(error.localizedDescription, retry: !(error is FatalChatError))
                }
            }
        }
    }

    /// Resolves the WebSocket URL.
    func open(_ done: @escaping (Result<URL, Error>) -> Void) {}

    /// The socket was started, or is gone.
    func opened() {}
    func ended() {}

    func handle(_ text: String) {}
    func handle(_ data: Data) { handle(String(decoding: data, as: UTF8.self)) }

    /// The message became a request.
    func accepted(_ message: ChatInbound) {}

    func connected() {
        backoff = 2
        onState?(.connected)
    }

    func send(_ object: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: object), let text = String(data: data, encoding: .utf8) else { return }
        task?.send(.string(text)) { _ in }
    }

    func send(_ data: Data) { task?.send(.data(data)) { _ in } }

    func reconnect(after delay: Double = 1) {
        ended()
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        generation += 1
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.connect() }
    }

    func fail(_ reason: String, retry: Bool) {
        ended()
        onState?(.failed(reason))
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        guard retry, !stopped else { stopped = true; return }
        let delay = backoff
        backoff = min(backoff * 2, 120)
        generation += 1
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.connect() }
    }

    private func receive(_ task: URLSessionWebSocketTask, generation current: Int) {
        task.receive { [weak self] result in
            self?.queue.async {
                guard let self, current == self.generation, !self.stopped else { return }
                switch result {
                case .success(.string(let text)):
                    self.handle(text)
                case .success(.data(let data)):
                    self.handle(data)
                case .success:
                    break
                case .failure:
                    self.closed(code: task.closeCode.rawValue)
                    return
                }
                if current == self.generation { self.receive(task, generation: current) }
            }
        }
    }

    func closed(code: Int) { fail("Connection closed", retry: true) }

    static func fetchJSON(_ request: URLRequest, _ done: @escaping (Result<[String: Any], Error>) -> Void) {
        URLSession.shared.dataTask(with: request) { data, response, error in
            if let error { return done(.failure(error)) }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let json = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
            if status == 401 || status == 403 { return done(.failure(FatalChatError("The service rejected the token."))) }
            guard status == 200 else { return done(.failure(BotRuntime.Failure("HTTP \(status)"))) }
            done(.success(json))
        }.resume()
    }
}

struct FatalChatError: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

final class SlackSocketClient: ChatSocketClient, @unchecked Sendable {
    override func open(_ done: @escaping (Result<URL, Error>) -> Void) {
        var request = URLRequest(url: URL(string: "https://slack.com/api/apps.connections.open")!, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("Bearer " + tokens[0], forHTTPHeaderField: "Authorization")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        Self.fetchJSON(request) { result in
            done(result.flatMap { json in
                if json["ok"] as? Bool == true, let url = (json["url"] as? String).flatMap(URL.init(string:)) { return .success(url) }
                let error = json["error"] as? String ?? "unknown error"
                let fatal = ["invalid_auth", "not_authed", "account_inactive", "token_revoked", "not_allowed_token_type"].contains(error)
                return .failure(fatal ? FatalChatError("Slack rejected the app token (\(error)).") : BotRuntime.Failure("Slack: \(error)"))
            })
        }
    }

    override func handle(_ text: String) {
        let frame = SlackFrame.parse(text)
        if let ack = frame.ack { send(["envelope_id": ack]) }
        if frame.hello { connected() }
        if let message = frame.message { onMessage?(message) }
        if frame.reconnect { reconnect() }
    }
}

final class DiscordGatewayClient: ChatSocketClient, @unchecked Sendable {
    private var sequence: Int?
    private var heartbeat: DispatchSourceTimer?
    private var acknowledged = true

    override func open(_ done: @escaping (Result<URL, Error>) -> Void) {
        done(.success(URL(string: "wss://gateway.discord.gg/?v=10&encoding=json")!))
    }

    override func stop() {
        heartbeat?.cancel()
        heartbeat = nil
        super.stop()
    }

    override func reconnect(after delay: Double = 1) {
        heartbeat?.cancel()
        heartbeat = nil
        sequence = nil
        super.reconnect(after: delay)
    }

    override func handle(_ text: String) {
        switch DiscordFrame.parse(text) {
        case .hello(let interval):
            startHeartbeat(milliseconds: interval)
            send(["op": 2, "d": ["token": tokens[0], "intents": DiscordFrame.intents,
                                 "properties": ["os": "macos", "browser": "orkyn", "device": "orkyn"]]])
        case .heartbeatAck: acknowledged = true
        case .heartbeatRequest: beat()
        case .ready: connected()
        case .message(let message, let seq):
            sequence = seq ?? sequence
            onMessage?(message)
        case .dispatch(let seq): sequence = seq ?? sequence
        case .reconnect: reconnect()
        case .invalidSession: reconnect(after: Double.random(in: 1...5))
        case .other: break
        }
    }

    override func closed(code: Int) {
        heartbeat?.cancel()
        heartbeat = nil
        switch code {
        case 4004: fail("Discord rejected the bot token.", retry: false)
        case 4014: fail("Enable Message Content Intent for the bot in the Discord Developer Portal.", retry: false)
        case 4013: fail("Discord rejected the gateway intents.", retry: false)
        default: fail("Connection closed", retry: true)
        }
    }

    private func startHeartbeat(milliseconds: Int) {
        heartbeat?.cancel()
        acknowledged = true
        let interval = Double(max(milliseconds, 1000)) / 1000
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + interval * Double.random(in: 0.1...1), repeating: interval)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            // A missed acknowledgement means a zombie connection.
            guard self.acknowledged else { self.reconnect(); return }
            self.beat()
        }
        heartbeat = timer
        timer.resume()
    }

    private func beat() {
        acknowledged = false
        send(["op": 1, "d": sequence.map { $0 as Any } ?? NSNull()])
    }
}

/// Linear has no socket for personal keys and webhooks need a public address, so poll comments every 30 seconds.
final class LinearPollClient: ChatSocketClient, @unchecked Sendable {
    static let interval: Double = 30
    private let teams: () -> [String]
    private var since = Date().addingTimeInterval(-10 * 60)
    /// Comments already handed to ingest. The window overlaps by a few seconds, so this keeps delivery single.
    private var seen: [String] = []
    private var running = false
    private var delay = LinearPollClient.interval

    init(tokens: [String], queue: DispatchQueue, teams: @escaping () -> [String]) {
        self.teams = teams
        super.init(tokens: tokens, queue: queue)
    }

    override func start() {
        running = true
        onState?(.connecting)
        poll()
    }

    override func stop() { running = false }

    private func poll() {
        guard running else { return }
        let keys = teams()
        guard !keys.isEmpty else { return schedule() }
        var request = URLRequest(url: URL(string: "https://api.linear.app/graphql")!, timeoutInterval: 25)
        request.httpMethod = "POST"
        request.setValue(tokens[0], forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let started = Date()
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["query": LinearFrame.query(teams: keys, since: since.addingTimeInterval(-5))])
        URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            self?.queue.async {
                guard let self, self.running else { return }
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                do {
                    if status == 401 || status == 403 { throw LinearPollError.fatal("Linear rejected the API key.") }
                    guard error == nil, let data, status == 200 || status == 400 else {
                        throw LinearPollError.retry(status == 429 ? "Linear rate limit reached." : "Could not reach Linear.")
                    }
                    for message in try LinearFrame.parse(data) where !self.seen.contains(message.id) {
                        self.seen.append(message.id)
                        self.onMessage?(message)
                    }
                    self.seen = Array(self.seen.suffix(500))
                    self.since = started
                    self.delay = Self.interval
                    self.connected()
                    self.schedule()
                } catch LinearPollError.fatal(let reason) {
                    self.running = false
                    self.onState?(.failed(reason))
                } catch LinearPollError.retry(let reason) {
                    self.onState?(.failed(reason))
                    self.delay = min(self.delay * 2, 300)
                    self.schedule()
                } catch {
                    self.schedule()
                }
            }
        }.resume()
    }

    private func schedule() {
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.poll() }
    }
}
