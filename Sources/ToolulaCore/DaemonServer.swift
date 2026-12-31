import Foundation
import Network

// MARK: - Daemon Runtime Metadata & Discovery

public struct PelorusDaemonDescriptor: Codable, Sendable, Equatable {
    public var host: String
    public var port: UInt16
    public var pid: Int32
    public var startedAt: Date
    public var rootPath: String

    public init(host: String, port: UInt16, pid: Int32, startedAt: Date = Date(), rootPath: String) {
        self.host = host
        self.port = port
        self.pid = pid
        self.startedAt = startedAt
        self.rootPath = rootPath
    }

    public var baseURLString: String {
        let address = host.contains(":") ? "[\(host)]" : host
        return "http://\(address):\(port)"
    }
}

public struct DaemonEventPayload: Codable, Sendable {
    public var event: String
    public var timestamp: Date
    public var data: [String: OrkynJSONValue]

    public init(event: String, timestamp: Date = Date(), data: [String: OrkynJSONValue] = [:]) {
        self.event = event
        self.timestamp = timestamp
        self.data = data
    }
}

// MARK: - Outbound Webhook Dispatcher

public enum ConnectorDispatcher {
    /// Dispatches a JSON notification to any HTTP(S) webhook targets attached to a Bot.
    /// Includes both `text` (Slack-compatible) and `content` (Discord-compatible) plus structured Orkyn fields.
    public static func notifyBotRun(
        bot: BotRecord,
        status: String,
        reason: String,
        summary: String,
        changedFiles: Int = 0
    ) {
        let targets = bot.connectors.filter {
            $0.enabled && $0.isOutbound
        }
        guard !targets.isEmpty else { return }

        let message = "[Orkyn · \(bot.name)] [\(status)] (\(reason)) \(summary)"
        let payload: [String: Any] = [
            "source": "pelorus",
            "botId": bot.id,
            "botName": bot.name,
            "role": bot.role,
            "status": status,
            "triggerReason": reason,
            "changedFiles": changedFiles,
            "summary": summary,
            "text": message,
            "content": message
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return }

        for binding in targets {
            guard let url = URL(string: binding.target) else { continue }
            var req = URLRequest(url: url, timeoutInterval: 8)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
            URLSession.shared.dataTask(with: req) { _, _, _ in }.resume()
        }
    }
}

// MARK: - Inbound HTTP / SSE Daemon Server

public final class PelorusDaemonServer: @unchecked Sendable {
    public let db: ToolulaDatabase
    public let workspaces: WorkspaceManager
    public let layout: CorePathLayout
    public let plugins: OrkynPluginManager
    private let remote: RemoteWorkspace?
    private var publicAuthority: String?
    /// The one other name under which the phone page may be opened, such as `mac.example.ts.net:50123`.
    public func allow(authority: String?) { lock.withLock { publicAuthority = remote == nil ? nil : authority?.lowercased() } }

    public let host: String
    public private(set) var boundPort: UInt16 = 0
    public private(set) var isRunning = false
    public var startedAt: Date?

    public var onBotTriggered: (@Sendable (_ bot: BotRecord, _ run: BotRunRecord, _ prompt: String?) -> Void)?
    public var onMailboxResolved: (@Sendable (_ itemId: String, _ approved: Bool, _ note: String?) -> Void)?
    public var onConnectorIngested: (@Sendable (_ event: ConnectorEventRecord) -> Void)?
    /// Outbound Slack and Discord connections. Not started in an isolated test home.
    public private(set) lazy var chat = ChatGateway(db: db)

    private let queue = DispatchQueue(label: "pelorus.daemon.server", qos: .userInitiated)
    private let lock = NSLock()
    private var listener: NWListener?
    private var sseConnections: [ObjectIdentifier: NWConnection] = [:]
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private let requestedPort: UInt16
    public var onSSEClientCountChanged: (@Sendable (Int) -> Void)?

    public static let defaultPort: UInt16 = AppEdition.isBeta ? 49211 : 49210

    public init(
        db: ToolulaDatabase,
        layout: CorePathLayout = .default,
        host: String = "127.0.0.1",
        port: UInt16 = defaultPort,
        remote: RemoteWorkspace? = nil
    ) {
        self.db = db
        self.layout = layout
        self.workspaces = WorkspaceManager(store: db, layout: layout)
        self.plugins = OrkynPluginManager(layout: layout)
        self.host = host.lowercased() == "localhost" ? "127.0.0.1" : host
        self.requestedPort = port
        self.remote = remote
    }

    public static func descriptorURL(layout: CorePathLayout = .default) -> URL {
        layout.data.appendingPathComponent("pelorus-daemon.json")
    }

