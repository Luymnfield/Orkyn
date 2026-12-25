import SwiftUI
import ToolulaCore

/// The built-in roster. Every member is an ordinary Bot with a tuned role, schedule and workspace.
struct PodMember: Identifiable {
    let species: PodSpecies
    let name: LocalizedStringKey
    let nameText: String
    let creature: LocalizedStringKey
    let duty: LocalizedStringKey
    let rhythm: LocalizedStringKey
    let role: String
    let preamble: String
    var schedule: BotScheduleKind = .manual
    var cron = "0 2 * * *"
    var workspace: BotWorkspaceMode = .mainCheckout
    /// Inbound connectors the user picks a target for while hiring.
    var connectors: [BotConnectorKind] = []
    /// Members that still need app features are listed but cannot be hired yet.
    var ready = true
    /// Runs inside Orkyn on this Mac: no CLI, no project, no network.
    var local = false

    var id: String { species.rawValue }

    var rhythmIcon: String {
        if schedule == .cron { return "clock" }
        if !connectors.isEmpty { return "bubble.left" }
        return species == .manta ? "hand.tap" : "infinity"
    }

    static func member(_ species: PodSpecies?) -> PodMember? {
        species.flatMap { s in roster.first { $0.species == s } }
    }

    static let roster: [PodMember] = [
        PodMember(
            species: .orca, name: "守夜人", nameText: String(localized: "守夜人"), creature: "虎鲸",
            duty: "每晚在隔离分支上跑完整测试，失败就尝试修好，早上把结果交给你。",
            rhythm: "每晚 2:00",
            role: "Night Watch",
            preamble: """
                你是 Orkyn 鲸群里的守夜人，夜里替团队巡查这个项目。
                1. 从 README、Package.swift、package.json、Makefile、pyproject.toml 等找出项目的测试命令，运行完整测试。
                2. 全部通过时，只回报一行结论和用时。
                3. 有失败时，定位根因，在当前隔离分支上做最小修复，重新运行，直到通过或确认需要人来判断。不推送，不改与失败无关的代码。
                4. 最后按航海日志格式回报，不超过 12 行：结论 / 失败的测试 / 做了什么修改 / 需要人决定的事。
                """,
            schedule: .cron, cron: "0 2 * * *", workspace: .isolatedChildWorktree),
        PodMember(
            species: .narwhal, name: "审稿员", nameText: String(localized: "审稿员"), creature: "独角鲸",
            duty: "有人在 PR 评论 /orkyn 时读完改动，按严重程度写出审查意见，由你确认后发回。",
            rhythm: "GitHub 评论",
            role: "Reviewer",
            preamble: """
                你是 Orkyn 鲸群里的审稿员，只读不写。
                收到 Pull Request 的请求时，用 gh pr view 和 gh pr diff 读取标题、描述和全部改动，必要时阅读相关文件。
                按严重程度列出问题：每条写 文件:行号、问题和建议改法。先写会导致错误或数据损坏的问题，再写可维护性，最后是可选的小建议。没有问题就直说。
                不修改文件，不提交，不在 GitHub 上发言。全文不超过 40 行。
                """,
            connectors: [.github]),
        PodMember(
            species: .beluga, name: "频道值班", nameText: String(localized: "频道值班"), creature: "白鲸",
            duty: "在 Slack、Discord 或 Linear 评论里回答关于这个仓库的问题，附上文件位置，回复先给你过目。",
            rhythm: "频道消息",
            role: "Channel Concierge",
            preamble: """
                你是 Orkyn 鲸群里的频道值班，回答同事关于这个仓库的问题，只读不写。
                先在代码里找到依据再回答，引用 文件路径:行号。不确定就说不确定，并给出下一步该查哪里。
                回复会发到聊天频道：用短句，不超过 15 行，不用标题，代码片段不超过 10 行。不修改文件，不提交。
                """,
            connectors: [.slack, .discord, .linear]),
        PodMember(
            species: .humpback, name: "鲸群主管", nameText: String(localized: "鲸群主管"), creature: "座头鲸",
            duty: "每周一整理过去 7 天的变化、未完成的工作和风险，把合适的事委派给其他成员。",
            rhythm: "每周一 9:00",
            role: "Pod Lead",
            preamble: """
                你是 Orkyn 鲸群的主管，每周一早上为团队写一页周报，只读不写。
                用 git log --since="7 days ago" 和当前未合并的分支了解进展，读取 TODO、FIXME 和失败的测试记录。
                周报分三段：本周完成 / 仍在进行 / 风险与建议，每段不超过 5 条，每条一行。
                如果某件事适合交给鲸群其他成员，例如需要夜间测试或代码审查，在最后提出委派。
                """,
            schedule: .cron, cron: "0 9 * * 1"),
        PodMember(
            species: .octopus, name: "额度管家", nameText: String(localized: "额度管家"), creature: "章鱼",
            duty: "盯着 Claude、Codex 的额度，接近上限时让定时任务先等一等，额度回落后自动放行。你手动发起的任务不受影响。",
            rhythm: "持续",
            role: "Quota Keeper", preamble: "", local: true),
        PodMember(
            species: .manta, name: "相册管家", nameText: String(localized: "相册管家"), creature: "蝠鲼",
            duty: "在本机找出连拍和重复的照片，留下最清楚的一张，其余移到待整理文件夹，随时可以撤销。",
            rhythm: "手动",
            role: "Photo Steward", preamble: "", local: true),
    ]
}

