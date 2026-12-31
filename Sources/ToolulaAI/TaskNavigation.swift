import SwiftUI
import ToolulaCore

/// Read titles across projects in one pass. Transcript text stays out of the command palette.
struct TaskSession: Identifiable, Sendable {
    let id: UUID
    let tree: String
    let provider: NativeAgent
    let title: String
    let issue: String?
    var updated: Date?
    var archiveKey: String { "saved-" + id.uuidString + "/" + String(updated?.timeIntervalSince1970 ?? 0) }

    static func history(_ store: ToolulaDatabase, issue: String? = nil) throws -> [TaskSession] {
        let condition = issue == nil ? "" : "WHERE l.issue_id=?"
        return try store.db.query("""
            SELECT s.id,s.worktree_id,s.provider,s.title,s.updated_at,l.identifier FROM agent_sessions s
            LEFT JOIN linear_sessions l ON l.session_id=s.id \(condition) ORDER BY s.updated_at DESC
            """, issue.map { [.text($0)] } ?? []).compactMap {
            guard let id = $0.string("id").flatMap(UUID.init(uuidString:)),
                  let tree = $0.string("worktree_id"),
                  let provider = $0.string("provider").flatMap(NativeAgent.init(rawValue:)),
                  let title = $0.string("title") else { return nil }
            return TaskSession(id: id, tree: tree, provider: provider, title: title, issue: $0.string("identifier"), updated: $0.double("updated_at").map(Date.init(timeIntervalSince1970:)))
        }
    }
}

struct TaskLink: Identifiable, Equatable {
    enum Target: Equatable {
        case session(String, NativeAgent, UUID)
        case fleet(String)
        case bot(String)
        case checkout(String)
    }
    let id: String
    let icon: String
    let title: String
    let detail: String
    let keywords: String
    let target: Target

    static func status(_ value: String) -> String {
        switch value {
        case "running": return String(localized: "运行中")
        case "queued": return String(localized: "排队中")
        case "stopping": return String(localized: "正在停止…")
        case "failed": return String(localized: "执行失败")
        case "waitingCredit": return String(localized: "等待 Claude 余额恢复")
        case "awaitingApproval": return String(localized: "等待审批")
        case "needs-user": return String(localized: "待处理")
        case "in-review", "needs-review": return String(localized: "待审查")
        case "completed": return String(localized: "已完成")
        case "cancelled": return String(localized: "已取消")
        case "merged": return String(localized: "已合并")
        default: return value
        }
    }

    static func index(trees: [WorktreeRecord], projects: [ProjectRecord], sessions: [TaskSession],
                      active: [AgentRuntime.Active], runs: [FleetRunRecord], workers: [FleetWorkerRecord],
                      bots: [BotRecord], jobs: [BotRunRecord], background: Set<String>, waiting: Set<String>) -> [TaskLink] {
        let issues = Dictionary(uniqueKeysWithValues: sessions.compactMap { item in item.issue.map { (item.id, $0) } })
        let folders = Dictionary(uniqueKeysWithValues: trees.map { ($0.id, $0) })
        let names = Dictionary(uniqueKeysWithValues: projects.map { ($0.id, $0.name) })
        let assignments = Dictionary(grouping: workers, by: \.runId)
        let botNames = Dictionary(uniqueKeysWithValues: bots.map { ($0.id, $0.name) })
        var links: [TaskLink] = []
        var seen = Set<UUID>()
        func addSession(_ id: UUID, _ tree: String, _ provider: NativeAgent, _ title: String, _ state: AgentRuntime.Active.State?, paused: Bool = false) {
            guard let wt = folders[tree], seen.insert(id).inserted else { return }
            let label = paused ? String(localized: "已暂停") : state == .waitingCredit ? String(localized: "等待余额") : state.map { status($0.rawValue) }
            let context = [issues[id], provider.name, label, wt.branch ?? wt.name].compactMap { $0 }.joined(separator: " · ")
            links.append(TaskLink(id: "agent-\(id)", icon: paused ? "pause.circle" : state?.icon ?? "chevron.left.forwardslash.chevron.right",
                title: title.isEmpty ? provider.name : title, detail: context,
                keywords: "agent \(id) \(names[wt.projectId] ?? "") \(wt.name) \(state?.rawValue ?? "") \(state.map { status($0.rawValue) } ?? "")",
                target: .session(tree, provider, id)))
        }
        for item in active { addSession(item.id, item.worktreeId, item.provider, item.title, item.state, paused: item.manuallyPaused == true) }
        for run in runs {
            let team = (assignments[run.id] ?? []).map { "\($0.role) \($0.name) \($0.branch ?? "") \($0.status.rawValue)" }
            links.append(TaskLink(id: "fleet-\(run.id)", icon: "square.stack.3d.up", title: run.title,
                detail: "Fleet · \(status(run.status.rawValue)) · \(names[run.projectId] ?? "")",
                keywords: "\(run.id) \(run.status.rawValue) \(run.prompt.prefix(240)) " + team.joined(separator: " "),
                target: .fleet(run.id)))
        }
        for job in jobs {
            let name = botNames[job.botId] ?? "Bot"
            let state = waiting.contains(job.id) ? "waitingCredit" :
                job.status == .queued && !background.contains(job.id) ? "awaitingApproval" : job.status.rawValue
            let wt = job.worktreeId.flatMap { folders[$0] }
            let project = wt.flatMap { names[$0.projectId] } ?? ""
            let summary = job.summary.replacingOccurrences(of: "\n", with: " ")
            links.append(TaskLink(id: "bot-\(job.id)", icon: "cpu", title: "\(name) · \(summary.prefix(100))",
                detail: "Bot · \(status(state)) · \(job.triggerReason)", keywords: "\(job.id) \(state) \(project) \(job.branch ?? "")",
                target: .bot(job.id)))
        }
        for session in sessions { addSession(session.id, session.tree, session.provider, session.title, nil) }
        for tree in trees {
            links.append(TaskLink(id: "tree-\(tree.id)", icon: "folder", title: tree.displayName ?? tree.name,
                detail: [names[tree.projectId], tree.branch].compactMap { $0 }.joined(separator: " · "),
                keywords: "workspace \(tree.id) \(tree.name) \(tree.path)", target: .checkout(tree.id)))
        }
        return links
    }
}

extension WorkbenchState {
    var waitingForCredit: [AgentRuntime.Active] { activeAgents.filter { $0.state == .waitingCredit } }

    func navigate(_ target: TaskLink.Target, app: AppState) {
        switch target {
        case .session(let tree, let provider, let id):
            guard worktrees.contains(where: { $0.id == tree }) else { return }
            app.section = .workspace
            selectedWorktreeId = tree
            openAgent(provider, id: id)
        case .checkout(let tree):
            guard worktrees.contains(where: { $0.id == tree }) else { return }
            app.section = .workspace
            selectedWorktreeId = tree
            showTaskBoard = false
            showFleetBoard = false
            showBotsBoard = false
        case .fleet(let id):
            guard FleetOrchestrator.shared.runs.contains(where: { $0.id == id }) else { return }
            app.section = .workspace
            FleetOrchestrator.shared.selectedRunId = id
            showFleetBoard = true
        case .bot(let id):
            guard let run = BotOrchestrator.shared.runs.first(where: { $0.id == id }) else { return }
            app.section = .workspace
            BotOrchestrator.shared.selectedBotId = run.botId
            BotOrchestrator.shared.focusedRunID = id
            showPositions = false
            showBotsBoard = true
        }
    }
}
