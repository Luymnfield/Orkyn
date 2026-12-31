import SwiftUI
import ToolulaCore

/// A job on one page: what it is for, when it works, what it may do and spend. The rarely needed settings are folded away.
struct PositionEditor: FormPage {
    private enum Source { case none, github, analytics }
    @State private var position: Position
    @State private var source: Source
    /// A new position begins with one sentence.
    @State private var asking: Bool
    @State private var gaps = ""
    @State private var advanced = false
    let projects: [ProjectRecord]
    let open: WorktreeRecord?
    var height: CGFloat
    @ObservedObject private var center = PositionCenter.shared
    @Environment(\.dismiss) private var dismiss

    init(position: Position, projects: [ProjectRecord], open: WorktreeRecord?, height: CGFloat = 720, advanced: Bool = false) {
        _asking = State(initialValue: position.name.isEmpty)
        _position = State(initialValue: position)
        _source = State(initialValue: !position.analytics.isEmpty ? .analytics : !position.repository.isEmpty ? .github : .none)
        _advanced = State(initialValue: advanced)
        self.projects = projects
        self.open = open
        self.height = height
    }

    var body: some View {
        if asking {
            PositionWish(project: open.flatMap { tree in projects.first { $0.id == tree.projectId && !tree.path.contains("/Positions/") }.map { ($0.name, tree.path) } }) { draft in
                if let draft { position = draft.position; gaps = draft.gaps }
                asking = false
            }
        } else { page }
    }

    private var page: some View {
        VStack(spacing: 0) {
            top
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if !gaps.isEmpty {
                        Label { Text(verbatim: gaps).textSelection(.enabled) } icon: { Image(systemName: "hand.raised").foregroundStyle(PelorusTheme.amber) }
                            .font(.callout).padding(14).frame(maxWidth: .infinity, alignment: .leading)
                            .background(PelorusTheme.amber.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
                    }
                    mission
                    hours
                    abilities
                    money
                    goal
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
        .onChange(of: position.projectPath) { _, path in position.testCommand = path.map(Position.testCommand) ?? "" }
        .onChange(of: position.codes) { _, on in if on, position.testCommand.isEmpty { position.testCommand = position.projectPath.map(Position.testCommand) ?? "" } }
    }

    // MARK: Top and bottom

    private var top: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("岗位名称", text: $position.name, prompt: Text("给它一个名字")).textFieldStyle(.plain).font(TypeScale.display)
            Text(verbatim: summary).font(.callout).foregroundStyle(PelorusTheme.subtle).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 28).padding(.top, 26).padding(.bottom, 18).frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The whole job in one or two plain sentences. It changes with every switch below.
    private var summary: String {
        let when = position.weekdays.isEmpty ? String(localized: "没有固定的上班时间")
            : String(localized: "\(PlainTime.days(position.weekdays)) \(PlainTime.clock(position.minute)) 上班")
        let cost = String(localized: "每班最多 \(money(position.shiftUSD))，每月最多 \(money(position.monthUSD))")
        // Everything that leaves this Mac without a question is named.
        var alone: [String] = []
        if position.publishes, position.autonomous { alone.append(String(localized: "它会自己发布到已连接的平台。")) }
        if position.codes {
            switch position.codeAutonomy {
            case .draft: alone.append(String(localized: "测试通过后会先问你，再开 PR。"))
            case .pullRequest: alone.append(String(localized: "测试通过后它会自己开 PR，合并由你来。"))
            case .autoMergeLowRisk: alone.append(String(localized: "低风险改动在测试与检查全绿后会自动合并。"))
            }
            if position.wakePolicy.enabled { alone.append(String(localized: "遇到 CI 失败、评审意见或 orkyn Issue 会自动唤醒。")) }
        }
        if alone.isEmpty { alone = [String(localized: "对外的内容都先给你看。")] }
        return String(localized: "\(when)，\(cost)。\(alone.joined(separator: " "))")
    }
    private func money(_ value: Double) -> String { value.formatted(.currency(code: "USD").precision(.fractionLength(value == value.rounded() ? 0 : 2))) }

    /// Why it cannot be saved yet.
    private var missing: String? {
        if position.name.trimmingCharacters(in: .whitespaces).isEmpty { return String(localized: "还缺一个名字") }
        if position.mission.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return String(localized: "还没写它负责什么") }
        if position.codes || position.answers, !usesGit { return String(localized: "写代码和回答问题需要一个使用 Git 的项目") }
        return nil
    }

