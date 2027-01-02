import Foundation
import ToolulaCore

/// Goes on with workflows after the app has quit. It is the app's own program without windows, so the models, saved logins
/// and job tools are the same. It ends when nothing can move without the owner, and steps aside as soon as the app opens.
@MainActor
enum WorkflowKeeper {
    nonisolated static let flag = "--keep-workflows"
    /// True in the process without windows.
    nonisolated static let active = CommandLine.arguments.contains(flag)
    nonisolated static let setting = "keepWorkflows"
    nonisolated static var enabled: Bool { UserDefaults.standard.object(forKey: setting) as? Bool ?? true }
    /// Held by the app while it runs.
    nonisolated(unsafe) private static var presence: Presence?

    // MARK: In the app

    nonisolated static func appOpened() { presence = Presence.hold(.app) }

    /// The last thing the app does.
    static func appQuits() {
        guard enabled, let db = CoreBridge.shared.database, (try? moving(db).isEmpty) == false, let program = Bundle.main.executableURL else { return }
        let process = Process()
        process.executableURL = program
        process.arguments = [flag]
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
    }

    // MARK: What can go on without windows

    /// Workflows with a step that gets further without the owner and without the app.
    static func moving(_ db: ToolulaDatabase) throws -> [TeamWorkflow] {
        let active = try WorkflowStore(db).list(activeOnly: true)
        guard !active.isEmpty, try !db.autonomyPaused() else { return [] }
        let roster = TeamMember.roster(try Positions(store: db).all(), try db.listBots())
        return try active.filter { flow in
            try flow.steps.contains { step in
                switch step.phase {
                case .checking: return true
                case .ready:
                    // Without its member the step fails, which is also news.
                    return flow.mayBegin(step.id) && roster.first { $0.id == step.member }.map(reaches) ?? true
                case .running: return try works(on: step, db)
                default: return false
                }
            }
        }
    }

    /// Bots that work in an app chat or in a terminal need the app.
    static func reaches(_ member: TeamMember) -> Bool {
        switch member {
        case .job: true
        case .bot(let bot): bot.inBackground
        }
    }

    private static func works(on step: TeamWorkflow.Step, _ db: ToolulaDatabase) throws -> Bool {
        // The result is there and only has to be read.
        if try WorkflowCenter.result(step, db: db) != nil { return true }
        guard step.member.hasPrefix("task-") else {
            return try !db.db.query("SELECT 1 FROM runtime_jobs WHERE run_id=?", [.text(step.receipt ?? "")]).isEmpty
        }
        let core = Positions(store: db)
        guard let job = try core.position(String(step.member.dropFirst(5))) else { return true }
        return try core.running(job.id) != nil || opens(job) && !core.outOfBudget(job)
    }

    /// Jobs that make pictures and videos need the app for it. Their next shift waits.
    static func opens(_ job: Position) -> Bool { job.next() != nil && !job.makesMedia }

    /// Only jobs that a workflow waits for. Everything else the app does on a schedule stays with the app.
    static func due(_ db: ToolulaDatabase, now: Date = Date()) throws -> [Position] {
        let wanted = Set(try moving(db).flatMap(\.steps).filter { $0.phase == .running }.map(\.member))
        return try Positions(store: db).due(now: now).filter { wanted.contains("task-" + $0.id) && opens($0) }
    }

    /// Hands a step over without the app's screens. Returns the receipt.
    static func dispatch(_ step: TeamWorkflow.Step, to member: TeamMember, db: ToolulaDatabase) throws -> String {
        let detail = try member.pack(step, db: db)
        switch member {
        case .job(let job):
            return String(try Positions(store: db).assign(job.id, title: step.task, detail: detail, workflow: !detail.isEmpty))
        case .bot(let bot):
            let prompt = detail.isEmpty ? step.task : step.task + "\n\n" + detail
            // `turn` starts the worker, also after a failed attempt.
            return try BotRuntime(store: db, layout: CoreBridge.shared.layout).enqueue(assignmentFor: bot, prompt: prompt).id
        }
    }

    // MARK: The process without windows

    nonisolated static func run() -> Never {
        signal(SIGHUP, SIG_IGN)
        Task { @MainActor in
            await keep()
            exit(0)
        }
        while true { RunLoop.main.run(mode: .default, before: .distantFuture) }
    }

    private static var starting: [String: Task<Void, Never>] = [:]
    private static var worker: Process?

    private static func keep() async {
        guard let db = CoreBridge.shared.database else { return }
        // The app is still closing. If it stays, it was opened again.
        for _ in 0..<150 where Presence.held(.app) { try? await Task.sleep(for: .milliseconds(200)) }
        guard !Presence.held(.app) else { return }
        var lock = Presence.hold(.keeper)
        guard lock != nil else { return }
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep], reason: "Orkyn workflows")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        let center = WorkflowCenter.shared, tools = AgentToolHost.shared
        center.prime()
        let count = ((try? moving(db)) ?? []).count
        guard count > 0 else { return }
        tools.start()
        Notifier.send(title: String(localized: "工作流在后台继续"), body: String(localized: "还有 \(count) 个工作流在进行。打开 Orkyn 就能查看或停止。"))
        var round = 0
        while !Presence.held(.app) {
            if round % 5 == 0 {
                center.tick()
                do { try turn(db) } catch { NSLog("workflows: \(error.localizedDescription)") }
                // After an error, look again next time instead of leaving work behind.
                if starting.isEmpty, (try? moving(db))?.isEmpty == true { break }
            }
            round += 1
            try? await Task.sleep(for: .seconds(1))
        }
        // The app can take over at once. Calls that already run are finished first, so that no work is cut off.
        tools.retire()
        await center.suspend()
        for name in ["llama", "mlx"] where ProcessJanitor.records().contains(where: { $0.1?.name == name && $0.1?.owner == getpid() }) {
            if name == "mlx" { MLXEngine.shared.stop() } else { BuiltinEngine.shared.stop() }
        }
        withExtendedLifetime(lock) {}
        lock = nil
        for task in starting.values { await task.value }
        await tools.drained()
    }

    private static func turn(_ db: ToolulaDatabase) throws {
        let core = Positions(store: db)
        _ = try core.sync()
        for job in try due(db) where starting[job.id] == nil {
            starting[job.id] = Task {
                // The first shift of an engineer checks out the project, which can take a while.
                let problem = await Task.detached { () -> String? in
                    do { try core.start(job.id); return nil } catch { return error.localizedDescription }
                }.value
                if let problem { NSLog("workflows: \(problem)") }
                starting[job.id] = nil
            }
        }
        if worker?.isRunning != true, try BotRuntime(store: db, layout: CoreBridge.shared.layout).hasQueuedWork() { worker = try BotRuntime.launchWorker() }
    }
}
