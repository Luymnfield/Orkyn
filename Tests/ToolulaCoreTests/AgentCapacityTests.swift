import XCTest
@testable import ToolulaCore

final class AgentCapacityTests: XCTestCase {
    let layout = CorePathLayout(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    var store: ToolulaDatabase!
    var runtime: AgentRuntime!

    override func setUpWithError() throws {
        store = try ToolulaDatabase(layout: layout)
        runtime = AgentRuntime(store: store)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: layout.root) }

    private func trees(_ count: Int) throws -> [WorktreeRecord] {
        try (0..<count).map { n in
            let folder = layout.root.appendingPathComponent("project-\(n)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let project = try WorkspaceManager(store: store, layout: layout).addProject(path: folder.path, kind: .folder)
            return try XCTUnwrap(store.listWorktrees(projectId: project.id).first)
        }
    }

    private func submit(_ tree: WorktreeRecord) throws -> UUID {
        let session = AgentSession(worktreeId: tree.id, provider: .claude)
        _ = try runtime.submit(session, prompt: "work", launch: {})
        return session.id
    }

    /// Logs when each turn starts and ends, so overlaps can be counted afterwards.
    private func fixture() throws -> String {
        let path = layout.root.appendingPathComponent("cli")
        try """
        #!/bin/sh
        IFS= read -r line
        echo "+ $PWD" >> "\(layout.root.path)/log"
        sleep 0.3
        echo "- $PWD" >> "\(layout.root.path)/log"
        echo '{"type":"system","subtype":"init","session_id":"\(UUID())"}'
        echo '{"type":"result","is_error":false,"result":"done"}'
        """.write(to: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path)
        return path.path
    }

    func testCapacityIsSharedAndStaysInRange() throws {
        XCTAssertEqual(try store.agentCapacity(), 6)
        try store.setAgentCapacity(9)
        XCTAssertEqual(try ToolulaDatabase(layout: layout).agentCapacity(), 9)
        try store.setAgentCapacity(0)
        XCTAssertEqual(try store.agentCapacity(), 1)
        try store.setAgentCapacity(500)
        XCTAssertEqual(try store.agentCapacity(), 12)
    }

    func testWaitingTurnsKnowTheirPlace() throws {
        try store.setAgentCapacity(1)
        let folders = try trees(3)
        let running = try submit(folders[0])
        try store.db.run("UPDATE agent_turns SET owner_pid=?", [.int(Int64(getpid()))])
        let next = try submit(folders[1]), later = try submit(folders[2]), shared = try submit(folders[0])
        func item(_ id: UUID) throws -> AgentRuntime.Active { try XCTUnwrap(runtime.active().first { $0.id == id }) }
        XCTAssertEqual(try item(running).state, .running)
        XCTAssertNil(try item(running).ahead)
        XCTAssertEqual(try item(next).ahead, 0)
        XCTAssertEqual(try item(later).ahead, 1)
        XCTAssertEqual(try item(shared).waitsForCheckout, true)
        XCTAssertNil(try item(shared).ahead)
        // A free slot means the turn is about to start, so there is nothing to wait for.
        try store.setAgentCapacity(3)
        XCTAssertNil(try item(later).ahead)
        for id in [next, later, shared] { try runtime.cancel(id) }
    }

    func testManyHelpersNeverExceedTheLimitOrRepeatATurn() async throws {
        try store.setAgentCapacity(8)
        let folders = try trees(24), cli = try fixture(), layout = layout
        let ids = try folders.map(submit)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<12 {
                group.addTask {
                    // Its own connection, as a separate helper process has.
                    try await AgentRuntime(store: ToolulaDatabase(layout: layout)).drain(executable: cli)
                }
            }
            try await group.waitForAll()
        }
        let log = try String(contentsOf: layout.root.appendingPathComponent("log"), encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(log.filter { $0.hasPrefix("+") }.count, 24)
        XCTAssertEqual(Set(log).count, 48)
        var now = 0, peak = 0
        for line in log { now += line.hasPrefix("+") ? 1 : -1; peak = max(peak, now) }
        XCTAssertLessThanOrEqual(peak, 8)
        XCTAssertGreaterThan(peak, 2)
        for (id, tree) in zip(ids, folders) {
            let session = try XCTUnwrap(store.agentSession(id: id, worktreeId: tree.id))
            XCTAssertFalse(session.busy)
            XCTAssertEqual(session.entries.map(\.kind), [.user, .assistant])
        }
    }

    func testWaitingBotRunsKnowTheirPlace() throws {
        try store.setAgentCapacity(1)
        let bots = BotRuntime(store: store, layout: layout, paths: [])
        let runs = try trees(3).map { tree in
            let bot = BotRecord(name: tree.name, role: "Test", preamble: "Verify", projectId: tree.projectId, runner: .codex, workspaceMode: .mainCheckout)
            try store.upsertBot(bot)
            return try bots.enqueue(bot: bot.id, prompt: "work").id
        }
        XCTAssertEqual(try bots.queuePlaces(), [:])
        try store.db.run("UPDATE bot_runs SET status='running' WHERE id=?", [.text(runs[0])])
        XCTAssertEqual(try bots.queuePlaces(), [runs[1]: 0, runs[2]: 1])
    }
}
