import XCTest
@testable import ToolulaAI
@testable import ToolulaCore

@MainActor
final class WorkflowKeeperTests: XCTestCase {
    private var layout: CorePathLayout!
    private var store: ToolulaDatabase!
    private var project: ProjectRecord!

    override func setUp() async throws {
        layout = CorePathLayout(root: URL(fileURLWithPath: "/tmp/ork-\(UUID().uuidString.prefix(8))"))
        store = try ToolulaDatabase(layout: layout)
        project = try WorkspaceManager(store: store, layout: layout).addProject(path: layout.root.path, kind: .folder)
    }

    override func tearDown() async throws { try FileManager.default.removeItem(at: layout.root) }

    private func job(media: Bool = false, active: Bool = true) throws -> Position {
        var job = Position(name: "Writer", mission: "Write")
        job.makesMedia = media
        job.active = active
        job.weekdays = Set(1...7)
        job.minute = 0
        let saved = try Positions(store: store).save(job)
        // As if it had been on duty since yesterday.
        try store.db.run("UPDATE positions SET data=json_set(data,'$.activatedAt',?) WHERE id=?",
                         [.double(Date().addingTimeInterval(-86400 * 2).timeIntervalSinceReferenceDate), .text(saved.id)])
        return try XCTUnwrap(Positions(store: store).position(saved.id))
    }

    private func step(_ member: TeamMember, approval: Bool = false) throws -> TeamWorkflow.Step {
        .init(member: member.id, name: member.name, task: "Do it", configuration: try member.configuration(), approval: approval, condition: "")
    }

    private func save(_ steps: TeamWorkflow.Step..., then edit: (inout TeamWorkflow) throws -> Void = { _ in }) throws {
        var flow = try TeamWorkflow(goal: "Goal", steps: steps)
        try edit(&flow)
        try WorkflowStore(store).save(&flow)
    }

    private var moves: Bool { get throws { try !WorkflowKeeper.moving(store).isEmpty } }

    func testWhatWaitsForTheOwnerDoesNotKeepItRunning() throws {
        XCTAssertFalse(try moves, "no workflow")
        try save(step(.job(job()), approval: true))
        XCTAssertFalse(try moves)
        try save(step(.job(job())))
        XCTAssertTrue(try moves)
        try store.setAutonomyPaused(true)
        XCTAssertFalse(try moves, "paused by the owner")
    }

    func testBotsThatNeedTheAppWait() throws {
        let chat = BotRecord(name: "Chat", role: "r", preamble: "p", projectId: project.id, runner: .pelorusLocal)
        try store.upsertBot(chat)
        try save(step(.bot(chat)))
        XCTAssertFalse(try moves)
        let cli = BotRecord(name: "CLI", role: "r", preamble: "p", projectId: project.id, runner: .codex)
        try store.upsertBot(cli)
        try save(step(.bot(cli)))
        XCTAssertTrue(try moves)
    }

    func testHandsABotStepToTheRuntimeAndFollowsIt() throws {
        let bot = BotRecord(name: "CLI", role: "r", preamble: "p", projectId: project.id, runner: .codex)
        try store.upsertBot(bot)
        let item = try step(.bot(bot)), receipt = try WorkflowKeeper.dispatch(item, to: .bot(bot), db: store)
        XCTAssertEqual(try store.botRun(id: receipt)?.status, .queued)
        XCTAssertTrue(try BotRuntime(store: store, layout: layout).hasQueuedWork())
        try save(item) { try $0.begin(); try $0.accepted(receipt) }
        XCTAssertTrue(try moves)
        // Settings changed in the meantime: nothing may run with the old approval.
        var changed = bot
        changed.preamble = "other"
        try store.upsertBot(changed)
        XCTAssertThrowsError(try WorkflowKeeper.dispatch(item, to: .bot(bot), db: store))
    }

    func testHandsFilesOnWithoutTheApp() throws {
        let files = WorkflowFiles(store), a = try job(), b = try job()
        let first = try step(.job(a)), member = TeamMember.job(b)
        let second = TeamWorkflow.Step(member: member.id, name: "B", task: "Do it", configuration: try member.configuration(), approval: false, condition: "", handoff: true, after: [first.id])
        try Data("plan".utf8).write(to: Positions(store: store).folder(a).appendingPathComponent("plan.md"))
        let taken = try files.take(["plan.md"], from: [Positions(store: store).folder(a)], key: "task-1")
        var flow = try TeamWorkflow(goal: "g", steps: [first, second])
        try flow.begin(first.id); try flow.accepted("1", first.id); try flow.finish("ok", first.id, files: taken)
        let receipt = try WorkflowKeeper.dispatch(flow.steps[1], to: member, db: store)
        let task = try XCTUnwrap(Positions(store: store).tasks(b.id).first { String($0.id) == receipt })
        let inbox = "inbox/\(second.id.uuidString.prefix(8).lowercased())-1"
        XCTAssertTrue(task.detail.contains(inbox), task.detail)
        XCTAssertEqual(try String(contentsOf: Positions(store: store).folder(b).appendingPathComponent(inbox + "/plan.md"), encoding: .utf8), "plan")
    }

