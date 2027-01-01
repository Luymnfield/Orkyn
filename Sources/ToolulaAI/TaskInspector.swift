import SwiftUI
import ToolulaCore

/// A bounded forest of recent calls. A pruned, missing or corrupt parent never hides a failure.
struct TaskTrace {
    struct Node: Identifiable {
        let entry: AgentEntry
        let children: [Node]
        let failed: Bool
        var id: UUID { entry.id }
    }

    let roots: [Node]
    let usage: FleetUsage?
    let response: String
    let failure: String

    init(entries: [AgentEntry]) {
        let calls = Array(entries.reversed().lazy.filter { $0.kind == .tool && $0.compaction == nil }.prefix(120).reversed())
        let ids = Set(calls.map(\.id))
        let groups = Dictionary(grouping: calls, by: \.parentTool)
        var seen = Set<UUID>()
        func make(_ entry: AgentEntry) -> Node? {
            guard seen.insert(entry.id).inserted else { return nil }
            let children = (groups[entry.id] ?? []).compactMap(make)
            return Node(entry: entry, children: children, failed: entry.succeeded == false || entry.childState == .failed ||
                        entry.childState == .stopped || children.contains(where: \.failed))
        }
        let top = calls.filter { $0.parentTool.map(ids.contains) != true }
        roots = top.compactMap(make) + calls.compactMap(make)
        let latest = entries.reversed().prefix { $0.kind != .user || $0.isSteered }
        usage = entries.last(where: { $0.kind == .user && !$0.isSteered })?.turnUsage
        response = String((latest.first { $0.kind == .assistant }?.text ?? "").suffix(1600))
        failure = latest.first { $0.kind == .failure }?.text ?? ""
    }
}

private struct TraceRow: View {
    let node: TaskTrace.Node
    @State private var expanded: Bool

    init(node: TaskTrace.Node) {
        self.node = node
        _expanded = State(initialValue: node.failed)
    }

    var body: some View {
        let entry = node.entry
        let finished = entry.childState == .completed || (entry.childState == nil && entry.succeeded == true)
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 7) {
                if !entry.detail.isEmpty {
                    Text(verbatim: entry.detail).monospaced().textSelection(.enabled)
                }
                if let response = entry.childResponse {
                    Text(verbatim: response).textSelection(.enabled)
                }
                ForEach(node.children) { child in
                    TraceRow(node: child)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 6)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: node.failed ? "exclamationmark.triangle.fill" :
                        (finished ? "checkmark.circle.fill" : "circle.dotted"))
                    .foregroundStyle(node.failed ? PelorusTheme.amber : (finished ? PelorusTheme.live : .secondary))
                    .accessibilityLabel(node.failed ? Text("执行失败") : (finished ? Text("已完成") : Text("等待结果")))
                Text(verbatim: entry.text).fontWeight(.medium).lineLimit(2)
                    .help(Text(verbatim: entry.text))
                if entry.childState == .running { Text("进行中").foregroundStyle(.secondary) }
                if entry.childState == .stopped { Text("已停止").foregroundStyle(.secondary) }
                if !node.children.isEmpty { Text(verbatim: "· \(node.children.count)").foregroundStyle(.secondary) }
                Spacer(minLength: 0)
                if let tokens = entry.childTokens {
                    Text(verbatim: "\(tokens) Token").monospacedDigit().foregroundStyle(.secondary)
                }
                if let usd = entry.childUSD {
                    Text(verbatim: String(format: "$%.4f", usd)).monospacedDigit()
                }
            }
        }
        .font(.caption)
    }
}

struct TaskInspector: View {
    let item: TaskHubItem
    let close: () -> Void
    let perform: (TaskHubAction) -> Void
    @ObservedObject private var fleet = FleetOrchestrator.shared
    @ObservedObject private var bots = BotOrchestrator.shared
    @ObservedObject private var github = GitHubMonitor.shared
    @State private var trace: TaskTrace?
    @State private var progress: AgentProgress?
    @State private var readError: String?

    private var worker: FleetWorkerRecord? {
        guard case .worker(let key) = item.source else { return nil }
        return fleet.workers.first { $0.id == key }
    }

    private struct SessionKey: Equatable {
        let tree: String
        let id: UUID
        let active: Bool
    }

