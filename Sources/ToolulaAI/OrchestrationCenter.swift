import SwiftUI
import ToolulaCore

/// The app's side of orchestration: serves the tools, opens workers and closes finished ones.
@MainActor
final class OrchestrationCenter: ObservableObject {
    static let shared = OrchestrationCenter()
    /// When each agent last connected to Orkyn's tools. The only proof that its CLI really loads them.
    @Published private(set) var seen: [String: Double] = UserDefaults.standard.dictionary(forKey: "agentToolsSeen") as? [String: Double] ?? [:]
    private var upkeep: Task<Void, Never>?

    func start() {
        guard upkeep == nil else { return }
        AgentAlerts.shared.start()
        upkeep = Task { [weak self] in
            while !Task.isCancelled {
                await self?.closeFinished()
                try? await Task.sleep(for: .seconds(15))
            }
        }
    }

    // MARK: Tools

    func tools(_ session: UUID, database: ToolulaDatabase?) -> [[String: Any]] {
        guard let database else { return [] }
        if let row = try? database.db.query("SELECT provider FROM agent_sessions WHERE id=?", [.text(session.uuidString)]).first,
           let provider = row.string("provider") {
            seen[provider] = Date().timeIntervalSince1970
            UserDefaults.standard.set(seen, forKey: "agentToolsSeen")
        }
        return (try? Orchestration(store: database).tools(for: session)) ?? []
    }

    func call(_ name: String, _ arguments: [String: Any], session: UUID, database: ToolulaDatabase) async throws -> String {
        let models = Dictionary(uniqueKeysWithValues: NativeAgent.allCases.map { ($0, AgentModels.shared.list($0)) })
        if name == "agents_list" { for agent in NativeAgent.allCases where agent.executable != nil { AgentModels.shared.refresh(agent) } }
        // A new workspace appears in the sidebar at once.
        defer { if ["worker_start", "handoff"].contains(name) { WorkbenchState.shared.refreshFleetState() } }
        return try await Orchestration(store: database).call(name, arguments, session: session, models: models)
    }

    // MARK: Workers

    private func closeFinished() async {
        guard let database = CoreBridge.shared.database else { return }
        let workbench = WorkbenchState.shared
        // Whatever the user has open stays.
        var keep = Set(AgentWorkspace.shared.openSessionIDs.map(\.uuidString))
        keep.formUnion(TerminalManager.shared.list().compactMap(\.worktreeId))
        keep.formUnion(workbench.worktrees.map(\.id).filter { EditorRegistry.shared.hasDraft(in: $0) })
        if let selected = workbench.selectedWorktreeId { keep.insert(selected) }
        let kept = keep
        let ids = await Task.detached(priority: .utility) { () -> Set<String>? in
            try? Orchestration(store: database).closeFinished(keep: kept)
            return (try? database.listWorktrees()).map { Set($0.map(\.id)) }
        }.value
        if let ids, ids != Set(workbench.worktrees.map(\.id)) { workbench.refreshFleetState() }
    }

    func open(_ session: UUID, provider: NativeAgent, in tree: String?, workbench: WorkbenchState) {
        guard let tree else { return }
        if !workbench.worktrees.contains(where: { $0.id == tree }) { workbench.refreshFleetState() }
        guard workbench.worktrees.contains(where: { $0.id == tree }) else { return }
        if workbench.selectedWorktreeId != tree { workbench.selectedWorktreeId = tree }
        workbench.openAgent(provider, id: session)
    }
}

/// Whether an agent can take part, from what is really on this Mac.
enum AgentCoverage: Equatable {
    case missing, toolsOff, connected(Date), untested

    @MainActor static func of(_ agent: NativeAgent) -> AgentCoverage {
        guard agent.executable != nil else { return .missing }
        guard AgentToolHost.shared.enabled else { return .toolsOff }
        return OrchestrationCenter.shared.seen[agent.rawValue].map { .connected(Date(timeIntervalSince1970: $0)) } ?? .untested
    }

    var title: String {
        switch self {
        case .missing: return String(localized: "未安装")
        case .toolsOff: return String(localized: "Orkyn 工具已关闭")
        case .connected(let date): return String(localized: "可用，上次连接 \(date.formatted(date: .abbreviated, time: .shortened))")
        case .untested: return String(localized: "已安装，还没有连接过")
        }
    }

    var color: Color {
        switch self {
        case .connected: return PelorusTheme.live
        case .untested, .toolsOff: return PelorusTheme.amber
        case .missing: return PelorusTheme.tertiary
        }
    }
}