/// A shape drawn from absolute SVG path data (M, L, C, Z) in a 100 × 100 box.
struct SVGShape: Shape {
    let data: String
    var evenOdd = false
    var rotation: Double = 0

    func path(in rect: CGRect) -> Path {
        var path = Path()
        // Commands may touch their first number ("M50"), so split letters into their own tokens.
        let spaced = data.map { $0.isLetter ? " \($0) " : String($0) }.joined()
        let numbers = spaced.split(whereSeparator: { " ,".contains($0) })
        var i = numbers.startIndex
        var command: Character = "M"
        func next() -> CGFloat { defer { i += 1 }; return CGFloat(Double(numbers[i]) ?? 0) }
        // Every command needs its full set of numbers; malformed data stops drawing instead of crashing.
        func has(_ n: Int) -> Bool { numbers.distance(from: i, to: numbers.endIndex) >= n }
        while i < numbers.endIndex {
            if let first = numbers[i].first, first.isLetter {
                command = first
                i += 1
                if command == "Z" { path.closeSubpath(); continue }
            }
            switch command {
            case "M" where has(2): path.move(to: CGPoint(x: next(), y: next())); command = "L"
            case "L" where has(2): path.addLine(to: CGPoint(x: next(), y: next()))
            case "C" where has(6):
                let c1 = CGPoint(x: next(), y: next()), c2 = CGPoint(x: next(), y: next())
                path.addCurve(to: CGPoint(x: next(), y: next()), control1: c1, control2: c2)
            case "M", "L", "C": i = numbers.endIndex
            default: i += 1
            }
        }
        let turn = CGAffineTransform(translationX: 50, y: 52).rotated(by: rotation * .pi / 180).translatedBy(x: -50, y: -52)
        let scale = CGAffineTransform(scaleX: rect.width / 100, y: rect.height / 100)
        return path.applying(turn.concatenating(scale).concatenating(CGAffineTransform(translationX: rect.minX, y: rect.minY)))
    }
}

extension PodSpecies {
    /// Same language as the app icon: a solid tile, a bright swoosh and a translucent one.
    var tile: Color {
        switch self {
        case .orca: return Color(red: 0x1F / 255, green: 0x1D / 255, blue: 0x19 / 255)
        case .narwhal: return Color(red: 0x2D / 255, green: 0x4A / 255, blue: 0x80 / 255)
        case .beluga: return Color(red: 0x4F / 255, green: 0x6A / 255, blue: 0x8F / 255)
        case .humpback: return Color(red: 0x3D / 255, green: 0x7A / 255, blue: 0x4E / 255)
        case .octopus: return Color(red: 0xB2 / 255, green: 0x3A / 255, blue: 0x32 / 255)
        case .manta: return Color(red: 0x8C / 255, green: 0x5A / 255, blue: 0x10 / 255)
        }
    }