    private var bottom: some View {
        HStack(spacing: 10) {
            if let error = center.error { Text(verbatim: error).foregroundStyle(PelorusTheme.danger).lineLimit(2) }
            else if let missing { Text(verbatim: missing).foregroundStyle(PelorusTheme.subtle) }
            else { Text("电脑和 Orkyn 开着时才会上班。").foregroundStyle(PelorusTheme.subtle) }
            Spacer()
            Button("取消", role: .cancel) { center.error = nil; dismiss() }.keyboardShortcut(.cancelAction).buttonStyle(.studioSoft)
            Button("保存") {
                var next = position
                if source != .github { next.repository = "" }
                if source != .analytics { next.analytics = "" }
                if center.save(next) { dismiss() }
            }.buttonStyle(.pelorusPrimary).keyboardShortcut(.return, modifiers: .command).disabled(missing != nil)
        }
        .font(.callout).padding(.horizontal, 24).padding(.vertical, 14)
    }

    // MARK: Cards

    private var mission: some View {
        SettingsPanel {
            title("它负责什么", "text.alignleft")
            DutyField(name: "它负责什么", text: $position.mission)
            row(position.codes ? "所在项目" : "可以读的项目") {
                Picker("", selection: $position.projectPath) {
                    Text("无").tag(String?.none)
                    ForEach(paths, id: \.path) { Text(verbatim: $0.name).tag(String?.some($0.path)) }
                }.labelsHidden().frame(maxWidth: 280, alignment: .trailing)
            }
            hint(position.codes ? "它在自己的工作区改代码，你的文件夹保持不变。密钥和 .env 文件读不到。" : "它只能读这个项目，不能修改。密钥和 .env 文件读不到。")
        }
    }