    public static func readRunningDescriptor(layout: CorePathLayout = .default) -> PelorusDaemonDescriptor? {
        guard let data = try? Data(contentsOf: descriptorURL(layout: layout)) else { return nil }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        guard let desc = try? dec.decode(PelorusDaemonDescriptor.self, from: data),
              desc.pid > 0, desc.port > 0, desc.rootPath == layout.root.path,
              ["127.0.0.1", "::1"].contains(desc.host) else { return nil }
        // Confirm process is still alive
        if Darwin.kill(desc.pid, 0) != 0 && errno != EPERM {
            return nil
        }
        return desc
    }

    @discardableResult
    public func start(waitTimeout: TimeInterval = 5.0) throws -> PelorusDaemonDescriptor {
        if isRunning, let startedAt {
            return PelorusDaemonDescriptor(
                host: host,
                port: boundPort,
                pid: ProcessInfo.processInfo.processIdentifier,
                startedAt: startedAt,
                rootPath: layout.root.path
            )
        }

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        guard host == "127.0.0.1" || host == "::1" else {
            throw NSError(domain: "PelorusDaemon", code: -2, userInfo: [
                NSLocalizedDescriptionKey: "The local daemon requires 127.0.0.1, localhost or ::1."
            ])
        }
        if let ipHost = IPv4Address(host) {
            params.requiredLocalEndpoint = NWEndpoint.hostPort(
                host: .ipv4(ipHost),
                port: NWEndpoint.Port(rawValue: requestedPort) ?? .any
            )
        } else if let v6Host = IPv6Address(host) {
            params.requiredLocalEndpoint = NWEndpoint.hostPort(
                host: .ipv6(v6Host),
                port: NWEndpoint.Port(rawValue: requestedPort) ?? .any
            )
        }

        // On macOS Network.framework, passing a non-zero port to both `requiredLocalEndpoint` and `on:` fails with EINVAL.
        let listener = params.requiredLocalEndpoint != nil
            ? try NWListener(using: params)
            : try NWListener(using: params, on: NWEndpoint.Port(rawValue: requestedPort) ?? .any)

        let readySem = DispatchSemaphore(value: 0)
        var startupError: Error?

        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener else { return }
            switch state {
            case .ready:
                self.lock.lock()
                self.boundPort = listener.port?.rawValue ?? self.requestedPort
                self.isRunning = true
                self.startedAt = Date()
                self.lock.unlock()
                readySem.signal()
            case .failed(let err), .waiting(let err):
                startupError = err
                readySem.signal()
            default:
                break
            }
        }

        listener.newConnectionHandler = { [weak self] conn in
            self?.acceptConnection(conn)
        }

        self.listener = listener
        listener.start(queue: queue)

        if readySem.wait(timeout: .now() + waitTimeout) == .timedOut {
            listener.cancel()
            throw NSError(domain: "PelorusDaemon", code: -1, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for daemon listener"])
        }
        if let startupError {
            listener.cancel()
            throw startupError
        }

        let desc = PelorusDaemonDescriptor(
            host: host,
            port: boundPort,
            pid: ProcessInfo.processInfo.processIdentifier,
            startedAt: startedAt ?? Date(),
            rootPath: layout.root.path
        )
        if remote != nil { return desc }
        do {
            try writeDescriptor(desc)
        } catch {
            stop()
            throw error
        }
        if (ProcessInfo.processInfo.environment["TOOLULA_TEST_HOME"] ?? "").isEmpty, layout.root == CorePathLayout.default.root {
            chat.onMessage = { [weak self] message, outcome in self?.finishChat(message, outcome) }
            chat.start()
        }
        return desc
    }

    public func stop() {
        if let remote { remote.stop() } else { chat.stop() }
        listener?.cancel()
        listener = nil

        lock.lock()
        let conns = Array(connections.values)
        connections.removeAll()
        sseConnections.removeAll()
        isRunning = false
        if remote == nil { removeOwnDescriptor() }
        boundPort = 0
        startedAt = nil
        lock.unlock()

        for c in conns { c.cancel() }
        onSSEClientCountChanged?(0)
    }