    /// Bright shape, translucent shape, optional sound lines.
    var drawing: (front: String, back: String, lines: String?, evenOdd: Bool, rotation: Double) {
        switch self {
        case .orca:
            return ("M28 22 C36 20 44 22 50 26 C62 24 74 26 82 33 C72 31 60 32 50 36 C36 42 26 52 22 66 C19 52 24 40 35 31 C33 27 31 24 28 22 Z",
                    "M82 33 C78 42 66 46 54 48 L52 57 C49 53 49 50 50 48 C40 50 32 54 30 60 C30 64 34 66 42 66 C36 68 30 72 25 80 C22 70 24 62 30 56 C40 48 60 44 82 33 Z",
                    nil, false, 0)
        case .narwhal:
            return ("M22 68 C18 50 30 31 52 29 C62 28 70 31 76 35 L89 22 L78 38 C64 36 46 40 36 48 C28 54 24 60 22 68 Z",
                    "M78 38 C74 46 62 50 50 52 C40 54 33 58 31 63 C33 66 38 67 44 67 C37 69 31 73 26 81 C22 71 25 62 32 56 C42 48 62 43 78 38 Z",
                    nil, false, 0)
        case .beluga:
            return ("M22 70 C17 52 28 33 50 31 C57 30 61 27 69 27 C79 27 86 33 84 41 C70 39 52 42 40 49 C31 55 25 62 22 70 Z",
                    "M84 41 C80 49 66 53 52 55 C41 57 34 61 32 66 C34 69 39 70 45 70 C38 72 32 76 27 83 C23 73 26 64 33 58 C44 51 66 47 84 41 Z",
                    "M78 17 C82 19 84 22 85 26 M85 12 C89 15 91 19 92 24", false, 0)
        case .humpback:
            return ("M50 70 C49 60 47 51 43 45 C34 43 24 38 17 29 C27 32 38 32 46 36 C48 37 49 39 50 41 C51 39 52 37 54 36 C62 32 73 32 83 29 C76 38 66 43 57 45 C53 51 51 60 50 70 Z",
                    "M14 74 C28 66 42 66 50 70 C58 66 72 66 86 74 C72 71 60 72 50 76 C40 72 28 71 14 74 Z M22 82 C36 78 64 78 78 82 C64 81 36 81 22 82 Z",
                    nil, false, 0)
        case .octopus:
            return ("M38 58 C28 48 30 26 46 16 C58 9 76 12 82 25 C88 38 80 52 66 57 C56 60 46 61 38 58 Z M50 33 C56 26 66 25 72 30 C65 29 58 31 52 37 Z",
                    "M40 56 C34 66 26 74 14 77 C26 69 32 62 34 52 Z M50 60 C49 71 44 80 34 88 C41 78 44 68 43 59 Z M61 59 C66 69 68 79 64 88 C72 80 74 68 70 57 Z M71 54 C80 60 86 68 87 77 C91 66 87 56 78 49 Z",
                    nil, true, 0)
        case .manta:
            return ("M50 30 C44 30 40 33 37 38 C28 40 17 44 8 52 C20 52 31 54 39 58 C43 60 47 62 50 64 C53 62 57 60 61 58 C69 54 80 52 92 52 C83 44 72 40 63 38 C60 33 56 30 50 30 Z M43 32 C40 27 42 22 46 24 C45 26 45 29 46 31 Z M57 32 C60 27 58 22 54 24 C55 26 55 29 54 31 Z",
                    "M39 58 C42 66 46 70 50 72 C54 70 58 66 61 58 C57 60 53 62 50 64 C47 62 43 60 39 58 Z M49 71 C49 80 51 88 55 95 C55 87 53 79 51 71 Z",
                    nil, false, -18)
        }
    }
}

/// A pod member's avatar, drawn in the same style as the Orkyn app icon.
struct PodSeal: View {
    let species: PodSpecies
    var size: CGFloat = 40
    var muted = false

