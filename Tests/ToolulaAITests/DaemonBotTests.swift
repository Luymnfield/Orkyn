import XCTest
import ToolulaCore
@testable import ToolulaAI

@MainActor
final class DaemonBotTests: XCTestCase {
    func testWebhookRunCanStartOnceAndReportToMailbox() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pelorus-queue-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = CorePathLayout(root: root)
        let db = try ToolulaDatabase(layout: layout)
        let manager = WorkspaceManager(store: db, layout: layout)
        let project = try manager.addProject(path: root.path, kind: .folder)
        // The built-in custom runner echoes its prompt locally, without a model or API key.
        let bot = BotRecord(name: "Local", role: "Test", preamble: "Test",
                            projectId: project.id, runner: .custom, workspaceMode: .mainCheckout,
                            connectors: [.init(kind: .github, target: "owner/repo")])
        try db.upsertBot(bot)
        let daemon = PelorusDaemonServer(db: db, layout: layout, port: 0)
        let endpoint = try daemon.start()
        defer { daemon.stop() }
        var request = URLRequest(url: try XCTUnwrap(URL(string: endpoint.baseURLString + "/v1/webhooks/github")), timeoutInterval: 5)
        request.httpMethod = "POST"
        request.httpBody = Data(#"{"event":"push","target":"owner/repo","summary":"queue-test-marker"}"#.utf8)
        let (_, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)

        let chat = ChatStore(root: root)
        let orchestrator = BotOrchestrator(database: db, workspaceManager: manager, autoStart: false)
        let queued = try XCTUnwrap(orchestrator.runs.first)
        XCTAssertEqual(queued.status, .queued)
        let memory = orchestrator.memory(for: bot)
        try memory.save(.soul, text: "soul-marker", replacing: memory.read(.soul))
        try memory.save(.memory, text: "memory-marker", replacing: memory.read(.memory))
        orchestrator.startQueuedRun(queued, chat: chat)
        let handle = try XCTUnwrap(orchestrator.runs.first?.terminalHandle)
        defer { TerminalManager.shared.closeSession(handle: handle) }
        orchestrator.startQueuedRun(queued, chat: chat)
        XCTAssertEqual(orchestrator.runs.first?.terminalHandle, handle)
        let session = try XCTUnwrap(TerminalManager.shared.session(handle: handle))
        XCTAssertTrue(session.command?.contains("queue-test-marker") == true)
        XCTAssertTrue(session.command?.contains("soul-marker") == true)
        XCTAssertTrue(session.command?.contains("memory-marker") == true)
        let finished = await session.wait(for: .exit, timeoutSeconds: 8)
        XCTAssertTrue(finished)
        orchestrator.syncActiveRuns(chat: chat)

        let runs = try db.listBotRuns()
        XCTAssertEqual(runs.map(\.id), [queued.id])
        XCTAssertEqual(runs.first?.status, .completed)
        XCTAssertEqual(try db.listMailboxMessages(runId: queued.id).map(\.kind), [.result])
    }
}