    private var session: SessionKey? {
        let active = item.bucket != .done
        if case .session(let tree, let id) = item.source { return SessionKey(tree: tree, id: id, active: active) }
        if let worker, let id = worker.nativeSessionID {
            return SessionKey(tree: worker.worktreeId, id: id, active: [.running, .queued, .needsUser].contains(worker.status))
        }
        return nil
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("任务详情", systemImage: "sidebar.right").font(.headline)
                Spacer()
                Button(action: close) { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                    .buttonStyle(.plain).keyboardShortcut(.cancelAction).accessibilityLabel(Text("关闭"))
            }.padding(16)
            PaneLine()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(verbatim: item.statusLabel).font(.caption.bold())
                            .foregroundStyle(item.tone == .attention ? PelorusTheme.amber : PelorusTheme.accentText)
                        Text(verbatim: item.title).font(.title3.bold()).textSelection(.enabled)
                        Text(verbatim: [item.who, item.context].filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary)
                        if let badge = item.badgeText { Text(verbatim: badge).font(.caption.monospacedDigit()) }
                        if item.detail != item.title { note(item.detail) }
                    }
                    sourceDetails
                    if let readError { note(readError) }
                    if let trace {
                        if !trace.failure.isEmpty { note(trace.failure).foregroundStyle(PelorusTheme.amber) }
                        if let value = trace.usage, worker == nil {
                            block("本轮用量", "chart.bar") {
                                Text(verbatim: "\(value.tokens) Token  ·  " + (value.reportedUSD.map { String(format: "$%.4f", $0) } ?? String(localized: "费用不完整")))
                            }
                        }
                        if !trace.roots.isEmpty {
                            block("执行轨迹", "list.bullet.indent") {
                                ForEach(trace.roots) { TraceRow(node: $0) }
                            }
                        }
                        if !trace.response.isEmpty { block("最近回复", "text.bubble") { note(trace.response) } }
                    }
                    if let files = (progress ?? worker.flatMap { fleet.progress[$0.id] })?.files, !files.isEmpty {
                        block("文件改动", "doc.on.doc") { note(files.joined(separator: "\n")).monospaced() }
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            PaneLine()
            HStack {
                if let secondary = item.secondaryAction {
                    Button { perform(secondary) } label: { Text(verbatim: secondary.title) }.buttonStyle(.studioSoft)
                }
                Spacer()
                Button { perform(item.primaryAction) } label: { Text(verbatim: item.primaryAction.title) }
                    .buttonStyle(.pelorusPrimary)
            }.controlSize(.small).padding(14)
        }
        .background(PelorusTheme.surface)
        .task(id: session) { await observe(session) }
    }

    @ViewBuilder private var sourceDetails: some View {
        switch item.source {
        case .worker:
            if let worker { fleetDetails(worker) }
        case .assignment(let run, let id):
            if let assignment = fleet.plans[run]?.proposal.tasks.first(where: { $0.id == id }) {
                assignmentDetails(assignment)
            }
        case .bot(let id):
            if let job = bots.runs.first(where: { $0.id == id }) {
                block("执行记录", "cpu") {
                    note(job.triggerReason)
                    note(job.summary)
                    if job.changedFileCount > 0 { Text(verbatim: "\(job.changedFileCount)  +\(job.additions) −\(job.deletions)") }
                }
            }
        case .repair(let id):
            if let repair = github.pendingRepairs.first(where: { $0.id == id }) {
                block("检查失败", "exclamationmark.triangle") {
                    note(repair.headSHA).monospaced()
                    note(repair.failedChecks.joined(separator: "\n"))
                    if let url = repair.url { Link(repair.reference, destination: url) }
                }
            }
        case .session, .chatApprovals, .automationApproval, .position:
            EmptyView()
        }
    }

    @ViewBuilder private func fleetDetails(_ worker: FleetWorkerRecord) -> some View {
        if let plan = fleet.plans[worker.runId],
           let assignment = plan.proposal.tasks.first(where: { plan.workerId($0.id) == worker.id }) {
            assignmentDetails(assignment)
        }
        if !worker.summary.isEmpty && worker.summary != item.detail { note(worker.summary) }
        if let cp = fleet.checkpoints[worker.id] { FleetCheckpointRow(entry: cp) }
        if let check = fleet.checks[worker.id] { FleetCheckRow(check: check, retry: nil) }
        if let meter = fleet.meters[worker.runId] {
            if let spend = meter.workers[worker.id] { usage("执行用量", spend) }
            if let review = meter.reviews[worker.id] { usage("审查用量", review) }
        }
        if let hops = fleet.recoveries[worker.id], !hops.isEmpty {
            block("接管记录", "arrow.triangle.swap") {
                ForEach(hops) { hop in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: "#\(hop.hop)  \(hop.sourceProvider?.name ?? "—") → \(hop.target.name)")
                            .fontWeight(.medium)
                        Text(hop.createdAt, style: .time).foregroundStyle(.secondary)
                        note(hop.reasonLabel)
                        if let error = hop.error { note(error).foregroundStyle(PelorusTheme.amber) }
                    }
                }
            }
        }
    }

    private func assignmentDetails(_ task: FleetProposal.Assignment) -> some View {
        block("任务", "list.bullet") {
            note(task.task)
            Text("验收标准").foregroundStyle(.secondary)
            note(task.acceptance)
        }
    }

    private func usage(_ title: LocalizedStringKey, _ spend: FleetSpend) -> some View {
        block(title, "chart.bar") {
            Text(verbatim: FleetBudgetView.summary(spend)).monospacedDigit()
        }
    }

    private func note(_ text: String) -> some View {
        Text(verbatim: text).font(.callout).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
    }

    private func block<Content: View>(_ title: LocalizedStringKey, _ symbol: String,
                                      @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            PaneLine()
            Label(title, systemImage: symbol).font(.caption.bold()).foregroundStyle(.secondary)
            content()
        }.font(.caption)
    }

    private func observe(_ key: SessionKey?) async {
        trace = nil
        progress = nil
        readError = nil
        guard let key, let db = CoreBridge.shared.database else { return }
        let signal = AgentSignal(key.id, every: .seconds(2))
        defer { withExtendedLifetime(signal) {} }
        var ticks = signal.ticks.makeAsyncIterator()
        while !Task.isCancelled {
            guard !Task.isCancelled else { return }
            do {
                let (latest, observation) = try await Task.detached(priority: .utility) {
                    let current = try db.agentSession(id: key.id, worktreeId: key.tree)
                    return (current.map { TaskTrace(entries: $0.entries) }, try db.agentProgress(session: key.id).first)
                }.value
                guard !Task.isCancelled else { return }
                trace = latest
                progress = observation
                readError = nil
            } catch {
                guard !Task.isCancelled else { return }
                readError = error.localizedDescription
            }
            guard key.active, await ticks.next() != nil else { return }
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
        }
    }
}
