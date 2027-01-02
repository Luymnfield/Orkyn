import SwiftUI
import ToolulaCore

/// A Bot on one page: what it does, where, when, and whether it asks first. The rarely needed settings are folded away.
struct BotEditor: FormPage {
    private enum When: Hashable { case week, every, manual, custom }
    @State private var bot: BotRecord
    @State private var when: When
    @State private var week: WeeklyTime
    @State private var seconds: Int
    @State private var advanced: Bool
    @State private var kind: BotConnectorKind = .github
    @State private var target = ""
    @State private var problem: String?
    let existing: BotRecord?
    let projects: [ProjectRecord]
    let installed: [AgentRunnerKind]
    let height: CGFloat
    @Environment(\.dismiss) private var dismiss

    init(existing: BotRecord?, projects: [ProjectRecord], project: String?, model: String,
         installed: [AgentRunnerKind] = CLIAgentDiscovery.discoverInstalled().filter(\.installed).map(\.kind),
         height: CGFloat = 720, advanced: Bool = false) {
        let chosen = projects.first { $0.id == project } ?? projects.first
        let bot = existing ?? BotRecord(
            name: "", role: "Autonomous Agent", preamble: "", projectId: chosen?.id,
            runner: chosen == nil ? .pelorusLocal : installed.first ?? .pelorusLocal, modelId: model, scheduleKind: .cron,
            workspaceMode: chosen?.kind == .git ? .isolatedChildWorktree : .mainCheckout)
        let week = WeeklyTime(cron: bot.cronExpression)
        _bot = State(initialValue: bot)
        _week = State(initialValue: week ?? WeeklyTime(days: [2, 3, 4, 5, 6], minute: 540))
        _seconds = State(initialValue: bot.scheduleKind == .heartbeat ? bot.heartbeatSeconds : bot.intervalMinutes * 60)
        _advanced = State(initialValue: advanced)
        switch bot.scheduleKind {
        case .manual: _when = State(initialValue: .manual)
        case .interval, .heartbeat: _when = State(initialValue: .every)
        case .cron: _when = State(initialValue: week == nil ? .custom : .week)
        }
        self.existing = existing
        self.projects = projects
        self.installed = installed
        self.height = height
    }