    func testOpensOnlyShiftsAWorkflowWaitsFor() throws {
        let wanted = try job(), other = try job(), media = try job(media: true), paused = try job(active: false)
        for job in [wanted, media, paused] {
            let item = try step(.job(job)), receipt = try WorkflowKeeper.dispatch(item, to: .job(job), db: store)
            try save(item) { try $0.begin(); try $0.accepted(receipt) }
        }
        XCTAssertEqual(Set(try Positions(store: store).due().map(\.id)), [wanted.id, other.id, media.id])
        XCTAssertEqual(try WorkflowKeeper.due(store).map(\.id), [wanted.id])
        XCTAssertEqual(try WorkflowKeeper.moving(store).count, 1, "the others wait for the app or the owner")
    }

    func testAFinishedTaskIsReadEvenWhenTheJobHasNoShiftAhead() throws {
        let job = try job(active: false), item = try step(.job(job)), receipt = try WorkflowKeeper.dispatch(item, to: .job(job), db: store)
        XCTAssertEqual(try Positions(store: store).tasks(job.id).first?.sender, Positions.workflow, "also without details, or it could not hand in files")
        try save(item) { try $0.begin(); try $0.accepted(receipt) }
        XCTAssertFalse(try moves)
        try store.db.run("UPDATE position_tasks SET status='done',result='ok' WHERE id=?", [.int(XCTUnwrap(Int64(receipt)))])
        XCTAssertTrue(try moves)
    }

    // MARK: Tools change hands

    private func host() -> AgentToolHost {
        let host = AgentToolHost()
        host.database = store
        host.socket = AgentTools.socket(layout)
        host.start()
        return host
    }

    private final class Replies: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [[String: Any]] = []
        func add(_ data: Data) {
            lock.lock(); defer { lock.unlock() }
            if let frame = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { all.append(frame) }
        }
        func count(_ id: Int) -> Int { lock.lock(); defer { lock.unlock() }; return all.filter { $0["id"] as? Int == id }.count }
        func reply(_ id: Int) -> String {
            lock.lock(); defer { lock.unlock() }
            return all.first { $0["id"] as? Int == id }.flatMap { try? JSONSerialization.data(withJSONObject: $0) }.map { String(decoding: $0, as: UTF8.self) } ?? ""
        }
    }

    func testAConnectionSurvivesTheChangeOver() async throws {
        let replies = Replies()
        let relay = AgentToolRelay(session: UUID(), socket: AgentTools.socket(layout).path, patience: 5) { replies.add($0); return true }
        func ask(_ id: Int, _ method: String, _ params: [String: Any] = [:]) throws {
            let line = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "method": method, "params": params] as [String: Any])
            Task.detached { relay.receive(line) }
        }
        func answered(_ id: Int) async throws {
            for _ in 0..<100 where replies.count(id) == 0 { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertEqual(replies.count(id), 1, "request \(id)")
        }
        let first = host()
        try ask(1, "tools/list")
        try await answered(1)
        XCTAssertTrue(replies.reply(1).contains("generate_music"))
        first.retire()
        await first.drained()
        // Asked while nobody listens: it waits for the next one.
        try ask(2, "tools/list")
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(replies.count(2), 0)
        let second = host()
        defer { second.stop() }
        try await answered(2)
        XCTAssertTrue(replies.reply(2).contains("generate_music"))
    }

    func testWithoutOrkynTheAnswerComesAtOnce() {
        let replies = Replies()
        let relay = AgentToolRelay(session: UUID(), socket: AgentTools.socket(layout).path, patience: 30) { replies.add($0); return true }
        let began = Date()
        relay.receive(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26"}}"#.utf8))
        relay.receive(Data(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"job_task"}}"#.utf8))
        XCTAssertTrue(replies.reply(1).contains("2025-03-26"))
        XCTAssertTrue(replies.reply(2).contains("not running"))
        XCTAssertLessThan(Date().timeIntervalSince(began), 2)
    }

    func testPresence() {
        XCTAssertFalse(Presence.held(.app, layout))
        var app = Presence.hold(.app, layout), second = Presence.hold(.app, layout)
        XCTAssertNotNil(second)
        app = nil
        XCTAssertTrue(Presence.held(.app, layout), "another copy still runs")
        second = nil
        XCTAssertFalse(Presence.held(.app, layout))
        _ = app; _ = second
        let keeper = Presence.hold(.keeper, layout)
        XCTAssertNotNil(keeper)
        XCTAssertNil(Presence.hold(.keeper, layout))
        withExtendedLifetime(keeper) {}
    }
}