struct StatusBadge: View {
    let text: String
    let color: Color
    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(verbatim: text).lineLimit(1)
        }
        .font(.caption.weight(.medium)).foregroundStyle(color)
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(color.opacity(0.1), in: Capsule()).overlay(Capsule().strokeBorder(color.opacity(0.35)))
        .fixedSize()
    }
}

extension Orchestration.State {
    var title: String {
        switch self {
        case .queued: return String(localized: "排队中")
        case .waitingForWorkspace: return String(localized: "等待工作区空闲")
        case .running: return String(localized: "进行中")
        case .awaitingApproval: return String(localized: "等你批准")
        case .asking: return String(localized: "有问题要问")
        case .done: return String(localized: "已完成")
        case .failed: return String(localized: "没有完成")
        case .stopped: return String(localized: "已停止")
        case .handedOff: return String(localized: "已移交")
        }
    }

    var color: Color {
        switch self {
        case .running, .done: return PelorusTheme.live
        case .awaitingApproval, .asking: return PelorusTheme.amber
        case .failed: return PelorusTheme.danger
        default: return PelorusTheme.subtle
        }
    }
}

// MARK: - In the conversation

/// The workers of a conversation and, for a worker, the way back to its coordinator.
struct WorkersPanel: View {
    let session: UUID
    @ObservedObject var workbench: WorkbenchState
    @State private var workers: [Orchestration.Worker] = []
    @State private var origin: (id: UUID, provider: NativeAgent, tree: String, title: String)?
    @State private var folded = false
    @State private var showClosed = false
    @State private var confirmStop = false

    private var active: Int { workers.filter(\.state.active).count }
    private var shown: [Orchestration.Worker] { workers.filter { showClosed || !$0.closed } }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let origin {
                Button { OrchestrationCenter.shared.open(origin.id, provider: origin.provider, in: origin.tree, workbench: workbench) } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "arrow.turn.left.up").foregroundStyle(PelorusTheme.accentText)
                        Text("协调者：\(origin.title)").lineLimit(1)
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right").font(.caption2)
                    }.font(.callout).foregroundStyle(PelorusTheme.subtle).contentShape(Rectangle())
                }.buttonStyle(.plain).help(Text("打开派出这个工作者的对话")).padding(.horizontal, 14)
            }
            if !workers.isEmpty { card }
        }
        .frame(maxWidth: 760).padding(.horizontal, 24).padding(.vertical, workers.isEmpty && origin == nil ? 0 : 10)
        .task(id: session) { await watch() }
        .confirmationDialog("停止全部工作者？", isPresented: $confirmStop) {
            Button("全部停止", role: .destructive) { stopAll() }
        } message: { Text("它们已经做的改动会留在各自的工作区。") }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Button { folded.toggle() } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "point.3.connected.trianglepath.dotted").foregroundStyle(PelorusTheme.accentText)
                        Text("工作者").fontWeight(.semibold)
                        Text(verbatim: active > 0 ? String(localized: "\(active) 个未完成，共 \(workers.count) 个") : String(localized: "共 \(workers.count) 个"))
                            .foregroundStyle(PelorusTheme.subtle)
                        Image(systemName: folded ? "chevron.right" : "chevron.down").font(.caption2).foregroundStyle(PelorusTheme.subtle)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel(folded ? Text("展开工作者") : Text("收起工作者"))
                Spacer()
                let closed = workers.filter(\.closed).count
                if closed > 0, !folded {
                    Button { showClosed.toggle() } label: {
                        Text(verbatim: showClosed ? String(localized: "隐藏已关闭") : String(localized: "已关闭 \(closed) 个")).foregroundStyle(PelorusTheme.subtle)
                    }.buttonStyle(.plain)
                }
                if active > 0 { Button("全部停止") { confirmStop = true }.buttonStyle(.plain).foregroundStyle(PelorusTheme.danger) }
            }.font(.callout).padding(.horizontal, 14).padding(.vertical, 9)
            if !folded, !shown.isEmpty {
                FineRule()
                if shown.count > 4 { ScrollView { rows }.frame(height: 216) } else { rows }
            }
        }
        .background(PelorusTheme.surface, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(PelorusTheme.border))
    }

    private var rows: some View {
        VStack(spacing: 0) {
            ForEach(shown) { worker in
                if worker.id != shown.first?.id { FineRule().padding(.leading, 44) }
                WorkerRow(worker: worker) {
                    OrchestrationCenter.shared.open(worker.session, provider: worker.provider, in: worker.worktreeId, workbench: workbench)
                }
            }
        }
    }

    private func stopAll() {
        guard let database = CoreBridge.shared.database else { return }
        do { try Orchestration(store: database).stopWorkers(of: session) } catch { workbench.lastError = error.localizedDescription }
    }

    private func watch() async {
        guard let database = CoreBridge.shared.database else { return }
        let session = session
        while !Task.isCancelled {
            let (list, parent) = await Task.detached(priority: .utility) {
                let team = Orchestration(store: database)
                let list = (try? team.workers(of: session)) ?? []
                guard let me = try? team.worker(session: session),
                      let row = try? database.db.query("SELECT provider,worktree_id,title FROM agent_sessions WHERE id=?", [.text(me.parent.uuidString)]).first,
                      let provider = row.string("provider").flatMap(NativeAgent.init(rawValue:)), let tree = row.string("worktree_id")
                else { return (list, nil as (UUID, NativeAgent, String, String)?) }
                return (list, (me.parent, provider, tree, row.string("title") ?? provider.name))
            }.value
            if list != workers { workers = list }
            if parent?.0 != origin?.id || parent?.2 != origin?.tree { origin = parent.map { (id: $0.0, provider: $0.1, tree: $0.2, title: $0.3) } }
            try? await Task.sleep(for: .seconds(list.contains(where: \.state.active) ? 1 : 2))
        }
    }
}