    var body: some View {
        VStack(spacing: 0) {
            top
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    duty
                    hours
                    consent
                    office
                    more
                }
                .padding(.horizontal, 24).padding(.top, 2).padding(.bottom, 24)
            }
            PaneLine()
            bottom
        }
        .frame(width: 640, height: height)
        .background(PelorusTheme.canvas)
        .toggleStyle(.switch).tint(PelorusTheme.accent)
        .onChange(of: bot.projectId) { _, _ in
            // A separate copy needs Git.
            if !usesGit { bot.workspaceMode = .mainCheckout }
            else if bot.workspaceMode == .mainCheckout { bot.workspaceMode = .isolatedChildWorktree }
        }
    }

    // MARK: Top and bottom

    private var top: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Bot 名称", text: $bot.name, prompt: Text("给它一个名字")).textFieldStyle(.plain).font(TypeScale.display)
            Text(verbatim: summary).font(.callout).foregroundStyle(PelorusTheme.subtle).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 28).padding(.top, 26).padding(.bottom, 18).frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The whole Bot in two plain sentences. They change with every choice below.
    private var summary: String {
        let result = record
        let time = when == .manual ? String(localized: "只在你点“立即运行”时工作") : PlainTime.schedule(result)
        let place = projects.first { $0.id == bot.projectId }?.name ?? String(localized: "当前项目")
        let first = String(localized: "\(time)，由 \(bot.runner.displayName) 在 \(place) 里完成。")
        return first + " " + asks
    }
    private var asks: String {
        if local { return bot.autoApprove ? String(localized: "执行命令时不再问你。") : String(localized: "执行命令前先问你。") }
        if when == .manual { return "" }
        return bot.autoApprove ? String(localized: "到点直接开始，不再问你。") : String(localized: "到点先放进“待处理”，你确认后才开始。")
    }

    /// Why it cannot be saved yet.
    private var missing: String? {
        if bot.name.trimmingCharacters(in: .whitespaces).isEmpty { return String(localized: "还缺一个名字") }
        if bot.preamble.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return String(localized: "还没写它负责什么") }
        if !local, !projects.contains(where: { $0.id == bot.projectId }) { return String(localized: "还没选项目") }
        if when == .week, week.days.isEmpty { return String(localized: "至少选一天") }
        if when == .custom, CronExpressionMatcher(expression: bot.cronExpression) == nil { return String(localized: "Cron 时间写得不对") }
        return nil
    }

    private var bottom: some View {
        HStack(spacing: 10) {
            if let problem { Text(verbatim: problem).foregroundStyle(PelorusTheme.danger).lineLimit(2) }
            else if let missing { Text(verbatim: missing).foregroundStyle(PelorusTheme.subtle) }
            else if when != .manual { Text("电脑和 Orkyn 开着时才会按时运行。").foregroundStyle(PelorusTheme.subtle) }
            Spacer()
            Button("取消", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction).buttonStyle(.studioSoft)
            Button("保存", action: save).buttonStyle(.pelorusPrimary).keyboardShortcut(.return, modifiers: .command).disabled(missing != nil)
        }
        .font(.callout).padding(.horizontal, 24).padding(.vertical, 14)
    }

    // MARK: Cards

    private var duty: some View {
        SettingsPanel {
            title("它负责什么", "text.alignleft")
            DutyField(name: "它负责什么", text: $bot.preamble, example: "例如：检查昨天的改动，找出可能的错误，写一份简短的报告。", skills: true)
            SkillMenu(text: $bot.preamble)
            row("所在项目") {
                Picker("所在项目", selection: $bot.projectId) {
                    if local { Text("当前打开的项目").tag(String?.none) }
                    else if bot.projectId == nil { Text("请选择").tag(String?.none) }
                    ForEach(projects) { Text(verbatim: $0.name).tag(String?.some($0.id)) }
                }.labelsHidden().frame(maxWidth: 280, alignment: .trailing)
            }
            row("由谁来做") {
                Picker("由谁来做", selection: $bot.runner) {
                    ForEach(runners) { Text(verbatim: $0.displayName).tag($0) }
                }.labelsHidden().fixedSize()
            }
            if !local, !installed.contains(bot.runner) {
                Label("这台电脑上没有找到 \(bot.runner.displayName)，安装后才能运行。", systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(PelorusTheme.amber).fixedSize(horizontal: false, vertical: true)
            }
            if usesGit {
                row("改动放在哪里") {
                    Picker("改动放在哪里", selection: $bot.workspaceMode) {
                        Text("单独的副本（推荐）").tag(BotWorkspaceMode.isolatedChildWorktree)
                        if existing?.workspaceMode == .boundWorktree { Text("固定的工作区").tag(BotWorkspaceMode.boundWorktree) }
                        Text("直接在项目文件夹里").tag(BotWorkspaceMode.mainCheckout)
                    }.labelsHidden().fixedSize()
                }
            }
            hint(bot.workspaceMode == .isolatedChildWorktree ? "每次运行都用新的副本，你的文件夹保持不变。满意后再合并。"
                 : bot.workspaceMode == .boundWorktree ? "每次都在同一个工作区里继续，改动会留在那里。" : "它会直接改这个文件夹里的文件。")
        }
    }

    private var hours: some View {
        SettingsPanel {
            HStack {
                title("什么时候运行", "clock")
                Spacer()
                if when == .week { DatePicker("几点", selection: PlainTime.picker($week.minute), displayedComponents: .hourAndMinute).labelsHidden() }
            }
            if when == .custom {
                field("Cron 时间") { TextField("Cron 时间", text: $bot.cronExpression, prompt: Text(verbatim: "0 9 * * 1-5")).font(.body.monospaced()).studioField() }
                hint("五段依次是分、时、日、月、星期。")
            } else {
                Picker("什么时候运行", selection: $when) {
                    Text("固定时间").tag(When.week)
                    Text("每隔一段时间").tag(When.every)
                    Text("我点了才运行").tag(When.manual)
                }.pickerStyle(.segmented).labelsHidden()
            }
            if when == .week { DayPills(days: $week.days) }
            if when == .every {
                row("多久一次") {
                    Picker("多久一次", selection: $seconds) {
                        ForEach(lengths, id: \.self) { Text(verbatim: PlainTime.every($0)).tag($0) }
                    }.labelsHidden().fixedSize()
                }
            }
        }
    }

    @ViewBuilder private var consent: some View {
        if [.claudeCode, .gemini].contains(bot.runner) {
            SettingsPanel {
                PreferenceSwitch("可以改工作区里的文件", detail: "在后台运行时没人能批准，关着就只能读和回答。打开后它能新建、修改和删除自己工作区里的文件。",
                                 isOn: Binding { bot.editsFiles == true } set: { bot.editsFiles = $0 ? true : nil })
            }
        }
        if local || when != .manual {
            SettingsPanel {
                title(local ? "执行命令前" : "到点以后", "hand.raised")
                Picker("要不要先问你", selection: $bot.autoApprove) {
                    Text("先问我").tag(false)
                    Text(local ? "直接执行" : "直接开始").tag(true)
                }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: 300)
                if local {
                    hint(bot.autoApprove ? "它可以在这台电脑上执行命令，不再逐次问你。只给信得过的任务打开。" : "它要执行命令时会停下来，等你允许。")
                } else {
                    hint(bot.autoApprove ? "你不在时也会按时运行，结果留在运行记录里。" : "请求会出现在“待处理”里。你没确认之前不会运行，也不会重复堆积。")
                    hint("运行时能做什么，由 \(bot.runner.displayName) 自己的权限设置决定。GitHub 和聊天消息发来的请求始终先问你。")
                }
            }
        }
    }

    @ViewBuilder private var office: some View {
        if local, OfficeTools.connected {
            SettingsPanel {
                PreferenceSwitch("可以读取我的邮件和日历", detail: "也可以存草稿。发送邮件、更改日历和执行命令始终先问你。邮件内容会发送给它使用的模型。",
                                 isOn: Binding { bot.office == true } set: { bot.office = $0 })
            }
        } else if OfficeTools.connected {
            hint("要让它处理邮件和日历，请在“由谁来做”里选 \(AgentRunnerKind.pelorusLocal.displayName)。")
        } else {
            SettingsPanel {
                HStack {
                    title("邮件和日历", "envelope")
                    Spacer()
                    Button("连接 Google…") { dismiss(); AppDelegate.current?.app?.openSettings(.office) }.buttonStyle(.studioSoft)
                }
            }
        }
    }

    private var more: some View {
        SettingsPanel {
            fold("高级", "slider.horizontal.3", $advanced)
            if advanced {
                field("一句话角色") { TextField("一句话角色", text: $bot.role).studioField() }
                row("自己写 Cron 时间") {
                    Toggle("自己写 Cron 时间", isOn: Binding { when == .custom } set: { on in
                        if on, WeeklyTime(cron: bot.cronExpression) != nil, !week.days.isEmpty { bot.cronExpression = week.cron }
                        if !on, let same = WeeklyTime(cron: bot.cronExpression) { week = same }
                        when = on ? .custom : .week
                    }).labelsHidden()
                }
                FineRule()
                field("消息来源和通知") {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(bot.connectors) { item in
                            HStack(spacing: 10) {
                                Text(verbatim: name(item.kind)).fontWeight(.medium)
                                Text(verbatim: item.isOutbound ? URL(string: item.target)?.host ?? "Webhook" : place(item)).foregroundStyle(PelorusTheme.subtle).lineLimit(1)
                                Spacer()
                                Text(item.isOutbound ? "把结果发过去" : "从这里接收请求").font(.caption).foregroundStyle(PelorusTheme.tertiary)
                                Button { bot.connectors.removeAll { $0.id == item.id } } label: { Image(systemName: "xmark") }
                                    .buttonStyle(.plain).foregroundStyle(PelorusTheme.subtle).accessibilityLabel(Text("移除"))
                            }
                            .padding(.horizontal, 12).padding(.vertical, 9).background(PelorusTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: 9))
                        }
                        HStack(spacing: 8) {
                            Picker("服务", selection: $kind) {
                                // A Feishu chat is chosen by writing to Orkyn from it.
                                ForEach(BotConnectorKind.allCases.filter { $0 != .feishu }) { Text(verbatim: name($0)).tag($0) }
                            }.labelsHidden().fixedSize()
                            TextField("消息来源和通知", text: $target, prompt: Text(verbatim: example)).studioField().onSubmit(add)
                            Button("添加", action: add).buttonStyle(.studioSoft).disabled(address.isEmpty)
                        }
                    }
                }
                hint("填仓库、频道或团队，它就从那里接收请求；填 https 地址，运行结果会发到那里。接收请求还需要在 Bots 页连接对应的服务。")
            }
        }
    }

    // MARK: Values

    private var local: Bool { bot.runner.executableName == nil }
    private var usesGit: Bool { projects.first { $0.id == bot.projectId }?.kind == .git }
    private var runners: [AgentRunnerKind] {
        let usual = [.pelorusLocal] + installed
        return usual.contains(bot.runner) ? usual : usual + [bot.runner]
    }
    private var lengths: [Int] { Array(Set([300, 900, 1800, 3600, 7200, 14400, 28800, 43200, 86400, seconds])).sorted() }
    private var address: String { target.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var example: String {
        switch kind {
        case .github: return "owner/name"
        case .linear: return "ENG"
        case .slack: return "C0123456789"
        case .discord: return "123456789012345678"
        case .webhook, .feishu: return "https://example.com/hook"
        }
    }
    private func name(_ kind: BotConnectorKind) -> String {
        switch kind {
        case .github: return "GitHub"
        case .linear: return "Linear"
        case .slack: return "Slack"
        case .discord: return "Discord"
        case .feishu: return ChatPlatform.feishu.name
        case .webhook: return "Webhook"
        }
    }

    private func place(_ item: BotConnectorBinding) -> String {
        item.kind == .feishu ? BotOrchestrator.shared.chatTriggers.first { $0.platform == .feishu && $0.channel == item.target }?.name ?? item.target : item.target
    }

    private func add() {
        guard !address.isEmpty else { return }
        bot.connectors.append(BotConnectorBinding(kind: kind, target: kind == .linear && !address.contains("://") ? address.uppercased() : address))
        target = ""
    }

    /// The Bot as it would be saved now.
    private var record: BotRecord {
        var next = bot
        next.name = bot.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if next.projectId != existing?.projectId { next.worktreeId = nil }
        switch when {
        case .manual: next.scheduleKind = .manual
        case .custom: next.scheduleKind = .cron
        case .week:
            next.scheduleKind = .cron
            next.cronExpression = week.cron
        case .every:
            // An older heartbeat keeps its kind and its seconds until another length is chosen.
            if existing?.scheduleKind == .heartbeat, existing?.heartbeatSeconds == seconds { next.scheduleKind = .heartbeat }
            else { next.scheduleKind = .interval; next.intervalMinutes = max(1, seconds / 60) }
        }
        return next
    }

    private func save() {
        // An address that was typed but not added is meant to be kept.
        add()
        let bots = BotOrchestrator.shared
        bots.lastError = nil
        _ = bots.saveBot(record)
        problem = bots.lastError
        if problem == nil { dismiss() }
    }
}
