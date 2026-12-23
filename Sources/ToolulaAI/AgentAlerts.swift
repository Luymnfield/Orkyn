import AppKit
import Combine
import ToolulaCore

/// Tells the user when a coding task ends or needs them while they are not looking at it.
@MainActor
final class AgentAlerts {
    static let shared = AgentAlerts()
    /// Conversations on screen.
    var visible: Set<UUID> = []
    private var known: [UUID: AgentRuntime.Active] = [:]
    private var asked: Set<UUID>?
    private var subscriptions: Set<AnyCancellable> = []

    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: "agentAlerts") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "agentAlerts") }
    }

    func start() {
        guard subscriptions.isEmpty else { return }
        WorkbenchState.shared.$activeAgents.sink { [weak self] in self?.changed($0) }.store(in: &subscriptions)
        WorkbenchState.shared.$agentReviews.sink { [weak self] in self?.asks($0) }.store(in: &subscriptions)
    }

    enum Outcome: Equatable { case done(String), failed(String) }

    /// Nil when there is nothing to tell: the user stopped it, or the work goes on elsewhere.
    nonisolated static func outcome(before: AgentRuntime.Active.State, last: AgentEntry?, answer: String, delegated: Bool) -> Outcome? {
        guard [.running, .awaitingApproval].contains(before), !delegated, let last else { return nil }
        switch last.kind {
        case .failure: return .failed(last.text)
        case .interrupted: return last.detail == "declined" ? nil : .failed(String(localized: "任务中断了，可能是它的进程意外退出。"))
        case .terminal: return nil
        default: return .done(answer)
        }
    }

    private func looking(_ id: UUID) -> Bool { NSApp.isActive && visible.contains(id) }

    private func changed(_ jobs: [AgentRuntime.Active]) {
        let now = Dictionary(jobs.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let ended = known.values.filter { now[$0.id] == nil }
        if known.isEmpty, !now.isEmpty, Self.enabled { Notifier.requestPermission() }
        known = now
        guard Self.enabled, let database = CoreBridge.shared.database else { return }
        for job in ended where !looking(job.id) {
            Task {
                let outcome = await Task.detached(priority: .utility) { () -> Outcome? in
                    guard let session = try? database.agentSession(id: job.id, worktreeId: job.worktreeId), !session.busy,
                          session.duty == nil else { return nil }   // The job page tells about its shifts.
                    let team = Orchestration(store: database)
                    // A worker reports to its coordinator, and a coordinator is not done before its workers are.
                    let worker = (try? team.worker(session: job.id)).flatMap { $0 }.map { $0.state != .handedOff } ?? false
                    let delegated = worker || ((try? team.workers(of: job.id)) ?? []).contains(where: \.state.active)
                    let answer = session.entries.last { $0.kind == .assistant }?.text ?? ""
                    return Self.outcome(before: job.state, last: session.entries.last, answer: answer, delegated: delegated)
                }.value
                let title = WorkbenchState.shared.agentTitles[job.id] ?? job.title, link = "toolula://agent/\(job.id.uuidString)"
                switch outcome {
                case .done(let text): Notifier.send(title: "✅ " + title, body: text.isEmpty ? String(localized: "任务完成") : Self.plain(text), link: link)
                case .failed(let text): Notifier.send(title: "⚠️ " + title + String(localized: "（没有完成）"), body: Self.plain(text), link: link)
                case nil: break
                }
            }
        }
    }

    private func asks(_ items: [AgentRuntime.Review]) {
        let before = asked
        asked = Set(items.map(\.id))
        guard Self.enabled, let before else { return }   // What was already open at launch is under Needs You.
        // Orkyn's own tools notify by themselves, and a task that waits for its start was just written by the user.
        for item in items where !before.contains(item.id) && item.own != true && !item.tool.isEmpty && !looking(item.sessionId) {
            let title = WorkbenchState.shared.agentTitles[item.sessionId] ?? item.provider.name
            let body = item.questions?.first?.question ?? (item.plan == nil ? String(localized: "需要你的许可：\(item.tool)") : String(localized: "计划写好了，等你确认。"))
            Notifier.send(title: "✋ " + title, body: Self.plain(body), link: "toolula://agent/\(item.sessionId.uuidString)")
        }
    }

    nonisolated static func plain(_ text: String) -> String {
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "#*-> ")) }
        return String(lines.filter { !$0.isEmpty && !$0.hasPrefix("```") }.joined(separator: " ").replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "").prefix(200))
    }

    func open(_ id: UUID, app: AppState) {
        guard let row = try? CoreBridge.shared.database?.db.query("SELECT provider,worktree_id FROM agent_sessions WHERE id=?", [.text(id.uuidString)]).first,
              let provider = row.string("provider").flatMap(NativeAgent.init(rawValue:)), let tree = row.string("worktree_id") else { return }
        if !WorkbenchState.shared.worktrees.contains(where: { $0.id == tree }) { WorkbenchState.shared.refreshFleetState() }
        WorkbenchState.shared.navigate(.session(tree, provider, id), app: app)
    }
}
