import SwiftUI

/// Every settings page, shown inside the main window (⌘,).
enum SettingsPage: String, CaseIterable, Identifiable {
    case general, appearance, shortcuts, privacy
    case agents, cloud, acceleration, mcp, orchestration, computer, office
    case usage, codex, claude, gemini, relay
    case diagnostics

    var id: String { rawValue }

    enum Group: CaseIterable {
        case preferences, ai, accounts, support
        var title: LocalizedStringKey {
            switch self {
            case .preferences: return "偏好设置"
            case .ai: return "AI 能力"
            case .accounts: return "AI 账号"
            case .support: return "支持"
            }
        }
    }

    var isProvider: Bool { [.claude, .codex, .gemini].contains(self) }
    var heading: String { isProvider ? String(localized: "AI 提供商账号") : title }

    var group: Group {
        switch self {
        case .general, .appearance, .shortcuts, .privacy: return .preferences
        case .agents, .cloud, .acceleration, .mcp, .orchestration, .computer, .office: return .ai
        case .usage, .codex, .claude, .gemini, .relay: return .accounts
        case .diagnostics: return .support
        }
    }

    var title: String {
        switch self {
        case .general: return String(localized: "通用")
        case .appearance: return String(localized: "外观")
        case .shortcuts: return String(localized: "快捷键")
        case .privacy: return String(localized: "隐私与数据")
        case .cloud: return String(localized: "云端 API")
        case .acceleration: return String(localized: "本机模型加速")
        case .mcp: return String(localized: "MCP 服务器")
        case .agents: return String(localized: "智能体")
        case .orchestration: return String(localized: "编排")
        case .computer: return String(localized: "操作电脑")
        case .office: return String(localized: "邮件和日历")
        case .usage: return String(localized: "用量")
        case .codex: return "Codex"
        case .claude: return "Claude"
        case .gemini: return "Gemini"
        case .relay: return String(localized: "跨助手接力")
        case .diagnostics: return String(localized: "诊断")
        }
    }

    var summary: String {
        switch self {
        case .general: return String(localized: "语言、称呼、启动方式和助手的自动核查。")
        case .appearance: return String(localized: "浅色或深色外观，以及从插件市场安装的主题。")
        case .shortcuts: return String(localized: "更改程序内和全局的快捷键。")
        case .privacy: return String(localized: "存储位置、聚焦搜索、备份和清除数据。")
        case .cloud: return String(localized: "添加 OpenAI、Anthropic、Gemini 等 API 服务商，对话页就能直接选它们的模型。")
        case .acceleration: return String(localized: "本机模型的推测解码、快模型分流和上下文压缩。")
        case .mcp: return String(localized: "给助手接入外部工具。")
        case .agents: return String(localized: "编程会话的打开方式、默认智能体和安装状态。")
        case .orchestration: return String(localized: "让对话里的智能体把工作派给其他智能体，并收回结果。")
        case .computer: return String(localized: "让助手点击、输入和截图所需的系统权限。")
        case .office: return String(localized: "让助手和 Bot 处理你的 Gmail 和 Google 日历。")
        case .usage: return String(localized: "最近每天用了多少，用在哪个模型和项目上。")
        case .codex: return String(localized: "Codex 的独立登录、Bot 执行账号和额度用完时的处理。")
        case .claude: return String(localized: "Claude Code 和 Anthropic API 使用的账号与密钥。")
        case .gemini: return String(localized: "Gemini CLI 的多个 Google 登录。")
        case .relay: return String(localized: "一个助手的所有账号都没有额度时，交给下一个助手继续。")
        case .diagnostics: return String(localized: "导出诊断报告和查看日志。")
        }
    }

    var icon: String {
        switch self {
        case .general: return "gearshape"
        case .appearance: return "paintpalette"
        case .shortcuts: return "command"
        case .privacy: return "lock.shield"
        case .cloud: return "cloud"
        case .acceleration: return "bolt.horizontal"
        case .mcp: return "puzzlepiece.extension"
        case .agents: return "person.crop.square"
        case .orchestration: return "point.3.connected.trianglepath.dotted"
        case .computer: return "cursorarrow.click"
        case .office: return "envelope"
        case .usage: return "chart.bar"
        case .codex: return "hexagon"
        case .claude: return "staroflife"
        case .gemini: return "sparkle"
        case .relay: return "arrow.triangle.swap"
        case .diagnostics: return "stethoscope"
        }
    }