    private var hours: some View {
        SettingsPanel {
            HStack {
                title("什么时候上班", "clock")
                Spacer()
                DatePicker("几点", selection: PlainTime.picker($position.minute), displayedComponents: .hourAndMinute).labelsHidden()
            }
            DayPills(days: $position.weekdays)
            if position.codes {
                FineRule()
                Toggle("事件唤醒（CI 失败、评审、orkyn Issue）", isOn: Binding(
                    get: { position.wakePolicy.enabled },
                    set: { on in var p = position.wakePolicy; p.enabled = on; position.wakePolicy = p }
                ))
                if position.wakePolicy.enabled {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 14) {
                            Toggle("CI 失败", isOn: Binding(
                                get: { position.wakePolicy.onCIFailure },
                                set: { on in var p = position.wakePolicy; p.onCIFailure = on; position.wakePolicy = p }
                            )).toggleStyle(.checkbox)
                            Toggle("团队评审", isOn: Binding(
                                get: { position.wakePolicy.onReviewComment },
                                set: { on in var p = position.wakePolicy; p.onReviewComment = on; position.wakePolicy = p }
                            )).toggleStyle(.checkbox)
                            Toggle("orkyn Issue", isOn: Binding(
                                get: { position.wakePolicy.onLabeledIssue },
                                set: { on in var p = position.wakePolicy; p.onLabeledIssue = on; position.wakePolicy = p }
                            )).toggleStyle(.checkbox)
                        }
                        HStack(spacing: 16) {
                            row("冷却时间") {
                                Stepper("\(String(position.wakePolicy.cooldownMinutes)) 分钟", value: Binding(
                                    get: { position.wakePolicy.cooldownMinutes },
                                    set: { v in var p = position.wakePolicy; p.cooldownMinutes = v; position.wakePolicy = p }
                                ), in: 5...240, step: 5).fixedSize()
                            }
                            row("每天最多唤醒") {
                                Stepper("\(String(position.wakePolicy.maxWakeShiftsPerDay)) 次", value: Binding(
                                    get: { position.wakePolicy.maxWakeShiftsPerDay },
                                    set: { v in var p = position.wakePolicy; p.maxWakeShiftsPerDay = v; position.wakePolicy = p }
                                ), in: 1...20).fixedSize()
                            }
                        }
                        hint("同一事件只唤醒一次，并受冷却时间、每日上限与月预算约束。")
                    }
                }
            }
        }
    }

    private var abilities: some View {
        SettingsPanel {
            title("它可以做什么", "hand.tap")
            ability("上网搜索和读网页", "查资料、看新闻、了解竞品", "globe", $position.web)
            FineRule()
            ability("写对外发布的内容和回复", "帖子、公告和回复的草稿", "megaphone", $position.publishes)
            if position.publishes {
                VStack(alignment: .leading, spacing: 10) {
                    Picker("发布前", selection: $position.autonomous) { Text("先给我看").tag(false); Text("让它自己发").tag(true) }
                        .pickerStyle(.segmented).labelsHidden().frame(maxWidth: 300)
                    if position.autonomous {
                        row("每天最多") { Stepper("\(String(position.postsPerDay)) 条", value: $position.postsPerDay, in: 1...10).fixedSize() }
                        hint("打开后不再逐条问你：另一个 AI 会独立核对事实，通过后原文直接发布。它只回复在它的帖子下留言的人，不会 @ 别人或私信，链接和网页截图只限允许的链接。暂停排班会同时停止发布。")
                    }
                }.padding(.leading, 40)
            }
            FineRule()
            ability("制作图片和视频", "配图、宣传图和短视频", "photo", $position.makesMedia)
            FineRule()
            ability("写代码并开 PR", "修问题、加测试，支持分级自治", "chevron.left.forwardslash.chevron.right", $position.codes, git: true)
            if position.codes {
                VStack(alignment: .leading, spacing: 10) {
                    Picker("代码权限", selection: $position.codeAutonomy) {
                        Text("L1 · 先问我").tag(PositionCodeAutonomy.draft)
                        Text("L1 · 自动开 PR").tag(PositionCodeAutonomy.pullRequest)
                        Text("L2 · 低风险自动合并").tag(PositionCodeAutonomy.autoMergeLowRisk)
                    }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: 420)
                    if position.codeAutonomy == .autoMergeLowRisk {
                        field("允许自动合并的路径前缀（逗号分隔）") {
                            TextField("允许的路径", text: Binding(
                                get: { position.riskPolicy.allowedPaths.joined(separator: ", ") },
                                set: { text in
                                    var p = position.riskPolicy
                                    p.allowedPaths = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                                    position.riskPolicy = p
                                }
                            ), prompt: Text(verbatim: "Tests/, docs/")).studioField()
                        }
                        HStack(spacing: 12) {
                            Stepper("最多 \(String(position.riskPolicy.maxChangedFiles)) 文件", value: Binding(
                                get: { position.riskPolicy.maxChangedFiles },
                                set: { v in var p = position.riskPolicy; p.maxChangedFiles = v; position.riskPolicy = p }
                            ), in: 1...50).fixedSize()
                            Stepper("最多 \(String(position.riskPolicy.maxChangedLines)) 行", value: Binding(
                                get: { position.riskPolicy.maxChangedLines },
                                set: { v in var p = position.riskPolicy; p.maxChangedLines = v; position.riskPolicy = p }
                            ), in: 10...2000, step: 20).fixedSize()
                            Stepper("每天 \(String(position.riskPolicy.maxAutoMergesPerDay)) 次", value: Binding(
                                get: { position.riskPolicy.maxAutoMergesPerDay },
                                set: { v in var p = position.riskPolicy; p.maxAutoMergesPerDay = v; position.riskPolicy = p }
                            ), in: 1...10).fixedSize()
                        }.font(.caption)
                        Toggle("合并后 CI 失败时自动开 Revert PR", isOn: Binding(
                            get: { position.riskPolicy.autoRevertOnPostMergeFailure },
                            set: { on in var p = position.riskPolicy; p.autoRevertOnPostMergeFailure = on; position.riskPolicy = p }
                        )).toggleStyle(.checkbox).font(.callout)
                        hint("路径留空时不会自动合并任何 PR。凡涉及 workflow、依赖/构建/签名脚本、密钥、删除测试、超过 48 KB、无通过检查或本地测试未通过都会自动拦截。")
                    }
                }.padding(.leading, 40)
            }
            FineRule()
            ability("回答 GitHub 上的用户问题", "先查代码和文档，草稿由你发出", "bubble.left.and.bubble.right", $position.answers, git: true)
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "lock.shield").foregroundStyle(PelorusTheme.live)
                Text("任何岗位都不能付款、发邮件、改密码、删数据或签合同，也没有命令行、鼠标键盘和你的账号。")
            }
            .font(.callout).foregroundStyle(PelorusTheme.subtle).fixedSize(horizontal: false, vertical: true)
            .padding(12).frame(maxWidth: .infinity, alignment: .leading).background(PelorusTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private var money: some View {
        SettingsPanel {
            title("最多花多少", "dollarsign.circle")
            HStack(spacing: 14) {
                amount("每班", $position.shiftUSD)
                amount("每月", $position.monthUSD)
            }
            hint("到了上限就停下。使用订阅时不会另外扣款，但会占用订阅额度。")
        }
    }

    private var goal: some View {
        SettingsPanel {
            HStack(spacing: 8) { title("做到什么算成功", "flag"); Text("可以不填").font(.caption).foregroundStyle(PelorusTheme.tertiary) }
            HStack(spacing: 14) {
                field("看哪个数字") { TextField("看哪个数字", text: $position.metric, prompt: Text("例如：下载量")).studioField() }
                field("要达到多少") { TextField("要达到多少", value: $position.target, format: .number, prompt: Text(verbatim: "1000")).studioField() }.frame(width: 170)
            }
            row("数字从哪里来") {
                Picker("", selection: $source) {
                    Text("它自己查，注明来源").tag(Source.none)
                    Text("GitHub 下载量").tag(Source.github)
                    Text("Google Analytics 使用人数").tag(Source.analytics)
                }.labelsHidden().fixedSize()
            }
            if source == .github { field("GitHub 仓库") { TextField("GitHub 仓库", text: $position.repository, prompt: Text(verbatim: "owner/name")).studioField() } }
            if source == .analytics { field("媒体资源编号或网址") { TextField("媒体资源编号或网址", text: $position.analytics, prompt: Text(verbatim: "123456789")).studioField() } }
            row("有截止日期") {
                if position.deadline != nil {
                    DatePicker("截止", selection: Binding { position.deadline ?? Date() } set: { position.deadline = $0 }, displayedComponents: .date).labelsHidden()
                }
                Toggle("有截止日期", isOn: Binding { position.deadline != nil } set: { position.deadline = $0 ? Date().addingTimeInterval(30 * 86400) : nil }).labelsHidden()
            }
        }
    }

    private var more: some View {
        SettingsPanel {
            fold("高级", "slider.horizontal.3", $advanced)
            if advanced {
                row("用哪个模型") {
                    Picker("", selection: $position.model) {
                        ForEach(["opus", "sonnet", "haiku", "fable"], id: \.self) { Text(verbatim: "Claude \($0.capitalized)").tag(String?.some($0)) }
                    }.labelsHidden().fixedSize()
                }
                if position.publishes || position.makesMedia {
                    field("允许的链接") { TextField("允许的链接", text: $position.links, prompt: Text(verbatim: "example.com, github.com/me")).studioField() }
                }
                if position.codes {
                    field("测试命令") { TextField("测试命令", text: $position.testCommand, prompt: Text(verbatim: "npm test")).font(.body.monospaced()).studioField() }
                    row("测试时可以上网") { Toggle("测试时可以上网", isOn: $position.testsOnline).labelsHidden() }
                    hint("测试通过才会提交和开 PR；启用 L2 后还需命中允许路径且 GitHub 检查全绿才会自动合并。测试在隔离环境里运行，读不到你的个人文件。")
                }
            }
        }
    }

    // MARK: Pieces

    private func amount(_ name: LocalizedStringKey, _ value: Binding<Double>) -> some View {
        field(name) {
            HStack(spacing: 4) {
                Text(verbatim: "$").foregroundStyle(PelorusTheme.subtle)
                TextField(name, value: value, format: .number).textFieldStyle(.plain).monospacedDigit()
            }
            .font(.title3).padding(.horizontal, 12).padding(.vertical, 8)
            .background(PelorusTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: 9)).overlay(RoundedRectangle(cornerRadius: 9).stroke(PelorusTheme.border))
        }
    }
    private func ability(_ name: LocalizedStringKey, _ detail: LocalizedStringKey, _ icon: String, _ on: Binding<Bool>, git: Bool = false) -> some View {
        let locked = git && !usesGit && !on.wrappedValue
        return Toggle(isOn: on) {
            HStack(spacing: 12) {
                Image(systemName: icon).font(.system(size: 13, weight: .medium)).foregroundStyle(on.wrappedValue ? PelorusTheme.accentText : PelorusTheme.tertiary)
                    .frame(width: 28, height: 28).background(on.wrappedValue ? PelorusTheme.navSelected : PelorusTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: 8))
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).font(.body.weight(.medium))
                    Text(locked ? "先在上面选一个使用 Git 的项目" : detail).font(.callout).foregroundStyle(PelorusTheme.subtle)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.disabled(locked)
    }

    // MARK: Values

    private var usesGit: Bool { position.projectPath.map { FileManager.default.fileExists(atPath: $0 + "/.git") } ?? false }
    private var paths: [(name: String, path: String)] {
        var out = projects.map { ($0.name, $0.rootPath) }.filter { !$0.1.contains("/Positions/") }
        if let path = position.projectPath, !out.contains(where: { $0.1 == path }) { out.append(((path as NSString).lastPathComponent, path)) }
        return out
    }
}