    public var sseClientCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return sseConnections.count
    }

    public func broadcastSSE(event: String, data: [String: OrkynJSONValue] = [:]) {
        guard let frame = eventFrame(event: event, data: data) else { return }
        lock.lock()
        let conns = Array(sseConnections.values)
        lock.unlock()
        for conn in conns {
            conn.send(content: frame, completion: .contentProcessed { error in
                if error != nil { conn.cancel() }
            })
        }
    }

    private func eventFrame(event: String, data: [String: OrkynJSONValue]) -> Data? {
        let payload = DaemonEventPayload(event: event, data: data)
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        guard let jsonData = try? enc.encode(payload),
              let jsonText = String(data: jsonData, encoding: .utf8) else { return nil }
        return Data("event: \(event)\ndata: \(jsonText)\n\n".utf8)
    }

    private func writeDescriptor(_ desc: PelorusDaemonDescriptor) throws {
        try layout.ensureDirectories()
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        try enc.encode(desc).write(to: Self.descriptorURL(layout: layout), options: .atomic)
    }

    private func removeOwnDescriptor() {
        let url = Self.descriptorURL(layout: layout)
        if let data = try? Data(contentsOf: url) {
            let dec = JSONDecoder()
            dec.dateDecodingStrategy = .iso8601
            if let existing = try? dec.decode(PelorusDaemonDescriptor.self, from: data),
               existing.pid == ProcessInfo.processInfo.processIdentifier, existing.port == boundPort {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    // MARK: - Connection & HTTP Parsing

    private struct ParsedHTTPRequest {
        let method: String
        let path: String
        let query: [String: String]
        let headers: [String: String]
        let body: Data
    }

    private func acceptConnection(_ conn: NWConnection) {
        lock.lock()
        guard isRunning else {
            lock.unlock()
            conn.cancel()
            return
        }
        connections[ObjectIdentifier(conn)] = conn
        lock.unlock()
        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let conn else { return }
            if case .cancelled = state { self?.removeConnection(conn) }
            if case .failed = state { self?.removeConnection(conn) }
        }
        conn.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 15) { [weak self, weak conn] in
            guard let self, let conn else { return }
            self.lock.lock()
            let pending = self.connections[ObjectIdentifier(conn)] != nil && self.sseConnections[ObjectIdentifier(conn)] == nil
            self.lock.unlock()
            if pending { conn.cancel() }
        }
        receiveHTTP(conn, buffer: Data())
    }

    private func removeConnection(_ conn: NWConnection) {
        let oid = ObjectIdentifier(conn)
        lock.lock()
        connections.removeValue(forKey: oid)
        let wasStreaming = sseConnections.removeValue(forKey: oid) != nil
        let count = sseConnections.count
        lock.unlock()
        if wasStreaming { onSSEClientCountChanged?(count) }
    }

    private func receiveHTTP(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] chunk, _, isComplete, error in
            guard let self else { return }
            if error != nil {
                conn.cancel()
                return
            }
            var acc = buffer
            if let chunk { acc.append(chunk) }

            do {
                if let req = try self.tryParseHTTP(acc) {
                    self.handleHTTP(req, over: conn)
                    return
                }
            } catch {
                self.sendError(conn: conn, status: "400 Bad Request", message: "Invalid or oversized HTTP request")
                return
            }

            if isComplete {
                conn.cancel()
                return
            }
            self.receiveHTTP(conn, buffer: acc)
        }
    }

    private func tryParseHTTP(_ data: Data) throws -> ParsedHTTPRequest? {
        let sep = Data("\r\n\r\n".utf8)
        let headerLimit = 32 * 1024
        guard let headerEndRange = data.prefix(headerLimit).range(of: sep) else {
            guard data.count < headerLimit else { throw URLError(.badURL) }
            return nil
        }
        let headerData = data[..<headerEndRange.lowerBound]
        guard let headerStr = String(data: headerData, encoding: .utf8) else { throw URLError(.badURL) }

        let lines = headerStr.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count == 3 else { throw URLError(.badURL) }

        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])
        let comps = URLComponents(string: rawTarget)
        let path = comps?.path ?? rawTarget
        var query: [String: String] = [:]
        for item in comps?.queryItems ?? [] {
            query[item.name] = item.value ?? ""
        }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                if ["content-length", "host", "origin", "authorization"].contains(k), headers[k] != nil {
                    throw URLError(.badURL)
                }
                headers[k] = v
            }
        }

        guard headers["transfer-encoding"] == nil,
              let contentLength = Int(headers["content-length"] ?? "0"),
              (0...4 * 1024 * 1024).contains(contentLength) else { throw URLError(.badURL) }
        let bodyStart = headerEndRange.upperBound
        let availableBodyCount = data.count - bodyStart
        guard availableBodyCount >= contentLength else { return nil }

        let bodySlice = data[bodyStart..<(bodyStart + contentLength)]
        return ParsedHTTPRequest(
            method: method,
            path: path,
            query: query,
            headers: headers,
            body: Data(bodySlice)
        )
    }

    // MARK: - HTTP Routing

    private func handleHTTP(_ req: ParsedHTTPRequest, over conn: NWConnection) {
        let authority = req.headers["host"]?.lowercased() ?? ""
        let allowed = ["127.0.0.1", "localhost", "[::1]"].map { "\($0):\(boundPort)" }
        let shared = lock.withLock { publicAuthority == authority && !authority.isEmpty }
        let scheme = shared ? "https" : "http"
        // A page that Tailscale publishes on the open internet is refused.
        guard shared || allowed.contains(authority), req.headers["tailscale-funnel-request"] == nil,
              req.headers["origin"].map({ $0 == "\(scheme)://\(authority)" }) ?? true else {
            sendError(conn: conn, status: "403 Forbidden", message: "Local clients only")
            return
        }
        // A remote listener never exposes local daemon routes or the SSE stream.
        if let remote {
            if req.method == "GET", req.path == "/" {
                sendResponse(conn: conn, status: "200 OK", contentType: "text/html; charset=utf-8",
                             body: Data(RemoteWorkspace.page.utf8))
            } else if req.method == "POST", req.path == "/remote", req.headers["content-type"] == "application/json" {
                do {
                    let result = try remote.request(req.body, authorization: req.headers["authorization"])
                    sendResponse(conn: conn, status: "200 OK", contentType: "application/json", body: result)
                } catch URLError.userAuthenticationRequired {
                    sendError(conn: conn, status: "401 Unauthorized", message: "Pairing required")
                } catch {
                    sendError(conn: conn, status: "409 Conflict", message: "Refresh and check permissions")
                }
            } else {
                sendError(conn: conn, status: "404 Not Found", message: "Not found")
            }
            return
        }
        if req.method == "OPTIONS" {
            sendResponse(conn: conn, status: "204 No Content", contentType: "text/plain", body: Data())
            return
        }

        if req.method == "GET" && req.path == "/v1/events" {
            openSSEStream(conn)
            return
        }

        do {
            switch (req.method, req.path) {
            case ("GET", "/health"):
                struct HealthPayload: Encodable {
                    let ok: Bool
                    let service: String
                    let pid: Int32
                    let host: String
                    let port: UInt16
                    let sseClients: Int
                    let uptimeSec: Int
                    let rootPath: String
                }
                let uptime = startedAt.map { max(0, Int(Date().timeIntervalSince($0))) } ?? 0
                try sendJSON(conn: conn, value: HealthPayload(
                    ok: true,
                    service: "pelorus-daemon",
                    pid: ProcessInfo.processInfo.processIdentifier,
                    host: host,
                    port: boundPort,
                    sseClients: sseClientCount,
                    uptimeSec: uptime,
                    rootPath: layout.root.path
                ))

            case ("GET", "/v1/status"):
                let report = try db.statusReport(layout: layout)
                try sendEnvelope(conn: conn, result: report)

            case ("GET", "/v1/autonomy"):
                try sendEnvelope(conn: conn, result: try db.autonomyStatus())

            case ("POST", "/v1/autonomy"):
                guard let obj = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any],
                      let paused = obj["paused"] as? Bool else {
                    sendError(conn: conn, status: "400 Bad Request", message: "Expected {\"paused\": true|false}")
                    return
                }
                try db.setAutonomyPaused(paused)
                let status = try db.autonomyStatus()
                broadcastSSE(event: "autonomy.changed", data: [
                    "paused": .bool(status.paused),
                    "queuedPositionEvents": .number(Double(status.queuedPositionEvents)),
                    "pendingRepairs": .number(Double(status.pendingRepairs))
                ])
                try sendEnvelope(conn: conn, result: status)

            case ("GET", "/v1/projects"):
                let list = try workspaces.listProjects(includeHidden: req.query["include_hidden"] == "1")
                try sendEnvelope(conn: conn, result: list)

            case ("GET", "/v1/worktrees"):
                let projectId = req.query["project_id"]
                let list = try db.listWorktrees(projectId: projectId)
                try sendEnvelope(conn: conn, result: list)

            case ("GET", "/v1/fleet/runs"):
                let limit = Int(req.query["limit"] ?? "30") ?? 30
                let list = try db.listFleetRuns(limit: limit)
                try sendEnvelope(conn: conn, result: list)

            case ("GET", "/v1/fleet/mailbox"):
                let unresolved = req.query["unresolved"] == "1" || req.query["unresolved"] == "true"
                let runId = req.query["run_id"]
                let list = try db.listMailboxMessages(runId: runId, unresolvedOnly: unresolved)
                try sendEnvelope(conn: conn, result: list)

            case ("GET", "/v1/bots"):
                // Outbound webhook URLs may include credentials.
                let list = try db.listBots().map { bot in
                    var result = bot
                    for i in result.connectors.indices where result.connectors[i].isOutbound {
                        result.connectors[i].target = URL(string: bot.connectors[i].target)?.host ?? "Webhook"
                    }
                    return result
                }
                try sendEnvelope(conn: conn, result: list)

            case ("GET", "/v1/bots/runs"):
                let botId = req.query["bot_id"]
                let limit = Int(req.query["limit"] ?? "30") ?? 30
                let list = try db.listBotRuns(botId: botId, limit: limit)
                try sendEnvelope(conn: conn, result: list)

            case ("GET", "/v1/plugins"):
                try sendEnvelope(conn: conn, result: plugins.list())

            case ("GET", "/v1/plugins/usage"):
                let refresh = req.query["refresh"] == "1"
                let snap: UsageSnapshot
                if let p = plugins.plugin(id: "model-usage"), p.enabled,
                   let live = try? OrkynWorkerHost.fetchUsageSnapshot(plugin: p, forceRefresh: refresh, manager: plugins) {
                    snap = live
                } else {
                    snap = LocalUsageScanner.scan()
                }
                try sendEnvelope(conn: conn, result: snap)

            case ("GET", "/v1/connectors/events"):
                let limit = Int(req.query["limit"] ?? "50") ?? 50
                let events = try db.listConnectorEvents(limit: limit)
                try sendEnvelope(conn: conn, result: events)

            case ("POST", "/v1/connectors/ingest"):
                try handleConnectorIngest(body: req.body, headers: req.headers, overrideKind: nil, conn: conn)

            default:
                if req.method == "POST" && req.path.hasPrefix("/v1/webhooks/") {
                    let kindRaw = String(req.path.dropFirst("/v1/webhooks/".count))
                    guard let kind = BotConnectorKind(rawValue: kindRaw.lowercased()) else {
                        sendError(conn: conn, status: "400 Bad Request", message: "Unsupported webhook kind '\(kindRaw)'")
                        return
                    }
                    try handleConnectorIngest(body: req.body, headers: req.headers, overrideKind: kind, conn: conn)
                } else if req.method == "POST" && req.path.hasPrefix("/v1/bots/") && req.path.hasSuffix("/trigger") {
                    let middle = req.path.dropFirst("/v1/bots/".count).dropLast("/trigger".count)
                    let selector = String(middle).removingPercentEncoding ?? String(middle)
                    try handleBotTrigger(selector: selector, body: req.body, conn: conn)
                } else if req.method == "POST" && req.path.hasPrefix("/v1/fleet/mailbox/") && req.path.hasSuffix("/resolve") {
                    let middle = req.path.dropFirst("/v1/fleet/mailbox/".count).dropLast("/resolve".count)
                    let mailId = String(middle).removingPercentEncoding ?? String(middle)
                    try handleMailboxResolve(mailId: mailId, body: req.body, conn: conn)
                } else {
                    sendError(conn: conn, status: "404 Not Found", message: "Unknown route \(req.method) \(req.path)")
                }
            }
        } catch {
            sendError(conn: conn, status: "500 Internal Server Error", message: error.localizedDescription)
        }
    }

    private func openSSEStream(_ conn: NWConnection) {
        let header = "HTTP/1.1 200 OK\r\n" +
            "Content-Type: text/event-stream; charset=utf-8\r\n" +
            "Cache-Control: no-cache\r\nConnection: keep-alive\r\n\r\n"
        var initial = Data(header.utf8)
        if let greeting = eventFrame(event: "connected", data: [
            "service": .string("pelorus-daemon"),
            "pid": .number(Double(ProcessInfo.processInfo.processIdentifier))
        ]) {
            initial.append(greeting)
        }

        lock.lock()
        conn.send(content: initial, completion: .contentProcessed { error in
            if error != nil { conn.cancel() }
        })
        guard connections[ObjectIdentifier(conn)] != nil else { lock.unlock(); return }
        sseConnections[ObjectIdentifier(conn)] = conn
        let count = sseConnections.count
        lock.unlock()
        onSSEClientCountChanged?(count)

        // An event stream is one-way. Detect a disconnected reader even when no events arrive.
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, _, _ in
            conn.cancel()
        }
    }

    // MARK: - Action Handlers

    private func handleBotTrigger(selector: String, body: Data, conn: NWConnection) throws {
        guard var bot = try db.getBot(selector: selector) else {
            sendError(conn: conn, status: "404 Not Found", message: "Bot not found: \(selector)")
            return
        }
        guard bot.enabled else {
            sendError(conn: conn, status: "409 Conflict", message: "Bot is disabled")
            return
        }
        guard let bodyObj = body.isEmpty ? [:] : (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) else {
            sendError(conn: conn, status: "400 Bad Request", message: "Expected a JSON object")
            return
        }
        let reason = (bodyObj["reason"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "api"
        let customPrompt = bodyObj["prompt"] as? String
        let summary = customPrompt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "Triggered via \(reason) endpoint"

        let run = BotRunRecord(
            botId: bot.id,
            triggerReason: reason,
            worktreeId: bot.worktreeId,
            status: .queued,
            summary: summary
        )
        try db.db.transaction {
            try db.upsertBotRun(run)
            bot.lastRunAt = Date()
            bot.updatedAt = Date()
            try db.upsertBot(bot)
        }

        onBotTriggered?(bot, run, customPrompt)
        broadcastSSE(event: "bot.triggered", data: [
            "botId": .string(bot.id),
            "botName": .string(bot.name),
            "runId": .string(run.id),
            "reason": .string(reason)
        ])
        try sendEnvelope(conn: conn, result: run)
    }

    private func handleMailboxResolve(mailId: String, body: Data, conn: NWConnection) throws {
        struct Decision: Decodable { let approved: Bool; let note: String? }
        guard let decision = try? JSONDecoder().decode(Decision.self, from: body) else {
            sendError(conn: conn, status: "400 Bad Request", message: "Expected an explicit approved boolean")
            return
        }
        let approved = decision.approved
        let note = decision.note
        let resolution = approved ? "approved\(note.map { ": \($0)" } ?? "")" : "denied\(note.map { ": \($0)" } ?? "")"

        guard try db.resolvePendingMailboxMessage(id: mailId, resolution: resolution) else {
            sendError(conn: conn, status: "404 Not Found", message: "Pending mailbox message not found")
            return
        }
        onMailboxResolved?(mailId, approved, note)
        broadcastSSE(event: "mailbox.resolved", data: [
            "id": .string(mailId),
            "approved": .bool(approved),
            "resolution": .string(resolution)
        ])
        try sendEnvelope(conn: conn, result: ["id": mailId, "resolution": resolution])
    }

    private func handleConnectorIngest(
        body: Data,
        headers: [String: String],
        overrideKind: BotConnectorKind?,
        conn: NWConnection
    ) throws {
        guard let rawObj = try? JSONSerialization.jsonObject(with: body) as? [String: Any], !rawObj.isEmpty else {
            sendError(conn: conn, status: "400 Bad Request", message: "Expected a non-empty JSON object")
            return
        }

        // Slack URL verification handshake
        if (overrideKind == .slack || (rawObj["type"] as? String) == "url_verification"),
           let challenge = rawObj["challenge"] as? String {
            try sendJSON(conn: conn, value: ["challenge": challenge])
            return
        }

        let kind: BotConnectorKind
        if let overrideKind {
            kind = overrideKind
        } else if let rawKind = rawObj["kind"] {
            guard let name = rawKind as? String, let parsed = BotConnectorKind(rawValue: name.lowercased()) else {
                sendError(conn: conn, status: "400 Bad Request", message: "Unsupported connector kind")
                return
            }
            kind = parsed
        } else {
            kind = .webhook
        }

        if kind == .github {
            let event = headers["x-github-event"] ?? ""
            let outcome = try db.ingestGitHub(event: event, delivery: headers["x-github-delivery"],
                                              signature: headers["x-hub-signature-256"], body: body)
            if outcome != .unconfigured {
                try finishGitHub(outcome, event: event, payload: rawObj, conn: conn)
                return
            }
        }

        let extracted = extractWebhookMetadata(kind: kind, payload: rawObj, headers: headers)
        // Channels with a chat trigger accept requests only through the authenticated Slack or Discord connection.
        if let platform = ChatPlatform(rawValue: kind.rawValue),
           !extracted.target.isEmpty, try db.chatTrigger(platform: platform, channel: extracted.target) != nil {
            sendError(conn: conn, status: "403 Forbidden",
                      message: "This channel takes requests only through the \(platform.title) connection.")
            return
        }
        let (matchedBots, triggeredRuns, eventRecord) = try db.db.transaction {
            let bots = try db.listBots().filter(\.enabled)
            let matchedBots = bots.filter { bot in
                bot.connectors.contains { binding in
                    guard binding.enabled && binding.kind == kind else { return false }
                    let bTarget = binding.target.trimmingCharacters(in: .whitespacesAndNewlines)
                    if bTarget.isEmpty { return true }
                    if extracted.target.isEmpty { return false }
                    guard !binding.isOutbound else { return false }
                    return extracted.target.caseInsensitiveCompare(bTarget) == .orderedSame
                }
            }

            var triggeredRuns: [BotRunRecord] = []
            for var bot in matchedBots {
                let run = BotRunRecord(
                    botId: bot.id,
                    triggerReason: "connector:\(kind.rawValue)",
                    worktreeId: bot.worktreeId,
                    status: .queued,
                    summary: "[\(extracted.eventName)] \(extracted.summary)"
                )
                try db.upsertBotRun(run)
                bot.lastRunAt = Date()
                bot.updatedAt = Date()
                try db.upsertBot(bot)
                triggeredRuns.append(run)
            }

            let eventRecord = ConnectorEventRecord(
                kind: kind,
                target: extracted.target,
                eventName: extracted.eventName,
                summary: extracted.summary,
                matchedBotIds: matchedBots.map(\.id)
            )
            try db.recordConnectorEvent(eventRecord)
            return (matchedBots, triggeredRuns, eventRecord)
        }
        for (bot, run) in zip(matchedBots, triggeredRuns) {
            onBotTriggered?(bot, run, extracted.prompt)
            broadcastSSE(event: "bot.triggered", data: [
                "botId": .string(bot.id), "botName": .string(bot.name),
                "runId": .string(run.id), "reason": .string(run.triggerReason)
            ])
        }
        onConnectorIngested?(eventRecord)

        broadcastSSE(event: "connector.event", data: [
            "id": .string(eventRecord.id),
            "kind": .string(kind.rawValue),
            "target": .string(extracted.target),
            "event": .string(extracted.eventName),
            "matchedCount": .number(Double(matchedBots.count))
        ])

        struct IngestResponse: Encodable {
            let event: ConnectorEventRecord
            let matchedBotIds: [String]
            let triggeredRunIds: [String]
        }
        try sendEnvelope(conn: conn, result: IngestResponse(
            event: eventRecord,
            matchedBotIds: matchedBots.map(\.id),
            triggeredRunIds: triggeredRuns.map(\.id)
        ))
    }

    private func finishGitHub(_ outcome: GitHubIngest, event: String, payload: [String: Any], conn: NWConnection) throws {
        let repo = (payload["repository"] as? [String: Any])?["full_name"] as? String ?? ""
        let runs: [BotRunRecord]
        let note: String
        switch outcome {
        case .queued(let queued): runs = queued; note = "Awaiting approval"
        case .ignored(let reason): runs = []; note = reason
        case .rejected(_, let reason): runs = []; note = "Rejected: " + reason
        case .unconfigured: return
        }
        let record = ConnectorEventRecord(kind: .github, target: repo, eventName: event.isEmpty ? "github_event" : event,
                                          summary: note, matchedBotIds: runs.map(\.botId))
        try db.recordConnectorEvent(record)
        onConnectorIngested?(record)
        if let bot = runs.first.flatMap({ run in try? db.getBot(selector: run.botId) }), let run = runs.first {
            onBotTriggered?(bot, run, nil)
            broadcastSSE(event: "bot.triggered", data: [
                "botId": .string(bot.id), "botName": .string(bot.name), "runId": .string(run.id), "reason": .string(run.triggerReason)
            ])
        }
        if case .rejected(let status, let reason) = outcome {
            sendError(conn: conn, status: status, message: reason)
            return
        }
        struct Response: Encodable { let event: ConnectorEventRecord; let note: String; let triggeredRunIds: [String] }
        try sendEnvelope(conn: conn, result: Response(event: record, note: note, triggeredRunIds: runs.map(\.id)))
    }

    /// Records a chat message that reached a configured channel, whatever the outcome.
    func finishChat(_ message: ChatInbound, _ outcome: ChatIngest) {
        let runs: [BotRunRecord]
        let note: String
        switch outcome {
        case .queued(let queued): runs = queued; note = "Awaiting approval"
        case .ignored(let reason): runs = []; note = reason
        case .rejected(let reason): runs = []; note = "Rejected: " + reason
        case .unconfigured: return
        }
        // Our own replies and chatter without the command are not worth an event row.
        if case .ignored(let reason) = outcome, ["No command", "Message from a bot"].contains(reason) { return }
        let record = ConnectorEventRecord(kind: message.platform.connector, target: message.channel, eventName: "message",
                                          summary: note, matchedBotIds: runs.map(\.botId))
        try? db.recordConnectorEvent(record)
        onConnectorIngested?(record)
        for run in runs {
            guard let bot = try? db.getBot(selector: run.botId) else { continue }
            onBotTriggered?(bot, run, nil)
            broadcastSSE(event: "bot.triggered", data: [
                "botId": .string(bot.id), "botName": .string(bot.name), "runId": .string(run.id), "reason": .string(run.triggerReason)
            ])
        }
    }

    private func extractWebhookMetadata(
        kind: BotConnectorKind,
        payload: [String: Any],
        headers: [String: String]
    ) -> (target: String, eventName: String, summary: String, prompt: String?) {
        let explicitTarget = (payload["target"] as? String) ?? ""
        let explicitEvent = (payload["event"] as? String) ?? ""
        let explicitSummary = (payload["summary"] as? String) ?? (payload["message"] as? String) ?? ""

        switch kind {
        case .github:
            let ghEvent = headers["x-github-event"] ?? (explicitEvent.isEmpty ? "github_event" : explicitEvent)
            let repoName = ((payload["repository"] as? [String: Any])?["full_name"] as? String) ?? explicitTarget
            let prTitle = ((payload["pull_request"] as? [String: Any])?["title"] as? String)
            let issueTitle = ((payload["issue"] as? [String: Any])?["title"] as? String)
            let headMsg = ((payload["head_commit"] as? [String: Any])?["message"] as? String)
            let action = (payload["action"] as? String) ?? ""
            let desc = [action, prTitle ?? issueTitle ?? headMsg ?? explicitSummary]
                .filter { !$0.isEmpty }
                .joined(separator: " · ")
            let summary = desc.isEmpty ? "GitHub \(ghEvent) on \(repoName)" : desc
            let prompt = "响应 GitHub 事件 (\(ghEvent)) 仓库 \(repoName)：\(summary)"
            return (repoName, ghEvent, summary, prompt)

        case .slack:
            let ev = payload["event"] as? [String: Any]
            let channel = (ev?["channel"] as? String) ?? (payload["channel_name"] as? String) ?? explicitTarget
            let evType = (ev?["type"] as? String) ?? (explicitEvent.isEmpty ? "slack_message" : explicitEvent)
            let text = (ev?["text"] as? String) ?? (payload["text"] as? String) ?? explicitSummary
            let summary = text.isEmpty ? "Slack \(evType)" : text
            let prompt = "响应来自 Slack (\(channel)) 的消息：\(summary)"
            return (channel, evType, summary, prompt)

        case .linear:
            let typeName = (payload["type"] as? String) ?? "Issue"
            let action = (payload["action"] as? String) ?? "update"
            let dataObj = payload["data"] as? [String: Any]
            let teamKey = ((dataObj?["team"] as? [String: Any])?["key"] as? String) ?? explicitTarget
            let title = (dataObj?["title"] as? String) ?? explicitSummary
            let summary = title.isEmpty ? "Linear \(typeName) \(action)" : "\(typeName) \(action): \(title)"
            return (teamKey, explicitEvent.isEmpty ? "\(typeName).\(action)" : explicitEvent, summary, "处理 Linear 任务变更：\(summary)")

        case .discord:
            let channel = (payload["channel_id"] as? String) ?? explicitTarget
            let content = (payload["content"] as? String) ?? explicitSummary
            let summary = content.isEmpty ? "Discord webhook message" : content
            return (channel, explicitEvent.isEmpty ? "message" : explicitEvent, summary, "响应 Discord 消息：\(summary)")

        case .webhook, .feishu:
            let ev = explicitEvent.isEmpty ? "webhook" : explicitEvent
            let sum = explicitSummary.isEmpty ? "Incoming webhook payload" : explicitSummary
            return (explicitTarget, ev, sum, explicitSummary.isEmpty ? nil : sum)
        }
    }

    // MARK: - HTTP Serialization

    private struct DaemonEnvelope<Payload: Encodable>: Encodable {
        let ok: Bool
        let result: Payload
    }

    private func sendEnvelope<T: Encodable>(conn: NWConnection, result: T) throws {
        try sendJSON(conn: conn, value: DaemonEnvelope(ok: true, result: result))
    }

    private func sendJSON<T: Encodable>(conn: NWConnection, status: String = "200 OK", value: T) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        let data = try enc.encode(value)
        sendResponse(conn: conn, status: status, contentType: "application/json; charset=utf-8", body: data)
    }

    private func sendError(conn: NWConnection, status: String, message: String) {
        struct ErrBody: Encodable { let ok: Bool; let error: String }
        let enc = JSONEncoder()
        let data = (try? enc.encode(ErrBody(ok: false, error: message))) ?? Data("{\"ok\":false}".utf8)
        sendResponse(conn: conn, status: status, contentType: "application/json; charset=utf-8", body: data)
    }

    private func sendResponse(conn: NWConnection, status: String, contentType: String, body: Data) {
        let headers =
            "HTTP/1.1 \(status)\r\n" +
            "Content-Type: \(contentType)\r\n" +
            "Content-Length: \(body.count)\r\n" +
            "Cache-Control: no-store\r\nX-Frame-Options: DENY\r\nX-Content-Type-Options: nosniff\r\n" +
            "Connection: close\r\n\r\n"
        var payload = Data(headers.utf8)
        payload.append(body)
        conn.send(content: payload, completion: .contentProcessed { _ in
            conn.cancel()
        })
    }
}
