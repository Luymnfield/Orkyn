import SwiftUI
import ToolulaCore

extension EnvironmentValues {
    @Entry var taskHub = TaskHubSnapshot(items: [], counts: [:], pendingCount: 0)
}

/// All three surfaces receive the same classification, including absorbed Fleet sessions.
struct TaskHubProvider: ViewModifier {
    @ObservedObject var workbench: WorkbenchState
    @ObservedObject private var positions = PositionCenter.shared
    @ObservedObject private var fleet = FleetOrchestrator.shared
    @ObservedObject private var bots = BotOrchestrator.shared
    @ObservedObject private var workflows = WorkflowCenter.shared
    @ObservedObject private var github = GitHubMonitor.shared
    @EnvironmentObject var chat: ChatStore
    @EnvironmentObject var automations: AutomationStore
    @State private var history: [TaskSession] = []

    @State private var progress: [UUID: AgentProgress] = [:]
    @AppStorage("taskArchives") private var archives = Data()

    private var snapshot: TaskHubSnapshot {
        TaskHubBuilder.build(
            projects: workbench.projects,
            worktrees: workbench.worktrees,
            activeAgents: workbench.activeAgents,
            agentReviews: workbench.agentReviews,
            sessions: history,
            runs: fleet.runs,
            workers: fleet.workers,
            plans: fleet.plans,
            meters: fleet.meters,
            checks: fleet.checks,
            checkpoints: fleet.checkpoints,
            progress: fleet.progress,
            recoveries: fleet.recoveries,
            advanceErrors: fleet.advanceErrors,
            bots: bots.bots,
            botRuns: bots.runs,
            pendingBotIDs: Set(bots.pendingRequests.map(\.id)),
            waitingBotIDs: bots.waitingCreditIDs,
            backgroundBotIDs: bots.backgroundIDs,
            unpublishedBotRunIDs: Set(bots.githubReplies.map(\.runID)).union(bots.chatReplies.map(\.runID)),
            pendingRepairs: github.pendingRepairs,
            chatApprovalCount: chat.approvals.count,
            hasAutomationApproval: automations.approval != nil,
            fleetRequestCount: fleet.pendingRequests.count + workflows.waiting.count,
            replyCount: bots.unpublishedReplies,
            standaloneProgress: progress,
            archives: TaskArchive.keys(archives), positionWork: positions.workItems
        )
    }

    func body(content: Content) -> some View {
        content.environment(\.taskHub, snapshot)
            .onChange(of: workbench.showTaskBoard, initial: true) { _, _ in loadHistory() }
            .onChange(of: archives) { _, _ in loadHistory() }
            .onChange(of: workbench.activeAgents.map(\.id)) { _, _ in loadHistory() }
            .onChange(of: fleet.workers.map(\.id)) { _, _ in loadHistory() }
    }

    private func loadHistory() {
        guard workbench.showTaskBoard, let db = CoreBridge.shared.database else {
            history = []
            progress = [:]
            return
        }
        history = (try? TaskSession.history(db)) ?? []
        let ids = Set(fleet.workers.compactMap(\.nativeSessionID)).union(workbench.activeAgents.map(\.id))
        let hidden = TaskArchive.keys(archives)
        let recent = history.lazy.filter { !ids.contains($0.id) && !hidden.contains($0.archiveKey) }.prefix(12)
        progress = Dictionary(uniqueKeysWithValues: recent.compactMap { item in
            guard let last = try? db.agentProgress(session: item.id).first else { return nil }
            return (item.id, last)
        })
    }
}