    var body: some View {
        let art = species.drawing
        let paper = Color(red: 1, green: 0xFD / 255, blue: 0xF9 / 255)
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.23, style: .continuous).fill(species.tile)
            // Keeps the darkest tiles from melting into dark cards.
            RoundedRectangle(cornerRadius: size * 0.23, style: .continuous)
                .strokeBorder(PelorusTheme.ink.opacity(0.12), lineWidth: 1)
            SVGShape(data: art.back, rotation: art.rotation).fill(paper.opacity(0.45))
            SVGShape(data: art.front, evenOdd: art.evenOdd, rotation: art.rotation)
                .fill(paper, style: FillStyle(eoFill: art.evenOdd))
            if let lines = art.lines {
                SVGShape(data: lines).stroke(paper.opacity(0.7), style: StrokeStyle(lineWidth: size * 0.03, lineCap: .round))
            }
        }
        .frame(width: size, height: size)
        .saturation(muted ? 0 : 1)
        .opacity(muted ? 0.45 : 1)
        .accessibilityHidden(true)
    }
}

/// Hiring a member: pick a card, then the project, runner and any connector target.
struct PodPickerSheet: View {
    @ObservedObject var bots: BotOrchestrator
    let projects: [ProjectRecord]
    let preferredProject: ProjectRecord?
    var initial: PodSpecies?
    let onCustom: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var chosen: PodMember?
    @State private var projectID = ""
    @State private var runner: AgentRunnerKind = .claudeCode
    @State private var connector: BotConnectorKind = .github
    @State private var target = ""
    @State private var autoApprove = false
    @State private var folder = ""
    @State private var issue: String?

