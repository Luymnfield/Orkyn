import AppKit
import Foundation
import ToolulaCore

/// Manages the embedded Phase 5 Orkyn HTTP / SSE / Webhook Daemon inside `Orkyn.app`.
@MainActor
final class DaemonBridge: ObservableObject {
    static let shared = DaemonBridge()

    @Published var isRunning = false
    @Published var descriptor: PelorusDaemonDescriptor?
    @Published var recentEvents: [ConnectorEventRecord] = []
    @Published var lastError: String?
    /// Live Slack and Discord connections owned by the embedded gateway.
    @Published private(set) var chatStates: [ChatPlatform: ChatGateway.State] = [:]

    /// People who wrote to Orkyn and wait for a yes. Newest first.
    @Published private(set) var chatKnocks: [ChatKnock] = []

    private var server: PelorusDaemonServer?
    @Published private(set) var sseClientCount = 0

    private init() {
        reloadEvents()
    }

    func startIfNeeded(port: UInt16 = PelorusDaemonServer.defaultPort) {
        if TestProcess.isXCTest || isRunning { return }
        guard let db = CoreBridge.shared.database else { return }

        let targetPort: UInt16
        if SelfTest.isActive {
            targetPort = 0 // Avoid port collisions across parallel/sequential self-test snapshots
        } else {
            targetPort = port
        }

        do {
            try startServer(db: db, port: targetPort)
        } catch {
            // Fall back to ephemeral localhost port if default port is already bound by standalone `toolula serve`.
            if targetPort != 0 {
                do {
                    try startServer(db: db, port: 0)
                    return
                } catch {
                    lastError = error.localizedDescription
                }
            } else {
                lastError = error.localizedDescription
            }
        }
    }

    private func startServer(db: ToolulaDatabase, port: UInt16) throws {
        let srv = PelorusDaemonServer(
            db: db,
            layout: CoreBridge.shared.layout,
            host: "127.0.0.1",
            port: port
        )
        srv.onSSEClientCountChanged = { [weak self, weak srv] count in
            Task { @MainActor in
                guard let self, let srv, self.server === srv else { return }
                self.sseClientCount = count
            }
        }
        srv.onBotTriggered = { _, _, _ in
            Task { @MainActor in
                BotOrchestrator.shared.reload()
                FleetOrchestrator.shared.reload()
            }
        }
        srv.onMailboxResolved = { _, _, _ in
            Task { @MainActor in
                FleetOrchestrator.shared.reload()
                BotOrchestrator.shared.reload()
            }
        }
        srv.onConnectorIngested = { event in
            Task { @MainActor in
                DaemonBridge.shared.prependEvent(event)
                BotOrchestrator.shared.reload()
            }
        }

        srv.chat.onStateChange = { [weak self, weak srv] platform, state in
            Task { @MainActor in
                guard let self, let srv, self.server === srv || self.server == nil else { return }
                self.chatStates[platform] = state
            }
        }

        srv.chat.onKnock = { [weak self] knock in
            Task { @MainActor in self?.receive(knock) }
        }

        let desc = try srv.start()
        self.server = srv
        self.descriptor = desc
        self.isRunning = true
        self.lastError = nil
        reloadEvents()
    }

    /// Applies token or channel changes now instead of at the next periodic check.
    func refreshChat() { server?.chat.refresh() }

    func receive(_ knock: ChatKnock) {
        let new = !chatKnocks.contains { $0.id == knock.id }
        chatKnocks = Array(([knock] + chatKnocks.filter { $0.id != knock.id }).prefix(10))
        if new { ToastCenter.shared.show("\(knock.message.platform.name)：有人找 Orkyn，请到 Bots 页的“聊天派活”查看", icon: "hand.wave") }
    }

    func dismiss(_ platform: ChatPlatform) { chatKnocks.removeAll { $0.message.platform == platform } }
    func dismiss(_ knock: ChatKnock) { chatKnocks.removeAll { $0.id == knock.id } }

    func stop() {
        chatStates = [:]
        server?.stop()
        server = nil
        descriptor = nil
        sseClientCount = 0
        isRunning = false
    }

    func reloadEvents() {
        guard let db = CoreBridge.shared.database else { return }
        recentEvents = (try? db.listConnectorEvents(limit: 20)) ?? []
    }

    func broadcastSSE(event: String, data: [String: OrkynJSONValue] = [:]) {
        server?.broadcastSSE(event: event, data: data)
    }

    func copyEndpointURL() {
        guard let url = descriptor?.baseURLString else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url, forType: .string)
    }

    func sendTestConnectorEvent(kind: BotConnectorKind = .github, target: String = "", summary: String = "Manual test webhook from Orkyn UI") {
        guard let base = descriptor?.baseURLString,
              let url = URL(string: "\(base)/v1/webhooks/\(kind.rawValue)") else {
            lastError = "守护进程未启动"
            return
        }
        var req = URLRequest(url: url, timeoutInterval: 6)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let payload: [String: String] = ["target": target, "event": "ui_test", "summary": summary]
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        URLSession.shared.dataTask(with: req) { [weak self] _, response, err in
            Task { @MainActor in
                if let err {
                    self?.lastError = err.localizedDescription
                } else if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    self?.lastError = HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
                } else {
                    self?.lastError = nil
                    self?.reloadEvents()
                    BotOrchestrator.shared.reload()
                }
            }
        }.resume()
    }

    private func prependEvent(_ event: ConnectorEventRecord) {
        recentEvents.removeAll { $0.id == event.id }
        recentEvents.insert(event, at: 0)
        if recentEvents.count > 20 {
            recentEvents = Array(recentEvents.prefix(20))
        }
    }
}
