import SwiftUI
import ToolulaCore

/// Per-turn counters for standalone agents. Fleet totals already include their own turn snapshots.
struct TurnSample: Sendable, Equatable {
    let succeeded, failed, unresolved: Int
    let usage: FleetUsage?
    let last: String

    init?(_ session: AgentSession, turn: UUID) {
        guard let start = session.entries.lastIndex(where: { $0.id == turn && $0.kind == .user }) else { return nil }
        let entries = session.entries[start...]
        let tools = entries.filter { $0.kind == .tool && $0.compaction == nil }
        succeeded = tools.filter { $0.succeeded == true }.count
        failed = tools.filter { $0.succeeded == false }.count
        unresolved = tools.count - succeeded - failed
        let visibleBytes = entries.reduce(0) { $0 + $1.text.utf8.count + $1.detail.utf8.count }
        usage = session.entries[start].turnUsage ?? (visibleBytes == 0 ? nil : FleetUsage(tokens: nil, bytes: visibleBytes))
        last = String((entries.last { $0.kind == .assistant || $0.kind == .tool }?.text ?? "").prefix(160))
    }
}

struct AgentMonitor: View {
    let items: [TaskHubItem]
    let active: [AgentRuntime.Active]
    let inspect: (TaskHubItem) -> Void
    @ObservedObject private var fleet = FleetOrchestrator.shared
    @State private var samples = [UUID: TurnSample]()