    /// CLI runners found on this Mac, in order of preference.
    private let installed: [AgentRunnerKind] = [.claudeCode, .codex, .gemini, .aider].filter {
        $0.executableName.flatMap { CLIAgentDiscovery.findExecutable($0) } != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("鲸群").font(TypeScale.caption.weight(.medium)).foregroundStyle(PelorusTheme.subtle)
                    Text(chosen == nil ? "选一位成员加入" : "安排 \(chosen!.nameText)").font(TypeScale.display)
                }
                Spacer()
                SheetCloseButton()
            }
            if let chosen { setup(chosen) } else { roster }
            if let issue {
                Label { Text(verbatim: issue).textSelection(.enabled) } icon: { Image(systemName: "exclamationmark.triangle.fill") }
                    .font(.callout).foregroundStyle(PelorusTheme.danger)
            }
        }
        .padding(24).frame(width: 680)
        .background(PelorusTheme.canvas).tint(PelorusTheme.accent)
        .onAppear {
            projectID = preferredProject?.id ?? projects.first?.id ?? ""
            runner = installed.first ?? .claudeCode
            if let member = PodMember.member(initial), member.ready { pick(member) }
        }
    }

    private var roster: some View {
        VStack(alignment: .leading, spacing: 12) {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
                ForEach(PodMember.roster) { member in
                    Button { pick(member) } label: { PodMemberCard(member: member) }
                        .buttonStyle(.plain).disabled(!member.ready)
                }
            }
            HStack {
                Text("每位成员都是一个普通 Bot，创建后仍可修改职责、计划和权限。")
                    .font(.caption).foregroundStyle(PelorusTheme.tertiary)
                Spacer()
                Button("自定义 Bot") { dismiss(); onCustom() }.buttonStyle(.plain).foregroundStyle(PelorusTheme.accentText)
            }
        }
    }

    private func pick(_ member: PodMember) {
        chosen = member
        connector = member.connectors.first ?? .github
        target = ""
        issue = nil
        autoApprove = false
        folder = ""
    }

    /// Who is joining: avatar, duty and the facts that do not change here.
    private func intro(_ member: PodMember) -> some View {
        HStack(alignment: .center, spacing: 16) {
            PodSeal(species: member.species, size: 64)
            VStack(alignment: .leading, spacing: 8) {
                Text(member.duty).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    PodChip(text: Text(member.creature))
                    PodChip(text: Text(member.rhythm), icon: member.rhythmIcon)
                    if member.local { LocalBadge() }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .background(PelorusTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: Radius.panel))
    }

    /// One setting: icon and name on the left, control on the right, an optional explanation below the name.
    private func row<Control: View>(_ icon: String, _ title: LocalizedStringKey, note: LocalizedStringKey? = nil,
                                    @ViewBuilder _ control: () -> Control) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon).foregroundStyle(PelorusTheme.subtle).frame(width: 20).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let note {
                    Text(note).font(.caption).foregroundStyle(PelorusTheme.tertiary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .layoutPriority(1)
            Spacer(minLength: 12)
            control()
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .frame(minHeight: 48)
    }

    private var line: some View { Rectangle().fill(PelorusTheme.border).frame(height: 1).padding(.leading, 48) }

    private func footer(ready: Bool = true, _ add: @escaping () -> Void) -> some View {
        HStack {
            Button("返回") { chosen = nil; issue = nil }.buttonStyle(.studioSoft)
            Spacer()
            Button("加入鲸群", action: add)
                .buttonStyle(.pelorusPrimary)
                .disabled(!ready)
                .keyboardShortcut(.return, modifiers: .command)
        }
        .controlSize(.large)
    }

    /// Local members need no project or runner. The manta needs a folder; the octopus starts with standard limits.
    private func localSetup(_ member: PodMember) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            intro(member)
            if member.species == .manta {
                row("folder", "文件夹") {
                    Text(verbatim: folder.isEmpty ? String(localized: "稍后在卡片上选择") : (folder as NSString).lastPathComponent)
                        .lineLimit(1).truncationMode(.middle).frame(maxWidth: 320, alignment: .trailing)
                        .foregroundStyle(folder.isEmpty ? PelorusTheme.tertiary : PelorusTheme.ink)
                        .help(Text(verbatim: folder))
                    Button("选择…") {
                        let panel = NSOpenPanel()
                        panel.canChooseDirectories = true
                        panel.canChooseFiles = false
                        if panel.runModal() == .OK, let url = panel.url { folder = url.path }
                    }
                    .buttonStyle(.studioSoft).fixedSize()
                }
                .pelorusCard()
                Text("只读取这个文件夹。整理时把多余的照片移到其中的“\(AlbumSweep.holdingFolder)”，不会删除任何文件。")
                    .font(.caption).foregroundStyle(PelorusTheme.tertiary).fixedSize(horizontal: false, vertical: true)
            } else {
                Text("默认在 5 小时窗口用到 85%、每周窗口用到 95% 时让定时任务等待。加入后可以在卡片上调整。")
                    .font(.callout).foregroundStyle(PelorusTheme.subtle).fixedSize(horizontal: false, vertical: true)
            }
            footer { hireLocal(member) }
        }
    }

    private func hireLocal(_ member: PodMember) {
        bots.lastError = nil
        let record = bots.hireLocal(member)
        if member.species == .manta, !folder.isEmpty { bots.savePodSettings(AlbumSettings(folder: folder), for: record) }
        if member.species == .octopus { bots.savePodSettings(QuotaPolicy.standard, for: record) }
        if let error = bots.lastError { issue = error; return }
        ToastCenter.shared.show("\(member.nameText) 已加入鲸群", icon: "checkmark.circle.fill")
        dismiss()
    }

    @ViewBuilder
    private func setup(_ member: PodMember) -> some View {
        if member.local { localSetup(member) } else { cliSetup(member) }
    }

    private func cliSetup(_ member: PodMember) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            intro(member)
            VStack(spacing: 0) {
                row("folder", "所属项目") {
                    Picker("所属项目", selection: $projectID) {
                        ForEach(projects) { Text(verbatim: $0.name).tag($0.id) }
                    }
                    .labelsHidden().buttonStyle(.borderless).tint(PelorusTheme.ink).frame(maxWidth: 320, alignment: .trailing)
                }
                line
                row("terminal", "执行器", note: installed.isEmpty ? "没有找到 Claude Code、Codex、Gemini CLI 或 Aider。请先安装其中一个。" : nil) {
                    if !installed.isEmpty {
                        Picker("执行器", selection: $runner) {
                            ForEach(installed) { Text(verbatim: $0.displayName).tag($0) }
                        }
                        .labelsHidden().buttonStyle(.borderless).tint(PelorusTheme.ink).fixedSize()
                    }
                }
                if !member.connectors.isEmpty {
                    line
                    row(connector == .github ? "arrow.triangle.branch" : "bubble.left.and.bubble.right", member.connectors.count > 1 ? "频道" : "所属仓库") {
                        if member.connectors.count > 1 {
                            Picker("频道", selection: $connector) {
                                ForEach(member.connectors) { Text(verbatim: $0 == .slack ? "Slack" : $0 == .discord ? "Discord" : "Linear").tag($0) }
                            }
                            .labelsHidden().pickerStyle(.segmented).fixedSize()
                        }
                        TextField(connector == .github ? "owner/name" : connector == .linear ? "团队 key，如 ENG" : "频道 ID", text: $target)
                            .studioField().frame(width: 200)
                    }
                }
                if member.schedule == .cron {
                    line
                    row("clock", "到点自动运行，不用逐次确认",
                        note: autoApprove ? "运行结果仍会进入运行记录，由你决定是否采纳。" : "到点后会先放进“待处理”，你确认后才运行。") {
                        Toggle("到点自动运行，不用逐次确认", isOn: $autoApprove).toggleStyle(.switch).controlSize(.small).labelsHidden()
                    }
                }
            }
            .pelorusCard()
            if !member.connectors.isEmpty {
                Text(connector == .github
                     ? "还需要在 Bots 页的“GitHub 触发”里为这个仓库设置允许的账号。"
                     : "还需要在 Bots 页的“聊天派活”里连接服务，并允许这个频道或团队。")
                    .font(.caption).foregroundStyle(PelorusTheme.tertiary)
            }
            footer(ready: !projectID.isEmpty && !installed.isEmpty) { hire(member) }
        }
    }

    private func hire(_ member: PodMember) {
        let raw = target.trimmingCharacters(in: .whitespacesAndNewlines)
        let link = connector == .linear ? raw.uppercased() : raw
        bots.lastError = nil
        var record = bots.createBot(
            name: member.nameText, role: member.role, preamble: member.preamble,
            project: projects.first { $0.id == projectID }, runner: runner,
            scheduleKind: member.schedule, cronExpression: member.cron,
            workspaceMode: member.workspace, autoApprove: autoApprove)
        record.species = member.species
        if !link.isEmpty, !member.connectors.isEmpty {
            record.connectors = [BotConnectorBinding(kind: connector, target: link)]
        }
        _ = bots.saveBot(record)
        if let error = bots.lastError { issue = error; return }
        ToastCenter.shared.show("\(member.nameText) 已加入鲸群", icon: "checkmark.circle.fill")
        dismiss()
    }
}

