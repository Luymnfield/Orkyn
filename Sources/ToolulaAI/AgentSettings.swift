import SwiftUI
import ToolulaCore

/// How new coding conversations open.
enum AgentPreferences {
    enum Mode: String, CaseIterable { case chat, terminal }
    private static var store: UserDefaults { .standard }

    static var mode: Mode {
        get { store.string(forKey: "agentOpenMode").flatMap(Mode.init) ?? .chat }
        set { store.set(newValue.rawValue, forKey: "agentOpenMode") }
    }
    /// Nil follows the choice for all agents.
    static func own(_ agent: NativeAgent) -> Mode? { store.string(forKey: "agentOpenMode." + agent.rawValue).flatMap(Mode.init) }
    static func setOwn(_ mode: Mode?, for agent: NativeAgent) { store.set(mode?.rawValue, forKey: "agentOpenMode." + agent.rawValue) }
    static func mode(for agent: NativeAgent) -> Mode { own(agent) ?? mode }

    static var standard: NativeAgent {
        get { store.string(forKey: "defaultAgent").flatMap(NativeAgent.init(rawValue:)) ?? .claude }
        set { store.set(newValue.rawValue, forKey: "defaultAgent") }
    }
    /// The order in every list for a new conversation.
    static var ordered: [NativeAgent] { [standard] + NativeAgent.allCases.filter { $0 != standard } }

    /// Menus ask often, and looking for every CLI reads the disk.
    @MainActor private static var found: (at: Date, agents: Set<NativeAgent>)?
    @MainActor private static var installed: Set<NativeAgent> {
        if let found, Date().timeIntervalSince(found.at) < 5 { return found.agents }
        let agents = Set(NativeAgent.allCases.filter { $0.executable != nil })
        found = (Date(), agents)
        return agents
    }
    @MainActor static func recheck() { found = nil }
    /// What menus list: the installed agents. Without any, all of them, so that the user sees what there is.
    @MainActor static var offered: [NativeAgent] { installed.isEmpty ? ordered : ordered.filter(installed.contains) }
    /// Some agents are not installed.
    @MainActor static var more: Bool { installed.count < NativeAgent.allCases.count }

    /// What starts the CLI's own interface without a conversation.
    static func arguments(_ agent: NativeAgent) -> [String] { agent == .deepseek ? ["tui"] : [] }
}

extension WorkbenchState {
    /// The CLI signs in by itself, in a terminal the user can see.
    func signIn(_ provider: NativeAgent, inLeaf leaf: UUID? = nil) {
        guard let arguments = provider.signIn, let executable = provider.executable, let tree = selectedWorktree else { return }
        do {
            let session = try TerminalManager.shared.createSession(worktreeId: tree.id, workDir: tree.path, title: provider.name,
                                                                   shell: executable, arguments: arguments, extraEnv: AgentProcess.environment)
            showFleetBoard = false
            showBotsBoard = false
            terminals = TerminalManager.shared.list(worktreeId: tree.id)
            openTab(WorkspaceTab(title: provider.name, kind: .terminal(handle: session.handle)), inLeaf: leaf)
        } catch { lastError = error.localizedDescription }
    }

    /// Opens a new conversation the way the user prefers for this agent.
    func startAgent(_ provider: NativeAgent, inLeaf leaf: UUID? = nil) {
        guard AgentPreferences.mode(for: provider) == .terminal, let executable = provider.executable, let tree = selectedWorktree,
              let database = CoreBridge.shared.database else { return openAgent(provider, inLeaf: leaf) }
        do {
            var environment = AgentProcess.environment
            if provider == .claude { environment.merge(try ClaudeAccounts(database).terminalEnvironment()) { _, new in new } }
            let session = try TerminalManager.shared.createSession(worktreeId: tree.id, workDir: tree.path, title: provider.name,
                                                                   shell: executable, arguments: AgentPreferences.arguments(provider), extraEnv: environment)
            showFleetBoard = false
            showBotsBoard = false
            terminals = TerminalManager.shared.list(worktreeId: tree.id)
            openTab(WorkspaceTab(title: provider.name, kind: .terminal(handle: session.handle)), inLeaf: leaf)
        } catch { lastError = error.localizedDescription }
    }
}