    private var rows: [TaskHubItem] {
        let visible = items.filter {
            switch $0.source {
            case .assignment, .worker: return true
            case .session, .bot: return $0.bucket != .done
            default: return false
            }
        }
        // Keep active work and its blockers above long histories of finished runs.
        let groups = Dictionary(grouping: visible, by: \.bucket)
        return [TaskHubFilter.running, .needsYou, .waiting, .done].flatMap { groups[$0] ?? [] }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("实时监控", systemImage: "waveform.path.ecg").font(.headline)
                Spacer()
                Text("用量按助手上报，≈ 表示估算").font(.caption).foregroundStyle(.secondary)
            }
            if rows.isEmpty { Text("当前没有匹配的任务").foregroundStyle(.secondary).padding() }
            ForEach(rows) { item in
                Button { inspect(item) } label: { row(item) }.buttonStyle(.plain)
            }
        }
        .task(id: active) {
            guard let db = CoreBridge.shared.database else { return }
            while !Task.isCancelled {
                let latest = await Task.detached(priority: .utility) { [active] in
                    var result = [UUID: TurnSample]()
                    for job in active {
                        guard let turn = job.turnID, let session = try? db.agentSession(id: job.id, worktreeId: job.worktreeId) else { continue }
                        result[job.id] = TurnSample(session, turn: turn)
                    }
                    return result
                }.value
                guard !Task.isCancelled else { return }
                if samples != latest { samples = latest }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func assignment(_ item: TaskHubItem) -> (FleetPlan, FleetProposal.Assignment)? {
        switch item.source {
        case .assignment(let run, let index):
            if let plan = fleet.plans[run], let task = plan.proposal.tasks.first(where: { $0.id == index }) { return (plan, task) }
        case .worker(let id):
            if let worker = fleet.workers.first(where: { $0.id == id }), let plan = fleet.plans[worker.runId],
               let task = plan.proposal.tasks.first(where: { plan.workerId($0.id) == id }) { return (plan, task) }
        default: break
        }
        return nil
    }

    @ViewBuilder private func row(_ item: TaskHubItem) -> some View {
        let assignment = assignment(item)
        let worker = fleet.workers.first { item.source == .worker($0.id) }
        let auto = worker.flatMap { fleet.progress[$0.id] }
        let session: UUID? = {
            if case .session(_, let id) = item.source { return id }
            return worker?.nativeSessionID
        }()
        let sample = session.flatMap { samples[$0] }
        let headline: String = {
            if case .assignment = item.source, let (plan, task) = assignment {
                return task.role + " · " + plan.proposal.title
            }
            return item.title
        }()
        let color = item.bucket == .running ? PelorusTheme.live : item.bucket == .needsYou ? PelorusTheme.amber : PelorusTheme.subtle
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Circle().fill(color).frame(width: 8, height: 8)
                if let (_, task) = assignment { Text(verbatim: "#\(task.id)").monospacedDigit().foregroundStyle(.secondary) }
                Text(verbatim: headline).fontWeight(.semibold).lineLimit(1)
                Spacer()
                Text(verbatim: item.statusLabel).foregroundStyle(color)
                Image(systemName: "chevron.right").foregroundStyle(.tertiary)
            }
            HStack {
                Text(verbatim: item.who + " · " + item.context).lineLimit(1)
                Spacer()
                if sample != nil || auto != nil {
                    Label(String(sample?.succeeded ?? auto?.succeeded ?? 0), systemImage: "checkmark.circle")
                    Label(String(sample?.failed ?? auto?.failed ?? 0), systemImage: "exclamationmark.triangle")
                    Label(String(sample?.unresolved ?? auto?.unresolved ?? 0), systemImage: "hourglass")
                }
            }.foregroundStyle(.secondary).font(.caption.monospacedDigit())
            Text(verbatim: sample.map { $0.last.isEmpty ? item.detail : $0.last } ?? item.detail)
                .font(.callout).lineLimit(2).multilineTextAlignment(.leading)
            if let (plan, task) = assignment, !task.dependsOn.isEmpty {
                dependencies(plan, task)
            }
            if let worker, let meter = fleet.meters[worker.runId] {
                if let spend = meter.workers[worker.id] { spendLine("执行用量", spend) }
                if let spend = meter.reviews[worker.id] { spendLine("审查用量", spend) }
            } else if let usage = sample?.usage, item.bucket == .running || (sample?.usage?.estimated == false) {
                Text(verbatim: Self.format(usage.tokens, usage.estimated, usage.reportedUSD)).font(.caption.monospacedDigit())
            }
        }.padding(14).frame(maxWidth: .infinity, alignment: .leading).pelorusCard(cornerRadius: 12).contentShape(Rectangle())
    }

    private func spendLine(_ title: LocalizedStringKey, _ spend: FleetSpend) -> some View {
        HStack {
            Text(title)
            Text(verbatim: Self.format(spend.tokens, spend.estimatedTokens > 0, spend.unpricedTokens == 0 ? spend.usd : nil,
                                       estimatedPrice: spend.estimatedUSD > 0))
        }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
    }

    static func format(_ count: Int, _ estimated: Bool, _ usd: Double?, estimatedPrice: Bool = false) -> String {
        (estimated ? "≈ " : "") + count.formatted() + " Token" +
            (usd.map { " · " + (estimatedPrice ? "≈ " : "") + String(format: "$%.5f", $0) } ?? "")
    }

    private func dependencies(_ plan: FleetPlan, _ task: FleetProposal.Assignment) -> some View {
        let merged = Set(fleet.workers.filter { $0.runId == plan.id && $0.status == .merged }.map(\.id))
        let count = task.dependsOn.filter { merged.contains(plan.workerId($0)) }.count
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("前置任务")
                Text(verbatim: "\(count) / \(task.dependsOn.count)").monospacedDigit()
                ProgressView(value: Double(count), total: Double(task.dependsOn.count)).frame(maxWidth: 140)
            }
            ForEach(task.dependsOn, id: \.self) { id in
                let key = plan.workerId(id)
                let role = plan.proposal.tasks.first { $0.id == id }?.role ?? ""
                Label("#\(id) " + role + " → #\(task.id)", systemImage: merged.contains(key) ? "checkmark.circle.fill" : "clock")
                    .foregroundStyle(merged.contains(key) ? PelorusTheme.live : PelorusTheme.subtle)
            }
        }.font(.caption)
    }
}