/// A short fact on one line.
struct PodChip: View {
    let text: Text
    var icon: String?

    var body: some View {
        HStack(spacing: 4) {
            if let icon { Image(systemName: icon).accessibilityHidden(true) }
            text
        }
        .font(.caption2.weight(.medium))
        .lineLimit(1).fixedSize()
        .padding(.horizontal, 7).padding(.vertical, 3)
        .foregroundStyle(PelorusTheme.subtle)
        .background(PelorusTheme.ink.opacity(0.06), in: Capsule())
    }
}

struct PodMemberCard: View {
    let member: PodMember
    @State private var hover = false

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            PodSeal(species: member.species, size: 44, muted: !member.ready)
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(member.name).font(.headline).lineLimit(1).layoutPriority(1)
                    Text(member.creature).font(.caption).foregroundStyle(PelorusTheme.tertiary).lineLimit(1)
                }
                Text(member.duty).font(.callout).foregroundStyle(member.ready ? PelorusTheme.subtle : PelorusTheme.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 8)
                // Their own line: beside the name they get too narrow in longer languages.
                HStack(spacing: 6) {
                    PodChip(text: Text(member.ready ? member.rhythm : "筹备中"), icon: member.ready ? member.rhythmIcon : nil)
                    if member.local { LocalBadge() }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, minHeight: 112, maxHeight: .infinity, alignment: .topLeading)
        .background(hover && member.ready ? PelorusTheme.surfaceRaised : PelorusTheme.surface,
                    in: RoundedRectangle(cornerRadius: Radius.card))
        .overlay(RoundedRectangle(cornerRadius: Radius.card)
            .stroke(hover && member.ready ? PelorusTheme.borderStrong : PelorusTheme.border))
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.12), value: hover)
    }
}
