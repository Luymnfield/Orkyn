import Foundation
import Security

// MARK: - Credentials

/// Bot tokens live in the login Keychain. An isolated test home keeps them in a local file instead.
public struct ChatCredentials: Sendable {
    public enum Key: String, CaseIterable, Sendable {
        case slackApp = "slack.app", slackBot = "slack.bot", discordBot = "discord.bot"
    }

    private let file: URL?

    public init() {
        if let home = ProcessInfo.processInfo.environment["TOOLULA_TEST_HOME"], !home.isEmpty {
            file = URL(fileURLWithPath: home).appendingPathComponent("chat-credentials.json")
        } else {
            file = nil
        }
    }

    public func connected(_ platform: ChatPlatform) -> Bool {
        platform == .slack ? read(.slackApp) != nil && read(.slackBot) != nil : read(.discordBot) != nil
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
        }
    }

    public func disconnect(_ platform: ChatPlatform) throws {
        for key in platform == .slack ? [Key.slackApp, .slackBot] : [.discordBot] { try remove(key) }
    }

    func read(_ key: Key) -> String? {
        if let file {
            let values = (try? JSONDecoder().decode([String: String].self, from: Data(contentsOf: file))) ?? [:]
            return values[key.rawValue]
        }
        var item = query(key)
        item[kSecReturnData as String] = true
        var output: CFTypeRef?
        guard SecItemCopyMatching(item as CFDictionary, &output) == errSecSuccess, let data = output as? Data,
              let value = String(data: data, encoding: .utf8), !value.isEmpty else { return nil }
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
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.toolula.orkyn.chat",
         kSecAttrAccount as String: key.rawValue,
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

// MARK: - Gateway

/// Keeps one outbound WebSocket per connected service, so no public address is needed.
public final class ChatGateway: @unchecked Sendable {
    public enum State: Equatable, Sendable {
        case off, connecting, connected
        case failed(String)
    }

    public var onMessage: (@Sendable (ChatInbound, ChatIngest) -> Void)?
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
            let tokens: [String]? = platform == .slack
                ? credentials.read(.slackApp).flatMap { app in credentials.read(.slackBot).map { [app, $0] } }
                : credentials.read(.discordBot).map { [$0] }
            let wanted = tokens != nil && !((try? db.chatTriggers(platform: platform)) ?? []).isEmpty
            if let client = clients[platform], !wanted || client.tokens != tokens! {
                client.stop()
                clients[platform] = nil
                set(platform, .off)
            }
            guard wanted, clients[platform] == nil, let tokens else { continue }
            let client: ChatSocketClient = platform == .slack
                ? SlackSocketClient(tokens: tokens, queue: queue) : DiscordGatewayClient(tokens: tokens, queue: queue)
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
                    self.receive(task, generation: current)
                case .failure(let error):
                    self.fail(error.localizedDescription, retry: !(error is FatalChatError))
                }
            }
        }
    }

    /// Resolves the WebSocket URL.
    func open(_ done: @escaping (Result<URL, Error>) -> Void) {}

    func handle(_ text: String) {}

    func connected() {
        backoff = 2
        onState?(.connected)
    }

    func send(_ object: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: object), let text = String(data: data, encoding: .utf8) else { return }
        task?.send(.string(text)) { _ in }
    }

    func reconnect(after delay: Double = 1) {
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        generation += 1
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.connect() }
    }

    func fail(_ reason: String, retry: Bool) {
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
                    self.handle(String(decoding: data, as: UTF8.self))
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
