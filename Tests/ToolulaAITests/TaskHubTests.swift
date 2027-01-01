import XCTest
import ToolulaCore
@testable import ToolulaAI

final class TaskHubTests: XCTestCase {
    var layout: CorePathLayout!

    override func setUpWithError() throws {
        layout = CorePathLayout(root: FileManager.default.temporaryDirectory.appendingPathComponent("taskhub-\(UUID().uuidString)"))
        try FileManager.default.createDirectory(at: layout.root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: layout.root.path) {
            try FileManager.default.removeItem(at: layout.root)
        }
    }

    func testDeduplicatesFleetSessionsAndSurfacesRemainingPlanTasks() throws {
        let dirA = layout.root.appendingPathComponent("PhotoShelf")
        let dirB = layout.root.appendingPathComponent("NotesApp")
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)

        let db = try ToolulaDatabase(layout: layout)
        let manager = WorkspaceManager(store: db, layout: layout)
        let projectA = try manager.addProject(path: dirA.path, kind: .folder)
        let projectB = try manager.addProject(path: dirB.path, kind: .folder)
        let mainA = try XCTUnwrap(db.listWorktrees(projectId: projectA.id).first)
        let wtB = try XCTUnwrap(db.listWorktrees(projectId: projectB.id).first)
        let runtime = AgentRuntime(store: db)

        let fleetSession = AgentSession(worktreeId: mainA.id, provider: .codex)
        _ = try runtime.submit(fleetSession, prompt: "图库界面", requireApproval: true, launch: {})
        var waiting = AgentSession(worktreeId: wtB.id, provider: .claude)
        let waitEntry = AgentEntry(.user, "整理笔记模板")
        waiting.entries.append(waitEntry)
        waiting.busy = true
        try db.db.transaction {
            try db.saveAgentSession(waiting)
            try db.db.run("INSERT INTO agent_turns(session_id,turn_id,waiting_credit) VALUES(?,?,1)",
                          [.text(waiting.id.uuidString), .text(waitEntry.id.uuidString)])
        }
        let issueJSON = #"{"id":"12345678-9abc-4def-9123-456789abcdef","identifier":"NOT-12","title":"Startup","team":{"name":"Desktop"},"state":{"name":"Open"},"url":"https://linear.app/studio/issue/NOT-12"}"#
        let issue = try JSONDecoder().decode(LinearIssue.self, from: Data(issueJSON.utf8))
        let savedSession = try db.newTaskSession(issue.task, worktree: wtB.id, provider: .gemini)