private struct WorkerRow: View {
    let worker: Orchestration.Worker
    let open: () -> Void
    @State private var hovered = false

    private var note: String? {
        let text = worker.question ?? (worker.state.active || worker.state == .handedOff ? "" : worker.result)
        let line = text.split(whereSeparator: \.isNewline).first.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "#*- ")) } ?? ""
        return line.isEmpty ? nil : line
    }

    var body: some View {
        Button(action: open) {
            HStack(alignment: .top, spacing: 10) {
                ProviderMark(name: worker.provider.name, size: 18).padding(.top, 1)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 7) {
                        Text(verbatim: worker.title).font(.callout.weight(.medium)).lineLimit(1)
                        if worker.ownWorkspace {
                            Image(systemName: "arrow.triangle.branch").font(.caption2).foregroundStyle(PelorusTheme.subtle).help(Text("独立工作区"))
                                .accessibilityLabel(Text("独立工作区"))
                        }
                    }
                    if let note { Text(verbatim: note).font(.caption).foregroundStyle(PelorusTheme.subtle).lineLimit(1) }
                    if let approval = worker.approvals.last {
                        Text("协调者的批准：\(approval)").font(.caption).foregroundStyle(PelorusTheme.amber).lineLimit(1)
                            .help(Text(verbatim: worker.approvals.joined(separator: "\n")))
                    }
                }
                Spacer(minLength: 8)
                if worker.state == .running { ProgressView().controlSize(.mini) }
                Text(verbatim: worker.state.title).font(.caption.weight(.medium)).foregroundStyle(worker.state.color).fixedSize()
                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(PelorusTheme.tertiary).padding(.top, 3)
            }
            .opacity(worker.closed ? 0.62 : 1)
            .padding(.horizontal, 14).padding(.vertical, 9)
            .background(hovered ? PelorusTheme.ink.opacity(0.04) : .clear).contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(worker.worktreeId == nil).onHover { hovered = $0 }
        .help(Text("打开这个工作者的对话"))
    }
}

/// A turn that Orkyn started because workers had news. Not the user's words, so it does not look like them.
struct WorkerNews: View {
    struct Item: Identifiable { let id: Int; let title, agent, news, body: String }
    let text: String

