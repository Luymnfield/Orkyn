import SwiftUI
import ToolulaCore

/// Keeps the agents on this Mac up to date, or says in one line that something newer exists.
@MainActor
final class AgentUpdates: ObservableObject {
    static let shared = AgentUpdates()
    enum Step: Equatable { case updating, installing, waiting, failed(String), done }

    @Published private(set) var versions: [NativeAgent: AgentVersion] = [:]
    @Published private(set) var steps: [NativeAgent: Step] = [:]
    @Published private(set) var paths: [NativeAgent: String] = [:]
    @Published private(set) var installable: Set<NativeAgent> = []
    @Published private(set) var checking = false
    @Published private(set) var checked: Date?
    @Published var automatic = UserDefaults.standard.bool(forKey: "updatesAgents") {
        didSet {
            UserDefaults.standard.set(automatic, forKey: "updatesAgents")
            if automatic { updateAll() }
        }
    }
    private let updater = AgentUpdater()
    private var loop: Task<Void, Never>?
    private var active: Set<NativeAgent> = []

    var outdated: [NativeAgent] { AgentPreferences.ordered.filter { versions[$0]?.latest != nil } }
    /// Those that still need a click.
    var open: [NativeAgent] { outdated.filter { steps[$0] == nil } }
    var working: [NativeAgent] { steps.filter { $0.value == .updating || $0.value == .waiting }.map(\.key) }
    var failed: [NativeAgent] { outdated.filter { if case .failed = steps[$0] { true } else { false } } }
    /// What the card shows: whatever is new, and what became of it.
    var listed: [NativeAgent] { AgentPreferences.ordered.filter { paths[$0] != nil && (versions[$0]?.latest != nil || steps[$0] != nil) } }

    /// Once a day, and every minute while an update waits for an agent to finish.
    func start() {
        #if !TOOLULA_SELFTEST
        guard loop == nil, ProcessInfo.processInfo.environment["TOOLULA_TEST_HOME"] == nil else { return }
        loop = Task {
            try? await Task.sleep(for: .seconds(20))
            while !Task.isCancelled {
                if Date().timeIntervalSince(checked ?? .distantPast) > 86_400 {
                    // A new day, a new try.
                    steps = steps.filter { $0.value == .waiting || $0.value == .updating || $0.value == .installing }
                    await look()
                }
                if automatic { updateAll() }
                for agent in steps.filter({ $0.value == .waiting }).keys { update(agent) }
                try? await Task.sleep(for: .seconds(60))
            }
        }
        #endif
    }

    func check() { Task { await look() } }

    func look() async {
        guard !checking else { return }
        checking = true
        AgentPreferences.recheck()
        let updater = updater
        let (paths, installable) = await Task.detached {
            (Dictionary(uniqueKeysWithValues: NativeAgent.allCases.compactMap { agent in agent.executable.map { (agent, $0) } }),
             Set(NativeAgent.allCases.filter { updater.canInstall($0) }))
        }.value
        self.paths = paths
        self.installable = installable
        versions = await Task.detached { updater.versions(paths) }.value
        checked = Date()
        checking = false
    }

    func updateAll() { for agent in open { update(agent) } }

    /// Waits while the agent works, here or in another program, unless the user says otherwise.
    func update(_ agent: NativeAgent, now: Bool = false) {
        guard let path = paths[agent], steps[agent] != .updating, steps[agent] != .installing else { return }
        let updater = updater, latest = versions[agent]?.latest
        steps[agent] = steps[agent] == .waiting && !now ? .waiting : .updating
        Task {
            if !now, await Task.detached(operation: { updater.inUse(agent, executable: path) }).value { steps[agent] = .waiting; return }
            // A click and the clock may arrive together.
            guard active.insert(agent).inserted else { return }
            defer { active.remove(agent) }
            steps[agent] = .updating
            await finish(agent) { _ = try updater.update(agent, executable: path, to: latest) }
        }
    }

    func install(_ agent: NativeAgent) {
        guard steps[agent] != .installing else { return }
        let updater = updater
        steps[agent] = .installing
        Task { await finish(agent) { try updater.install(agent) } }
    }

    private func finish(_ agent: NativeAgent, _ work: @escaping @Sendable () throws -> Void) async {
        let failure: String? = await Task.detached { do { try work(); return nil } catch { return error.localizedDescription } }.value
        while checking { try? await Task.sleep(for: .milliseconds(200)) }
        await look()
        steps[agent] = failure.map(Step.failed) ?? .done
    }

    #if TOOLULA_SELFTEST
    func show(_ paths: [NativeAgent: String], _ versions: [NativeAgent: AgentVersion], _ steps: [NativeAgent: Step]) {
        self.paths = paths; self.versions = versions; self.steps = steps
        installable = [.gemini, .opencode, .copilot]
        checked = Date()
        checking = false
    }
    #endif
}

/// Every agent with one clear next step.
struct AgentInstallations: View {
    @EnvironmentObject private var app: AppState
    @ObservedObject private var updates = AgentUpdates.shared
    @ObservedObject private var models = AgentModels.shared
    @State private var more = false

