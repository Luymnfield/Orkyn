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