        let proposal = try FleetProposal.parse(#"""
        {"title":"图片管理系统","suggestedTokens":10000,"tasks":[
          {"id":1,"role":"图库界面","task":"网格和搜索","acceptance":"可浏览","dependsOn":[]},
          {"id":2,"role":"集成测试","task":"端到端回归","acceptance":"通过","dependsOn":[1]}
        ]}
        """#)
        var plan = FleetPlan(parentId: mainA.id, goal: "图片管理系统", model: "local", proposal: proposal, provider: .codex, autoAdvance: true)
        plan.backup = .claude
        try db.saveDraft(plan, replacing: nil)
        let run = FleetRunRecord(id: plan.id, title: proposal.title, prompt: plan.goal, projectId: projectA.id, parentWorktreeId: mainA.id, strategy: .parallelTasks, status: .running)
        try db.upsertFleetRun(run)
        try db.db.run("UPDATE fleet_plans SET run_id=id WHERE id=?", [.text(plan.id)])
        let worker = FleetWorkerRecord(
            id: plan.workerId(1), runId: run.id, name: "ui", role: "图库界面", runner: .codex,
            worktreeId: mainA.id, branch: "fleet/ui", conversationId: fleetSession.id, status: .running,
            summary: "正在实现网格", changedFileCount: 2, additions: 30, deletions: 4
        )
        try db.upsertFleetWorker(worker)

        let snap = TaskHubBuilder.build(
            projects: [projectA, projectB],
            worktrees: [mainA, wtB],
            activeAgents: try runtime.active(),
            agentReviews: try runtime.reviews(),
            sessions: try TaskSession.history(db),
            runs: [run],
            workers: [worker],
            plans: [run.id: plan],
            meters: [:],
            checks: [:],
            checkpoints: [:],
            progress: [:],
            advanceErrors: [:],
            bots: [],
            botRuns: [],
            pendingBotIDs: [],
            waitingBotIDs: [],
            backgroundBotIDs: [],
            unpublishedBotRunIDs: [],
            pendingRepairs: [],
            chatApprovalCount: 0,
            hasAutomationApproval: false
        )

        XCTAssertEqual(snap.items.count, 4) // worker + plan#2 + waitingCredit + saved NOT-12
        XCTAssertEqual(snap.pendingCount, 2)
        XCTAssertEqual(snap.runningCount, 0)
        XCTAssertEqual(snap.counts[.needsYou], 1)
        XCTAssertEqual(snap.counts[.waiting], 2)
        XCTAssertEqual(snap.counts[.done], 1)
        XCTAssertEqual(snap.items.first?.id, "worker-\(worker.id)")
        XCTAssertEqual(snap.items.first?.primaryAction.kind, .openRequests)
        XCTAssertEqual(snap.items.first?.chain, [.codex, .claude])
        XCTAssertEqual(snap.filtered(filter: .all, kind: .fleet, projectId: projectA.id, query: "集成测试").map(\.id), ["plan-\(run.id)-2"])
        XCTAssertEqual(snap.filtered(filter: .waiting, kind: .agent, projectId: projectB.id, query: "模板").map(\.id), ["agent-\(waiting.id)"])
        XCTAssertEqual(snap.filtered(filter: .done, kind: .all, projectId: nil, query: "not-12").map(\.id), ["saved-\(savedSession.id)"])
    }

    func testBudgetPausedAndRepairSortAheadOfCompletedItems() throws {
        let dir = layout.root.appendingPathComponent("Core")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = try ToolulaDatabase(layout: layout)
        let project = try WorkspaceManager(store: db, layout: layout).addProject(path: dir.path, kind: .folder)
        let wt = try XCTUnwrap(db.listWorktrees(projectId: project.id).first)
        let proposal = try FleetProposal.parse(#"""
        {"title":"Plan","tasks":[{"id":1,"role":"Backend","task":"API","acceptance":"Pass","dependsOn":[]}]}
        """#)
        var plan = FleetPlan(parentId: wt.id, goal: "API", model: "local", proposal: proposal, provider: .codex)
        plan.budget = FleetBudget(tokens: 10)
        plan.planningUsage = FleetUsage(tokens: 20, bytes: 0)
        let run = FleetRunRecord(id: plan.id, title: "Plan", prompt: "API", projectId: project.id, parentWorktreeId: wt.id)
        let worker = FleetWorkerRecord(id: plan.workerId(1), runId: run.id, name: "be", role: "Backend", runner: .codex, worktreeId: wt.id, branch: "fleet/be", status: .queued)
        let repairJSON = """
        {"id":"r1","repo":"acme/core","number":42,"headSHA":"abcdef1234567890","title":"Fix lint","failedChecks":["swift-test"],"worktreeId":"\(wt.id)","provider":"claude","status":"pending","createdAt":0,"updatedAt":0}
        """
        let repair = try JSONDecoder().decode(GitHubRepair.self, from: Data(repairJSON.utf8))
        let snap = TaskHubBuilder.build(
            projects: [project], worktrees: [wt], activeAgents: [], agentReviews: [], sessions: [],
            runs: [run], workers: [worker], plans: [run.id: plan], meters: [run.id: FleetMeter(plan: plan)],
            checks: [:], checkpoints: [:], progress: [:], advanceErrors: [:],
            bots: [], botRuns: [], pendingBotIDs: [], waitingBotIDs: [], backgroundBotIDs: [], unpublishedBotRunIDs: [],
            pendingRepairs: [repair], chatApprovalCount: 1, hasAutomationApproval: true
        )
        XCTAssertEqual(snap.attentionCount, 4)
        XCTAssertEqual(snap.items.first?.priority, 0)
        XCTAssertTrue(snap.items.contains { $0.id == "worker-\(worker.id)" && $0.primaryAction.kind == .openFleet(run.id) })
    }
}

extension TaskHubTests {
    func testPositionAssignmentsAndApprovalsLeadBackToTheRightMember() throws {
        let db = try ToolulaDatabase(layout: layout)
        let core = Positions(store: db)
        let tree = WorktreeRecord(projectId: "photos", name: "Review", path: "/tmp/photos-review")
        var role = Position(name: "Support", mission: "Read issues")
        role.projectPath = tree.path
        let owner = try core.save(role)
        let editor = try core.save(Position(name: "Editor", mission: "Edit"))
        try core.assign(owner.id, title: "Check issue", detail: "Read only")
        try db.db.run("""
            INSERT INTO position_proposals(position_id,channel,title,body,reason,status,created_at)
            VALUES (?,'test','Review draft','body','reason','pending',1)
            """, [.text(editor.id)])
        let items = try PositionWork.load(db, positions: core.all())
        let snap = TaskHubBuilder.build(
            projects: [], worktrees: [tree], activeAgents: [], agentReviews: [], sessions: [],
            runs: [], workers: [], plans: [:], meters: [:], checks: [:], checkpoints: [:], progress: [:],
            advanceErrors: [:], bots: [], botRuns: [], pendingBotIDs: [], waitingBotIDs: [], backgroundBotIDs: [],
            unpublishedBotRunIDs: [], pendingRepairs: [], chatApprovalCount: 0, hasAutomationApproval: false, positionWork: items
        )
        XCTAssertEqual(snap.items.map(\.title), ["Review draft", "Check issue"])
        XCTAssertEqual(snap.items.map(\.bucket), [.needsYou, .waiting])
        XCTAssertEqual(snap.items.map(\.primaryAction.kind), [.openPositions(editor.id), .openPositions(owner.id)])
        XCTAssertEqual(snap.attentionCount, 1)
        XCTAssertEqual(snap.pendingCount, 0, "Position approvals are on the board, not in the agent inbox")
        XCTAssertEqual(snap.filtered(filter: .waiting, kind: .position, projectId: tree.projectId, query: "read only").count, 1)
    }

    func testTeamArtworkUsesCapabilitiesAndBotRole() {
        var job = Position(name: "A", mission: "B")
        XCTAssertEqual(TeamCreature.job(job), .puffer)
        job.answers = true
        XCTAssertEqual(TeamCreature.job(job), .seal)
        job.codes = true
        XCTAssertEqual(TeamCreature.job(job), .octopus)
        var bot = BotRecord(name: "邮件摘要", role: "", preamble: "")
        XCTAssertEqual(TeamCreature.bot(bot), .courier)
        bot.name = "Review"
        XCTAssertEqual(TeamCreature.bot(bot), .crab)
        bot.name = "Assistant"
        XCTAssertEqual(TeamCreature.bot(bot), .jelly)
    }

    @MainActor
    func testTeamNavigationReplacesExistingBoards() {
        let wb = WorkbenchState.shared
        let previous = wb.board
        let start = wb.showStart
        defer { wb.board = previous; wb.showStart = start }
        wb.showStart = true
        wb.board = .team(.overview)
        XCTAssertFalse(wb.showStart)
        XCTAssertTrue(wb.showBotsBoard)
        wb.board = .member(.job("job"))
        XCTAssertEqual(wb.teamPage, .positions)
        wb.board = .member(.bot("bot"))
        XCTAssertEqual(wb.teamPage, .bots)
        wb.board = .team(.overview)
        XCTAssertEqual(wb.teamPage, .overview)
        wb.board = .team(.bots)
        wb.board = .tasks
        XCTAssertNil(wb.teamPage)
        XCTAssertTrue(wb.showTaskBoard)
        wb.board = .team(.positions)
        XCTAssertFalse(wb.showTaskBoard)
        wb.board = .fleet
        XCTAssertNil(wb.teamPage)
        XCTAssertTrue(wb.showFleetBoard)
    }

    func testCountsStayConsistentWithInboxAndOldLiveBots() throws {
        let recent = (0..<30).map { BotRunRecord(id: String($0), botId: "test", status: .completed) }
        let older = [BotRunRecord(id: "run", botId: "test", status: .running),
                     BotRunRecord(id: "credit", botId: "test", status: .running),
                     BotRunRecord(id: "review", botId: "test", status: .queued),
                     BotRunRecord(id: "history", botId: "test", status: .completed)]
        let snap = TaskHubBuilder.build(
            projects: [], worktrees: [], activeAgents: [], agentReviews: [], sessions: [],
            runs: [], workers: [], plans: [:], meters: [:], checks: [:], checkpoints: [:], progress: [:],
            advanceErrors: [:], bots: [], botRuns: recent + older, pendingBotIDs: ["review"],
            waitingBotIDs: ["credit"], backgroundBotIDs: [], unpublishedBotRunIDs: [],
            pendingRepairs: [], chatApprovalCount: 2, hasAutomationApproval: true, fleetRequestCount: 1
        )
        XCTAssertNotEqual(snap.items.first { $0.id == "chat-approvals" }?.source,
                          snap.items.first { $0.id == "automation-approval" }?.source)
        XCTAssertEqual(snap.pendingCount, 6)
        XCTAssertEqual(snap.attentionCount, 3)
        XCTAssertEqual(snap.runningCount, 1)
        XCTAssertEqual(snap.counts[.done], 30)
        XCTAssertEqual(snap.items.filter { $0.bucket == .running }.map(\.id), ["bot-run"])
    }

    func testNestedTraceSurvivesReloadWithoutChargingMainTurnTwice() throws {
        let db = try ToolulaDatabase(layout: layout)
        let project = try WorkspaceManager(store: db, layout: layout).addProject(path: layout.root.path, kind: .folder)
        let tree = try XCTUnwrap(db.listWorktrees(projectId: project.id).first)
        var session = AgentSession(worktreeId: tree.id, provider: .claude)
        session.entries = [AgentEntry(.user, "test")]
        var turn = AgentTurn()
        func feed(_ line: String) throws {
            for event in NativeAgent.claude.events(line: Data(line.utf8)) { try turn.apply(event, to: &session) }
        }
        try feed(#"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"a","name":"Agent"}]}}"#)
        let child = #"{"type":"assistant","parent_tool_use_id":"a","message":{"id":"m","usage":{"input_tokens":10,"output_tokens":5},"content":[{"type":"thinking","thinking":"private-analysis"},{"type":"text","text":"checking"},{"type":"tool_use","id":"b","name":"Agent"}]}}"#
        try feed(child)
        try feed(child)
        XCTAssertEqual(session.entries[1].childTokens, 15)
        XCTAssertNil(turn.usage)
        try feed(#"{"type":"assistant","parent_tool_use_id":"b","message":{"content":[{"type":"tool_use","id":"c","name":"Read"}]}}"#)
        try feed(#"{"type":"user","parent_tool_use_id":"b","message":{"content":[{"type":"tool_result","tool_use_id":"c","is_error":true,"content":"file missing"}]}}"#)
        try feed(#"{"type":"system","subtype":"task_notification","tool_use_id":"a","usage":{"total_tokens":25,"cost_usd":0.02}}"#)
        try feed(#"{"type":"result","usage":{"input_tokens":100},"total_cost_usd":0.1,"result":"main response"}"#)
        try db.saveAgentSession(session)
        let loaded = try XCTUnwrap(db.agentSession(id: session.id, worktreeId: tree.id))
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(loaded), as: UTF8.self).contains("private-analysis"))
        let trace = TaskTrace(entries: loaded.entries)
        let root = try XCTUnwrap(trace.roots.first)
        XCTAssertEqual(trace.roots.count, 1)
        XCTAssertTrue(root.failed)
        XCTAssertEqual(root.entry.childTokens, 25)
        XCTAssertEqual(root.entry.childUSD, 0.02)
        XCTAssertEqual(root.entry.childResponse, "checking")
        XCTAssertEqual(root.children.first?.children.first?.entry.detail, "file missing")
        XCTAssertEqual(trace.response, "main response")
        XCTAssertEqual(trace.usage?.tokens, 100)
        XCTAssertEqual(trace.usage?.reportedUSD, 0.1)
        XCTAssertEqual(trace.usage, turn.usage)
        let sample = try XCTUnwrap(TurnSample(loaded, turn: loaded.entries[0].id))
        XCTAssertEqual(sample.usage?.tokens, 100)
        XCTAssertEqual(sample.failed, 1)
        XCTAssertNil(TurnSample(loaded, turn: UUID()))

        turn = AgentTurn()
        try feed(#"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"a","name":"Agent"}]}}"#)
        XCTAssertEqual(TaskTrace(entries: session.entries).roots.count, 2)
    }

    func testOrphanedAndCyclicToolsRemainVisible() throws {
        var session = AgentSession(worktreeId: "w", provider: .claude)
        var turn = AgentTurn()
        try turn.apply(.tool(id: "a", label: "Agent", detail: "", succeeded: nil, parent: "b"), to: &session)
        try turn.apply(.tool(id: "b", label: "Agent", detail: "", succeeded: false, parent: "a"), to: &session)
        let trace = TaskTrace(entries: session.entries)
        XCTAssertEqual(trace.roots.count, 1)
        XCTAssertEqual(trace.roots.first?.children.count, 1)
        XCTAssertTrue(try XCTUnwrap(trace.roots.first).failed)
        let orphan = TaskTrace(entries: Array(session.entries.suffix(1)))
        XCTAssertEqual(orphan.roots.count, 1)
    }
}

extension TaskHubTests {
    @MainActor
    func testBatchSkipsReviewsAndRestoresOnlyArchivedCompletions() throws {
        let db = try ToolulaDatabase(layout: layout)
        let mgr = WorkspaceManager(store: db, layout: layout)
        let project = try mgr.addProject(path: layout.root.path, kind: .folder)
        let tree = try XCTUnwrap(db.listWorktrees(projectId: project.id).first)
        let runtime = AgentRuntime(store: db)
        let fleet = FleetOrchestrator(database: db, workspaceManager: mgr, autoPoll: false)
        for i in 0...2 {
            let session = AgentSession(worktreeId: tree.id, provider: .codex)
            _ = try runtime.submit(session, prompt: "test \(i)", requireApproval: i == 2, launch: {})
        }
        let bots = (1...2).map { BotRunRecord(id: String($0), botId: "test", status: .completed) }
        func snapshot() throws -> TaskHubSnapshot {
            TaskHubBuilder.build(projects: [project], worktrees: [tree], activeAgents: try runtime.active(),
                agentReviews: try runtime.reviews(), sessions: [], runs: [], workers: [], plans: [:], meters: [:],
                checks: [:], checkpoints: [:], progress: [:], advanceErrors: [:], bots: [], botRuns: bots,
                pendingBotIDs: [], waitingBotIDs: [], backgroundBotIDs: [], unpublishedBotRunIDs: [],
                pendingRepairs: [], chatApprovalCount: 0, hasAutomationApproval: false)
        }
        var archive = Data()
        let pause = BatchRequest(.pause, items: try snapshot().items, active: try runtime.active(), fleet: fleet)
        XCTAssertEqual(pause.entries.count, 2)
        XCTAssertEqual(pause.skipped, 3)
        XCTAssertTrue(pause.execute(database: db, archive: &archive).isEmpty)
        XCTAssertEqual(try runtime.active().filter { $0.manuallyPaused == true }.count, 2)
        XCTAssertEqual(try runtime.reviews().count, 1)
        XCTAssertEqual(pause.execute(database: db, archive: &archive).count, 2)
        let snap = try snapshot()
        let resume = BatchRequest(.resume, items: snap.items, active: try runtime.active(), fleet: fleet)
        XCTAssertEqual(resume.entries.count, 2)
        let hide = BatchRequest(.archive, items: snap.items, active: try runtime.active(), fleet: fleet)
        XCTAssertTrue(hide.execute(database: db, archive: &archive).isEmpty)
        XCTAssertEqual(TaskArchive.partition(snap, data: archive, archived: false).items.count, 3)
        let archived = TaskArchive.partition(snap, data: archive, archived: true)
        XCTAssertEqual(archived.items.count, 2)
        let restore = BatchRequest(.unarchive, items: archived.items, active: try runtime.active(), fleet: fleet)
        XCTAssertTrue(restore.execute(database: db, archive: &archive).isEmpty)
        XCTAssertEqual(TaskArchive.partition(snap, data: archive, archived: false).items, snap.items)
    }
}

extension TaskHubTests {
    func testArchiveSurvivesHistoryLimitAndNewActivityReturnsToBoard() throws {
        let db = try ToolulaDatabase(layout: layout)
        let project = try WorkspaceManager(store: db, layout: layout).addProject(path: layout.root.path, kind: .folder)
        let tree = try XCTUnwrap(db.listWorktrees(projectId: project.id).first)
        var saved = TaskSession(id: UUID(), tree: tree.id, provider: .codex, title: "archived", issue: nil,
                                updated: Date(timeIntervalSince1970: 123))
        let keys: Set<String> = [saved.archiveKey]
        let data = try JSONEncoder().encode(keys)
        let recent = (0..<13).map { TaskSession(id: UUID(), tree: tree.id, provider: .codex, title: String($0), issue: nil) }
        func snapshot(_ sessions: [TaskSession]) -> TaskHubSnapshot {
            TaskHubBuilder.build(projects: [project], worktrees: [tree], activeAgents: [], agentReviews: [], sessions: sessions,
                runs: [], workers: [], plans: [:], meters: [:], checks: [:], checkpoints: [:], progress: [:],
                advanceErrors: [:], bots: [], botRuns: [], pendingBotIDs: [], waitingBotIDs: [], backgroundBotIDs: [],
                unpublishedBotRunIDs: [], pendingRepairs: [], chatApprovalCount: 0, hasAutomationApproval: false, archives: keys)
        }
        let initial = snapshot(recent + [saved])
        XCTAssertEqual(TaskArchive.partition(initial, data: data, archived: true).items.map(\.title), ["archived"])
        XCTAssertEqual(TaskArchive.partition(initial, data: data, archived: false).items.count, 12)
        saved.updated = Date(timeIntervalSince1970: 124)
        let next = snapshot([saved] + recent)
        XCTAssertTrue(TaskArchive.partition(next, data: data, archived: true).items.isEmpty)
        XCTAssertTrue(TaskArchive.partition(next, data: data, archived: false).items.contains { $0.title == "archived" })
    }
}