    var body: some View {
        let here = AgentPreferences.ordered.filter { updates.paths[$0] != nil }, missing = AgentPreferences.ordered.filter { updates.paths[$0] == nil }
        PreferenceGroup("你的智能体", "shippingbox") {
            HStack(spacing: 10) {
                Group {
                    if updates.checking { ProgressView().controlSize(.small); Text("正在检查新版本…") }
                    else if updates.checked == nil { Text("还没有检查新版本。") }
                    else if here.isEmpty { Text("先装一个。推荐 Claude Code 或 Codex。") }
                    else if !updates.outdated.isEmpty { Text("\(String(updates.outdated.count)) 个有新版本。") }
                    else if updates.versions.values.contains(where: { !$0.known }) { Text("没能检查新版本。请检查网络后再试。") }
                    else { Image(systemName: "checkmark.circle.fill").foregroundStyle(PelorusTheme.live); Text("都是最新的。") }
                }.foregroundStyle(PelorusTheme.subtle)
                Spacer()
                if updates.open.count > 1 { Button("全部更新") { updates.updateAll() }.buttonStyle(.pelorusPrimary) }
                Button { updates.check() } label: { Image(systemName: "arrow.clockwise") }.disabled(updates.checking)
                    .help(Text("重新检查")).accessibilityLabel(Text("重新检查"))
            }
            ForEach(here, id: \.self) { agent in
                FineRule()
                installed(agent)
            }
            if !missing.isEmpty, updates.checked != nil {
                FineRule()
                DisclosureGroup("添加智能体（\(String(missing.count))）", isExpanded: Binding(get: { more || here.isEmpty }, set: { more = $0 })) {
                    VStack(spacing: 14) { ForEach(missing, id: \.self) { absent($0) } }.padding(.top, 12)
                }
            }
            FineRule()
            PreferenceSwitch("自动更新智能体", detail: "每天检查一次，等智能体没有在使用时再更新。用 npm 安装的，如果新版本打不开，会恢复原来的版本。", isOn: $updates.automatic)
        }
        .onAppear { if updates.checked.map({ Date().timeIntervalSince($0) > 600 }) ?? true { updates.check() } }
    }

    private func installed(_ agent: NativeAgent) -> some View {
        let version = updates.versions[agent], step = updates.steps[agent]
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                ProviderMark(name: agent.name)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: agent.name).font(.body.weight(.medium))
                    HStack(spacing: 0) {
                        if let current = version?.current { Text("版本 \(current)") }
                        let count = models.list(agent).count
                        if count > 0 { Text(verbatim: version?.current == nil ? "" : " · ") + Text("\(count) 个模型") }
                    }.font(.callout).foregroundStyle(PelorusTheme.subtle)
                    plan(agent)
                }.help(Text(verbatim: updates.paths[agent] ?? ""))
                Spacer()
                action(agent, version, step)
            }
            if case .failed(let why) = step {
                HStack(alignment: .firstTextBaseline) {
                    Text(verbatim: why).font(.callout).foregroundStyle(PelorusTheme.danger).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Link("安装说明", destination: agent.website).font(.callout)
                }
            } else if step == .waiting {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text("它正在使用中。用完后会自动更新，你不用等。").font(.callout).foregroundStyle(PelorusTheme.subtle).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("现在就更新") { updates.update(agent, now: true) }.help(Text("正在进行的任务可能会中断。"))
                }
            }
        }
    }

    @ViewBuilder private func action(_ agent: NativeAgent, _ version: AgentVersion?, _ step: AgentUpdates.Step?) -> some View {
        switch step {
        case .updating: working("正在更新…")
        case .installing: working("正在安装…")
        case .waiting: Label("等它用完", systemImage: "clock").font(.callout).foregroundStyle(PelorusTheme.subtle)
        case .failed: Button("重试") { updates.update(agent) }
        default:
            if agent.signIn != nil { Button("登录…") { WorkbenchState.shared.signIn(agent) } }
            if let latest = version?.latest {
                if updates.open.count > 1 { Button("更新到 \(latest)") { updates.update(agent) } }
                else { Button("更新到 \(latest)") { updates.update(agent) }.buttonStyle(.pelorusPrimary) }
            } else {
                switch version?.install {
                case .npm where version?.known == true, .brew where version?.known == true: StatusBadge(text: String(localized: "最新"), color: PelorusTheme.live)
                case .own: Button("检查更新") { updates.update(agent) }.help(Text("它会自己查找并安装新版本。"))
                case .app(let name): Text("随 \(name) 一起更新").font(.callout).foregroundStyle(PelorusTheme.subtle)
                default: StatusBadge(text: String(localized: "已安装"), color: PelorusTheme.live)
                }
            }
        }
    }

    /// The free Muse app and this one share an account, but not the plan.
    @ViewBuilder private func plan(_ agent: NativeAgent) -> some View {
        if agent == .muse { Text("需要 Meta 的付费套餐或按量付费。Muse 应用的免费额度不能用在这里。").font(.caption).foregroundStyle(PelorusTheme.subtle).fixedSize(horizontal: false, vertical: true) }
    }

    private func absent(_ agent: NativeAgent) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                ProviderMark(name: agent.name)
                VStack(alignment: .leading, spacing: 2) { Text(verbatim: agent.name); plan(agent) }
                Spacer()
                if updates.steps[agent] == .installing { working("正在安装…") }
                else {
                    Link("安装说明", destination: agent.website).font(.callout)
                    if updates.installable.contains(agent) { Button("安装") { updates.install(agent) } }
                }
            }
            if case .failed(let why) = updates.steps[agent] {
                Text(verbatim: why).font(.callout).foregroundStyle(PelorusTheme.danger).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func working(_ words: LocalizedStringKey) -> some View {
        HStack(spacing: 7) { ProgressView().controlSize(.small); Text(words) }.font(.callout).foregroundStyle(PelorusTheme.subtle)
    }
}