    static func items(_ text: String) -> [Item] {
        guard let regex = try? NSRegularExpression(pattern: #"<worker id="[^"]*" title="([^"]*)" agent="([^"]*)" news="([^"]*)">\n(.*?)\n</worker>"#, options: .dotMatchesLineSeparators) else { return [] }
        let source = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: source.length)).enumerated().map { n, match in
            let part = (1...4).map { source.substring(with: match.range(at: $0)) }
            return Item(id: n, title: part[0], agent: part[1], news: part[2], body: part[3])
        }
    }

    /// What the user typed or the coordinator wrote, without the rules Orkyn adds for the worker.
    static func task(_ text: String) -> String {
        guard let rules = text.range(of: "\n\n---\nYou are a worker in Orkyn.") else { return text }
        return String(text[..<rules.lowerBound])
    }

    private func label(_ news: String) -> String {
        switch news {
        case "question": return String(localized: "有问题要问")
        case "failed": return String(localized: "没有完成")
        case "stopped": return String(localized: "已停止")
        case "permission": return String(localized: "请求权限")
        default: return String(localized: "已完成")
        }
    }

    var body: some View {
        let items = Self.items(text)
        VStack(alignment: .leading, spacing: 8) {
            if items.isEmpty {
                let words = text.replacingOccurrences(of: Orchestration.mark, with: "").replacingOccurrences(of: "</orkyn-workers>", with: "")
                    .replacingOccurrences(of: "Message from your coordinator:", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
                Label("协调者的消息", systemImage: "arrow.turn.left.up").font(.callout.weight(.semibold)).foregroundStyle(PelorusTheme.subtle)
                Text(verbatim: words.components(separatedBy: "\n\nContinue, then call report_result").first ?? words).textSelection(.enabled)
            }
            ForEach(items) { item in
                DisclosureGroup {
                    MarkdownText(text: item.body).font(.system(size: 13)).padding(.top, 6).frame(maxWidth: .infinity, alignment: .leading)
                } label: {
                    HStack(spacing: 8) {
                        ProviderMark(name: item.agent, size: 16)
                        Text(verbatim: item.title).fontWeight(.medium).lineLimit(1)
                        Text(verbatim: label(item.news)).foregroundStyle(PelorusTheme.subtle).fixedSize()
                    }.font(.callout)
                }
            }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(PelorusTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: 12))
    }
}

// MARK: - Settings

struct OrchestrationSettingsPage: View {
    @EnvironmentObject private var app: AppState
    @ObservedObject private var center = OrchestrationCenter.shared
    @ObservedObject private var tools = AgentToolHost.shared
    @State private var settings = Orchestration.Settings()
    @State private var coverage: [NativeAgent: AgentCoverage] = [:]
    @State private var issue: String?

    private var usable: Bool { coverage.contains { $0.value != .missing && $0.value != .toolsOff && !settings.excluded.contains($0.key) } }