struct AgentSettingsPage: View {
    @EnvironmentObject private var app: AppState
    @ObservedObject private var models = AgentModels.shared
    @State private var mode = AgentPreferences.mode
    @State private var own: [NativeAgent: AgentPreferences.Mode] = [:]
    @State private var standard = AgentPreferences.standard
    @State private var installed: [NativeAgent: String] = [:]
    @State private var perAgent = false
    @State private var alerts = AgentAlerts.enabled
    @State private var awake = true
    @State private var issue: String?

    var body: some View {
        PreferenceList {
            PreferenceGroup("打开方式", "macwindow") {
                Text("在这台 Mac 上新建编程会话时用哪种界面。对话收到第一条回复后，也可以随时在两者之间切换。")
                    .font(.callout).foregroundStyle(PelorusTheme.subtle).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 14) {
                    tile(.chat, "聊天", "富文本消息、审批和工作者")
                    tile(.terminal, "终端", "智能体自己的命令行界面")
                }
                DisclosureGroup("按智能体选择", isExpanded: $perAgent) {
                    VStack(spacing: 10) {
                        ForEach(NativeAgent.allCases, id: \.self) { agent in
                            HStack(spacing: 10) {
                                ProviderMark(name: agent.name)
                                Text(verbatim: agent.name)
                                Spacer()
                                Picker(selection: Binding(get: { own[agent] }, set: { own[agent] = $0; AgentPreferences.setOwn($0, for: agent) })) {
                                    Text("跟随上面的选择").tag(AgentPreferences.Mode?.none)
                                    Text("聊天").tag(AgentPreferences.Mode?.some(.chat))
                                    Text("终端").tag(AgentPreferences.Mode?.some(.terminal))
                                } label: { Text(verbatim: agent.name) }.labelsHidden().fixedSize()
                            }
                        }
                    }.padding(.top, 10)
                }
                Text("终端里的会话由命令行自己管理，不能派工，退出 Orkyn 时会结束。")
                    .font(.caption).foregroundStyle(PelorusTheme.subtle).fixedSize(horizontal: false, vertical: true)
            }
            PreferenceGroup("新会话", "plus.bubble") {
                HStack {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("默认智能体").font(.body.weight(.medium))
                        Text("新建编程会话时排在最前面。").font(.callout).foregroundStyle(PelorusTheme.subtle)
                    }
                    Spacer()
                    Picker("默认智能体", selection: Binding(get: { standard }, set: { standard = $0; AgentPreferences.standard = $0 })) {
                        ForEach(NativeAgent.allCases, id: \.self) { Text(verbatim: $0.name).tag($0) }
                    }.labelsHidden().fixedSize()
                }
            }
            PreferenceGroup("任务运行时", "bell") {
                PreferenceSwitch("完成、失败或需要你时发通知", detail: "只在你没有看着那个对话时发送。点通知可以打开它。",
                                 isOn: Binding(get: { alerts }, set: {
                                     alerts = $0
                                     AgentAlerts.enabled = $0
                                     if $0 { Notifier.requestPermission() }
                                 }))
                FineRule()
                PreferenceSwitch("防止电脑睡眠", detail: "智能体和 Bot 工作时，电脑不会自动睡眠，屏幕仍会关闭。对话等你批准时不会阻止睡眠。合上笔记本的盖子仍会睡眠。",
                                 isOn: Binding(get: { awake }, set: { on in
                                     guard let db = CoreBridge.shared.database else { return }
                                     do { try db.setKeepsAwake(on); awake = on; issue = nil } catch { issue = error.localizedDescription }
                                 }))
                if let issue { Text(verbatim: issue).foregroundStyle(PelorusTheme.danger).textSelection(.enabled) }
            }
            PreferenceGroup("已安装的智能体", "shippingbox") {
                ForEach(NativeAgent.allCases, id: \.self) { agent in
                    HStack(spacing: 10) {
                        ProviderMark(name: agent.name)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: agent.name).font(.body.weight(.medium))
                            if let path = installed[agent] {
                                Text(verbatim: path).font(.caption.monospaced()).foregroundStyle(PelorusTheme.subtle).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                            }
                        }
                        Spacer()
                        let count = models.list(agent).count
                        if installed[agent] != nil, count > 0 { Text("\(count) 个模型").font(.callout).foregroundStyle(PelorusTheme.subtle) }
                        if installed[agent] == nil {
                            Link("安装说明", destination: agent.website).font(.callout)
                        } else {
                            if agent.signIn != nil { Button("登录…") { WorkbenchState.shared.signIn(agent) } }
                            StatusBadge(text: String(localized: "已安装"), color: PelorusTheme.live)
                        }
                    }
                }
                HStack {
                    Button { check() } label: { Label("重新检查", systemImage: "arrow.clockwise") }
                    Spacer()
                    Button("管理账号") { app.settingsPage = .claude }
                    Button("编排设置") { app.settingsPage = .orchestration }
                }
            }
        }
        .onAppear(perform: check)
    }

    private func check() {
        AgentPreferences.recheck()
        if let db = CoreBridge.shared.database { awake = (try? db.keepsAwake()) ?? true }
        installed = Dictionary(uniqueKeysWithValues: NativeAgent.allCases.compactMap { agent in agent.executable.map { (agent, $0) } })
        own = Dictionary(uniqueKeysWithValues: NativeAgent.allCases.compactMap { agent in AgentPreferences.own(agent).map { (agent, $0) } })
    }

    private func tile(_ value: AgentPreferences.Mode, _ title: LocalizedStringKey, _ detail: LocalizedStringKey) -> some View {
        let selected = mode == value
        return Button { mode = value; AgentPreferences.mode = value } label: {
            VStack(alignment: .leading, spacing: 12) {
                Group { if value == .chat { chatPreview } else { terminalPreview } }
                    .frame(maxWidth: .infinity).frame(height: 128).clipShape(RoundedRectangle(cornerRadius: 9))
                    .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(PelorusTheme.border)).accessibilityHidden(true)
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle").foregroundStyle(selected ? PelorusTheme.accent : PelorusTheme.tertiary)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(title).font(.body.weight(.semibold))
                        Text(detail).font(.callout).foregroundStyle(PelorusTheme.subtle)
                    }
                }
            }
            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(selected ? PelorusTheme.accent : PelorusTheme.border, lineWidth: selected ? 2 : 1))
            .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var chatPreview: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("登录是怎么工作的？").font(.caption).padding(.horizontal, 9).padding(.vertical, 5)
                .background(PelorusTheme.userBubble, in: RoundedRectangle(cornerRadius: 9)).frame(maxWidth: .infinity, alignment: .trailing)
            HStack(spacing: 6) { ProviderMark(name: "Claude Code", size: 12); Text(verbatim: "Claude Code").font(.caption.weight(.semibold)) }
            Capsule().fill(PelorusTheme.ink.opacity(0.16)).frame(height: 5)
            Capsule().fill(PelorusTheme.ink.opacity(0.16)).frame(width: 120, height: 5)
            Spacer(minLength: 0)
            RoundedRectangle(cornerRadius: 7).strokeBorder(PelorusTheme.borderStrong).frame(height: 22)
        }.padding(11).background(PelorusTheme.canvas)
    }

    private var terminalPreview: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(verbatim: "Claude Code").fontWeight(.bold)
            Text(verbatim: "~/projects/app").foregroundStyle(.white.opacity(0.55))
            Text(verbatim: "● Read(auth.ts)").foregroundStyle(Color(red: 0.55, green: 0.82, blue: 0.6)).padding(.top, 5)
            Text(verbatim: "  ⎿ 84 lines").foregroundStyle(.white.opacity(0.55))
            Spacer(minLength: 0)
            Text(verbatim: "❯ ▌")
        }.font(.system(size: 10.5, design: .monospaced)).foregroundStyle(.white.opacity(0.92))
            .padding(11).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).background(Color(white: 0.11))
    }
}