/// In the status bar, only when a click would help. The card opens in place, so nobody has to leave their work.
struct AgentUpdateNotice: View {
    @ObservedObject private var updates = AgentUpdates.shared
    @State private var showing = false

    var body: some View {
        let open = updates.open, failed = updates.failed, working = updates.working
        if showing || !updates.automatic && !(open.isEmpty && failed.isEmpty && working.isEmpty) {
            Button { showing.toggle() } label: {
                Label {
                    if let first = open.first { open.count == 1 ? Text("\(first.name) 有新版本") : Text("\(String(open.count)) 个智能体有新版本") }
                    else if !working.isEmpty { Text("正在更新…") }
                    else if !failed.isEmpty { Text("更新没有成功") }
                    else { Text("已更新") }
                } icon: { Image(systemName: "arrow.down.circle") }
                    .foregroundStyle(open.isEmpty && !failed.isEmpty && working.isEmpty ? PelorusTheme.amber : PelorusTheme.accentText)
            }
            .buttonStyle(.plain).focusEffectDisabled().help(Text("查看并更新智能体"))
            .popover(isPresented: $showing, arrowEdge: .top) { AgentUpdateCard { showing = false } }
        }
    }
}

/// Old version, new version and one button for each agent.
struct AgentUpdateCard: View {
    @EnvironmentObject private var app: AppState
    @ObservedObject private var updates = AgentUpdates.shared
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("智能体更新").font(TypeScale.section)
                Spacer()
                Button(action: close) { Image(systemName: "xmark").frame(width: 22, height: 22).contentShape(Rectangle()) }
                    .buttonStyle(.plain).foregroundStyle(PelorusTheme.subtle).keyboardShortcut(.cancelAction).accessibilityLabel(Text("关闭"))
            }
            ForEach(updates.listed, id: \.self) { agent in
                FineRule()
                row(agent)
            }
            FineRule()
            HStack {
                Button("智能体设置") { close(); app.openSettings(.agents) }.buttonStyle(.plain).foregroundStyle(PelorusTheme.subtle)
                Spacer()
                if updates.open.count > 1 { Button("全部更新") { updates.updateAll() }.buttonStyle(.pelorusPrimary) }
            }
        }
        .font(.callout).foregroundStyle(PelorusTheme.ink)
        .padding(16).frame(width: 340)
    }

    private func row(_ agent: NativeAgent) -> some View {
        let version = updates.versions[agent], step = updates.steps[agent]
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                ProviderMark(name: agent.name)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: agent.name).font(.body.weight(.medium))
                    Text(verbatim: [version?.current, version?.latest].compactMap { $0 }.joined(separator: " → "))
                        .font(.caption.monospacedDigit()).foregroundStyle(PelorusTheme.subtle)
                }.lineLimit(1)
                Spacer(minLength: 8)
                action(agent, step)
            }
            if case .failed(let why) = step {
                Text(verbatim: why).font(.caption).foregroundStyle(PelorusTheme.danger).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                Link("安装说明", destination: agent.website).font(.caption)
            } else if step == .waiting {
                Text("它正在使用中。用完后会自动更新，你不用等。").font(.caption).foregroundStyle(PelorusTheme.subtle).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder private func action(_ agent: NativeAgent, _ step: AgentUpdates.Step?) -> some View {
        switch step {
        case .updating, .installing: HStack(spacing: 7) { ProgressView().controlSize(.small); Text("正在更新…") }.foregroundStyle(PelorusTheme.subtle)
        case .waiting: Button("现在就更新") { updates.update(agent, now: true) }.buttonStyle(.studioSoft).help(Text("正在进行的任务可能会中断。"))
        case .failed: Button("重试") { updates.update(agent) }.buttonStyle(.studioSoft)
        case .done: Label("已更新", systemImage: "checkmark.circle.fill").foregroundStyle(PelorusTheme.live)
        case nil:
            // One prominent button at a time: with several updates it is the one for all of them.
            if updates.open.count > 1 { Button("更新") { updates.update(agent) }.buttonStyle(.studioSoft) }
            else { Button("更新") { updates.update(agent) }.buttonStyle(.pelorusPrimary) }
        }
    }
}