    /// Extra words the sidebar search matches, in both Chinese and English.
    private var keywords: String {
        switch self {
        case .general: return "语言 language 称呼 名字 name 问候 greeting 启动 登录 login 后台 background 向导 wizard 核查 verify 更新 版本 update version upgrade sparkle"
        case .appearance: return "主题 theme 深色 dark 浅色 light 插件 plugin 市场 market 资源"
        case .shortcuts: return "快捷键 hotkey shortcut 小窗 翻译 改写 发送 send 回车 enter 换行"
        case .privacy: return "存储 storage 备份 backup 缓存 cache 删除 delete 聚焦 spotlight"
        case .cloud: return "api key 密钥 服务商 provider 模型 model " + Provider.presets.map(\.searchTerms).joined(separator: " ")
        case .acceleration: return "加速 推测解码 draft 快模型 fast 压缩 compress 上下文 context 本地 local"
        case .mcp: return "mcp 工具 tools server"
        case .agents: return "agent 默认 default 终端 terminal 聊天 chat 打开方式 安装 install 助手 通知 notification 睡眠 sleep awake"
        case .orchestration: return "orchestration 派工 工作者 worker 移交 handoff 协调者 coordinator 嵌套 子智能体 subagent 并行"
        case .computer: return "计算机控制 computer use 截图 重置 辅助功能 accessibility 屏幕录制 screen 权限 permission"
        case .office: return "gmail mail 邮件 邮箱 calendar 日历 日程 google workspace"
        case .usage: return "usage token 统计 stats 历史 history 额度 quota 限额 limit 花费 cost"
        case .codex: return "codex openai chatgpt 账号 account 换号 switch 额度 quota"
        case .claude: return "claude anthropic api key 账号 account 余额 balance 密钥"
        case .gemini: return "gemini google 账号 account"
        case .relay: return "接力 relay 交接 handoff 额度 quota"
        case .diagnostics: return "诊断 diagnostics 日志 log 报告 report"
        }
    }

    func matches(_ query: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        return q.isEmpty || [title, summary, keywords].contains { $0.lowercased().contains(q) }
    }

    static func results(for query: String) -> [SettingsPage] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = allCases.filter { $0.matches(q) || ($0.isProvider && $0.heading.localizedCaseInsensitiveContains(q)) }
        let exact = matches.first { $0.title.caseInsensitiveCompare(q) == .orderedSame }
        let provider = exact?.isProvider == true ? exact : matches.first(where: \.isProvider)
        return matches.filter { !$0.isProvider || $0 == provider }
    }

    @MainActor @ViewBuilder
    var content: some View {
        switch self {
        case .general: GeneralSettings()
        case .appearance: AppearanceSettings()
        case .shortcuts: ShortcutSettings()
        case .privacy: PrivacySettings()
        case .cloud: CloudProviderSettings()
        case .acceleration: ScrollView { AccelerationBlock().padding(24) }
        case .mcp: MCPSettings()
        case .agents: AgentSettingsPage()
        case .orchestration: OrchestrationSettingsPage()
        case .computer: ComputerControlSettings()
        case .office: OfficeSettings()
        case .usage: UsageHistoryPage()
        case .codex, .claude, .gemini: AccountCenter(expanded: self)
        case .relay: RelaySettings()
        case .diagnostics: DiagnosticsSettings()
        }
    }
}

/// Settings fill the main window: pages on the left, the chosen page on the right.
struct SettingsScreen: View {
    @EnvironmentObject var app: AppState
    let page: SettingsPage
    @State private var query = ""
    @FocusState private var searching: Bool
    @State private var hovered: SettingsPage?