    var body: some View {
        PreferenceList {
            SettingsPanel {
                HStack(spacing: 10) {
                    Text("编排工具").font(TypeScale.section)
                    if !tools.enabled { StatusBadge(text: String(localized: "Orkyn 工具已关闭"), color: PelorusTheme.amber) }
                    else if !settings.enabled { StatusBadge(text: String(localized: "已关闭"), color: PelorusTheme.subtle) }
                    else if usable { StatusBadge(text: String(localized: "就绪"), color: PelorusTheme.live) }
                    else { StatusBadge(text: String(localized: "没有可用的智能体"), color: PelorusTheme.amber) }
                    Spacer()
                    Button { check() } label: { Label("重新检查", systemImage: "arrow.clockwise") }
                }
                PreferenceSwitch("让智能体互相派工", detail: "对话里的智能体可以把任务交给其他智能体，并收回结果。不用安装技能，下一条消息起生效。每个工作者都会使用你的额度。",
                                 isOn: bind(\.enabled))
                if !tools.enabled {
                    HStack {
                        Text("编排通过 Orkyn 工具工作，需要先打开它。").font(.callout).foregroundStyle(PelorusTheme.amber)
                        Spacer()
                        Button("打开 Orkyn 工具") { tools.enabled = true; check() }
                    }
                }
            }
            PreferenceGroup("智能体", "person.2") {
                ForEach(NativeAgent.allCases, id: \.self) { agent in
                    let state = coverage[agent] ?? .missing
                    Toggle(isOn: Binding(get: { !settings.excluded.contains(agent) }, set: { on in
                        settings.excluded.removeAll { $0 == agent }
                        if !on { settings.excluded.append(agent) }
                        save()
                    })) {
                        HStack(spacing: 10) {
                            ProviderMark(name: agent.name)
                            Text(verbatim: agent.name).font(.body.weight(.medium))
                            Text(verbatim: state.title).font(.callout).foregroundStyle(state.color)
                            Spacer(minLength: 0)
                        }
                    }.disabled(state == .missing)
                }
                Text("状态来自这台 Mac 上的实际连接记录。关闭某个智能体后，其他智能体不能再把任务派给它。")
                    .font(.caption).foregroundStyle(PelorusTheme.subtle).fixedSize(horizontal: false, vertical: true)
            }.disabled(!settings.enabled)
            PreferenceGroup("限制", "slider.horizontal.3") {
                number("嵌套深度", "最多可以有几层工作者。设为 1 时，工作者不能再派工。", \.depth, Orchestration.Settings.depths)
                FineRule()
                number("未完成的工作者上限", "按整个任务计算，包括工作者派出的工作者。同时运行几个，由“通用”里的并行数量决定。", \.workers, Orchestration.Settings.counts)
                Text("同一个任务一天最多派出 \(Orchestration.Settings.daily) 个智能体。停止协调者时，它派出的工作者会一起停止。")
                    .font(.caption).foregroundStyle(PelorusTheme.subtle).fixedSize(horizontal: false, vertical: true)
            }.disabled(!settings.enabled)
            PreferenceGroup("工作者", "gearshape.2") {
                PreferenceSwitch("自动关闭已完成的工作者", detail: "完成 2 分钟后收起，并移除没有留下改动的独立工作区。有未提交或未合并的改动时，工作区会保留。你正在打开的对话不会关闭。",
                                 isOn: bind(\.autoClose))
                FineRule()
                PreferenceSwitch("允许协调者批准工作者的权限提示", detail: "协调者可以代你允许或拒绝，并写明原因。你仍会看到提示，以最先给出的回答为准。查看屏幕、操作程序和执行前确认始终由你决定。",
                                 isOn: bind(\.coordinatorApproves))
            }.disabled(!settings.enabled)
            PreferenceGroup("如何使用", "text.bubble") {
                Text("在对话里直接说就行。点一下可以复制。").font(.callout).foregroundStyle(PelorusTheme.subtle)
                example("移交任务", "arrow.left.arrow.right", String(localized: "把当前任务移交给 Kimi，让它接着做完。"))
                example("移交到新工作区", "arrow.triangle.branch", String(localized: "把这个任务移交给 Claude，在新的工作区里继续。"))
                example("按顺序派工", "list.number", String(localized: "先让一个工作者设计接口，完成后再让另一个工作者按它的结果写测试。"))
                example("并行派工", "square.split.2x1", String(localized: "派两个工作者同时修这两个问题，各用独立工作区，做完后你来汇总。"))
            }
            if let issue { Text(verbatim: issue).foregroundStyle(PelorusTheme.danger).textSelection(.enabled) }
        }
        .onAppear {
            do { if let db = CoreBridge.shared.database { settings = try Orchestration(store: db).settings() } } catch { issue = error.localizedDescription }
            check()
        }
        .onChange(of: tools.enabled) { check() }
    }

    private func check() { coverage = Dictionary(uniqueKeysWithValues: NativeAgent.allCases.map { ($0, AgentCoverage.of($0)) }) }

    private func bind(_ path: WritableKeyPath<Orchestration.Settings, Bool>) -> Binding<Bool> {
        Binding(get: { settings[keyPath: path] }, set: { settings[keyPath: path] = $0; save() })
    }

    private func save() {
        guard let db = CoreBridge.shared.database else { return }
        do { try Orchestration(store: db).save(settings); issue = nil } catch { issue = error.localizedDescription }
    }

    private func number(_ title: LocalizedStringKey, _ detail: LocalizedStringKey, _ path: WritableKeyPath<Orchestration.Settings, Int>, _ range: ClosedRange<Int>) -> some View {
        Stepper(value: Binding(get: { settings[keyPath: path] }, set: { settings[keyPath: path] = $0; save() }), in: range) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(title).font(.body.weight(.medium))
                    Text(detail).font(.callout).foregroundStyle(PelorusTheme.subtle).lineSpacing(2)
                }.fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                Text(verbatim: "\(settings[keyPath: path])").font(.body.weight(.semibold)).monospacedDigit()
            }
        }
    }

    private func example(_ title: LocalizedStringKey, _ icon: String, _ words: String) -> some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(words, forType: .string)
            ToastCenter.shared.show("已复制")
        } label: {
            HStack(spacing: 12) {
                Image(systemName: icon).foregroundStyle(PelorusTheme.accentText).frame(width: 20)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.body.weight(.medium))
                    Text(verbatim: words).font(.callout).foregroundStyle(PelorusTheme.subtle).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Image(systemName: "doc.on.doc").font(.caption).foregroundStyle(PelorusTheme.tertiary)
            }.contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}