    var body: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: 240)
            detail
                .background(PelorusTheme.canvas, in: RoundedRectangle(cornerRadius: 16))
                .clipShape(RoundedRectangle(cornerRadius: 16))
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(PelorusTheme.border))
                .padding(.trailing, 10).padding(.vertical, 10)
        }
        .background(PelorusTheme.sidebar)
        .onExitCommand { app.closeSettings() }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button { app.closeSettings() } label: {
                Label("返回应用", systemImage: "arrow.left")
                    .font(.callout.weight(.medium))
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut("[", modifiers: .command)
            .padding(.top, 40)

            HStack(spacing: 6) {
                Button { searching = true } label: {
                    Image(systemName: "magnifyingglass").foregroundStyle(PelorusTheme.tertiary)
                }.buttonStyle(.plain).keyboardShortcut("f").accessibilityLabel(Text("搜索设置"))
                TextField("搜索设置", text: $query)
                    .textFieldStyle(.plain)
                    .focused($searching)
                    .onSubmit {
                        let items = SettingsPage.results(for: query)
                        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
                        if let first = items.first(where: { $0.title.caseInsensitiveCompare(q) == .orderedSame }) ?? items.first {
                            app.settingsPage = first
                        }
                    }
                if !searching && query.isEmpty {
                    Text(verbatim: "⌘F").font(.caption).foregroundStyle(PelorusTheme.tertiary).accessibilityHidden(true)
                }
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(PelorusTheme.tertiary) }
                        .buttonStyle(.plain).accessibilityLabel(Text("清除"))
                }
            }
            .padding(.horizontal, 9).padding(.vertical, 6)
            .background(PelorusTheme.surface, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(PelorusTheme.border))

            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    let shown = SettingsPage.results(for: query)
                    ForEach(SettingsPage.Group.allCases, id: \.self) { group in
                        let items = shown.filter { $0.group == group }
                        if !items.isEmpty {
                            Text(group.title)
                                .font(.callout.weight(.medium)).foregroundStyle(PelorusTheme.tertiary)
                                .padding(.horizontal, 8).padding(.top, 12).padding(.bottom, 2)
                            ForEach(items) { item in row(item) }
                        }
                    }
                    if shown.isEmpty {
                        Text("没有匹配的设置").font(.callout).foregroundStyle(.secondary).padding(8)
                    }
                }
            }
        }
        .padding(.horizontal, 12)
    }

    private func row(_ item: SettingsPage) -> some View {
        let selected = item == page || (page.isProvider && item.isProvider)
        return Button { app.settingsPage = item } label: {
            Label { Text(verbatim: item.heading) } icon: {
                Image(systemName: item.isProvider ? "person.crop.circle.badge.checkmark" : item.icon).frame(width: 18)
            }
            .font(.body.weight(selected ? .semibold : .regular))
            .foregroundStyle(PelorusTheme.ink)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10).padding(.vertical, 8)
            .foregroundStyle(selected ? PelorusTheme.accentText : PelorusTheme.ink)
            .background(selected ? PelorusTheme.navSelected : hovered == item ? PelorusTheme.ink.opacity(0.05) : .clear, in: RoundedRectangle(cornerRadius: 9))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { if $0 { hovered = item } else if hovered == item { hovered = nil } }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var detail: some View {
        VStack(spacing: 0) {
            HStack(spacing: 15) {
                Image(systemName: page.isProvider ? "person.crop.circle.badge.checkmark" : page.icon)
                    .font(.system(size: 22, weight: .medium)).foregroundStyle(PelorusTheme.accentText)
                    .frame(width: 48, height: 48).background(PelorusTheme.navSelected, in: RoundedRectangle(cornerRadius: 15))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 5) {
                    Text(verbatim: page.heading).font(TypeScale.display).accessibilityAddTraits(.isHeader)
                    Text(verbatim: page.isProvider ? String(localized: "管理编程助手的登录和自动切换。用量来自本机记录。") : page.summary)
                        .font(.body).foregroundStyle(PelorusTheme.subtle).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 24).padding(.trailing, 22)
            .frame(maxWidth: 804, alignment: .leading).frame(maxWidth: .infinity)
            .padding(.top, 38).padding(.bottom, 6)
            .overlay(alignment: .topTrailing) {
                Button { app.closeSettings() } label: {
                    Image(systemName: "xmark").font(.system(size: 12, weight: .semibold))
                        .frame(width: 28, height: 28).background(PelorusTheme.surfaceMuted, in: Circle())
                }.buttonStyle(.plain).padding(16).help(Text("关闭设置")).accessibilityLabel(Text("关闭设置"))
            }
            page.content
                .scrollContentBackground(.hidden)
                .frame(maxWidth: 804, maxHeight: .infinity)
                .frame(maxWidth: .infinity)
                .id(page)
        }
        .frame(minWidth: 520, maxWidth: .infinity, maxHeight: .infinity)
    }
}
