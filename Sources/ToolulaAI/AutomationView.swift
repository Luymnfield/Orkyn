import SwiftUI

struct AutomationList: View {
    @EnvironmentObject var auto: AutomationStore

    static let templates: [AutomationTask] = [
        AutomationTask(name: String(localized: "新照片自动修图"), prompt: String(localized: "用 photo_edit 把这些新照片修成「自动优化，让照片自然好看」的效果并导出，最后用一句话汇报。"),
                       model: "qwen/qwen3.8-27b", kind: .folder, allowActions: false),
        AutomationTask(name: String(localized: "每天整理下载文件夹"), prompt: String(localized: "查看 ~/Downloads，按 图片/文档/安装包/压缩包/视频/其他 分类，把文件移动到 ~/Downloads 下对应的子文件夹里（不要删除任何文件），最后汇报移动了哪些。"),
                       model: "qwen3-coder-next-mlx", kind: .daily, hour: 18, minute: 0, allowActions: true),
        AutomationTask(name: String(localized: "硬盘空间提醒"), prompt: String(localized: "用 df -h / 查看系统盘剩余空间。如果剩余少于 100GB，用 notify_user 提醒我，并列出 ~ 下最大的 5 个文件夹（du -sh ~/* 2>/dev/null | sort -rh | head -5）。"),
                       model: "qwen3-coder-next-mlx", kind: .daily, hour: 10, minute: 0, allowActions: true),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("自动化任务").font(.caption.weight(.semibold)).foregroundStyle(PelorusTheme.subtle)
                Spacer()
                Menu {
                    Button("空白任务") { auto.add() }
                    Divider()
                    ForEach(Self.templates, id: \.name) { t in Button(String(localized: "模板：\(t.name)")) { auto.add(t) } }
                } label: {
                    Image(systemName: "plus").font(.system(size: 12, weight: .medium)).foregroundStyle(PelorusTheme.subtle)
                        .frame(width: 22, height: 22).contentShape(Rectangle())
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                .help(Text("新建自动化")).accessibilityLabel(Text("新建自动化"))
            }
            .padding(.leading, 8)
            ForEach(auto.tasks) { t in
                ToolListRow(title: t.name, detail: t.triggerText, active: auto.selected == t.id, busy: auto.runningTask == t.id) {
                    StatusDot(color: t.missingPrompt ? PelorusTheme.amber : t.enabled ? PelorusTheme.live : PelorusTheme.tertiary.opacity(0.5))
                } action: { auto.selected = t.id }
            }
        }
    }
}

/// 侧边栏里, 工具导航下面的一条 (自动化任务、技能)
struct ToolListRow<Mark: View>: View {
    let title: String
    let detail: String
    let active: Bool
    var busy = false
    @ViewBuilder var mark: Mark
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                mark.frame(width: 16)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: title).font(.callout.weight(active ? .semibold : .regular)).lineLimit(1)
                    if !detail.isEmpty { Text(verbatim: detail).font(.caption).foregroundStyle(PelorusTheme.subtle).lineLimit(1) }
                }
                Spacer(minLength: 0)
                if busy { ProgressView().controlSize(.mini) }
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(active ? PelorusTheme.navSelected : PelorusTheme.ink.opacity(hover ? 0.04 : 0), in: RoundedRectangle(cornerRadius: 9))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).focusEffectDisabled().onHover { hover = $0 }
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

struct AutomationView: View {
    @EnvironmentObject var auto: AutomationStore

    var body: some View {
        if let id = auto.selected, auto.tasks.contains(where: { $0.id == id }) {
            TaskEditor(taskId: id).id(id)
        } else {
            VStack(spacing: 18) {
                CanvasEmpty(icon: "clock.arrow.2.circlepath", title: "自动化",
                            subtitle: "让 AI 按时间或在文件夹有新文件时自动干活。\nOrkyn 需要保持打开（可以设成登录时自动打开）。") {
                    Button("新建自动化") { auto.add() }.buttonStyle(.pelorusPrimary).controlSize(.large)
                }
                BackgroundRunGroup().frame(maxWidth: 520)
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(PelorusTheme.canvas)
        }
    }
}

/// 让自动化在关掉窗口、重新登录之后继续运行
struct BackgroundRunGroup: View {
    @EnvironmentObject var auto: AutomationStore
    @AppStorage("backgroundMode") private var background = false
    var body: some View {
        PreferenceGroup("一直运行", "moon.stars") {
            PreferenceSwitch("在后台运行", detail: "关闭窗口后，Orkyn 会留在菜单栏，自动化任务继续运行。", isOn: $background)
            FineRule()
            PreferenceSwitch("登录 Mac 时自动打开", isOn: Binding(get: { auto.launchAtLogin }, set: { auto.setLaunchAtLogin($0) }))
        }
    }
}

struct TaskEditor: View {
    @EnvironmentObject var auto: AutomationStore
    @ObservedObject var models = ModelManager.shared
    let taskId: UUID
    @State private var confirmDelete = false

    var task: AutomationTask { auto.tasks.first { $0.id == taskId }! }
    func bind<T>(_ kp: WritableKeyPath<AutomationTask, T>) -> Binding<T> {
        Binding(get: { task[keyPath: kp] }, set: { v in auto.update(taskId) { $0[keyPath: kp] = v } })
    }

    var body: some View {
        StudioPage {
            if let a = auto.approval {
                PreferenceGroup("需要你确认", "exclamationmark.shield") {
                    Text("「\(a.taskName)」想做一个超出允许范围的操作，允许吗？").font(.body.weight(.medium))
                    Text(verbatim: a.summary).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                    HStack {
                        Button("允许") { auto.answer(a.id, true) }.buttonStyle(.pelorusPrimary)
                        Button("拒绝", role: .cancel) { auto.answer(a.id, false) }
                    }
                }
            }
            header
            if task.trial == true {
                PreferenceGroup("先试运行一次", "testtube.2") {
                    Text("下一次运行是试运行：只查看、列出打算做的事，不会改动任何东西。看过试运行结果、确认没问题后再正式执行。").modifier(Hint())
                    HStack {
                        Button("现在试运行") { auto.run(taskId) }.disabled(auto.runningTask != nil || task.missingPrompt)
                        Button("跳过试运行") { auto.confirmTrial(taskId) }
                    }
                }
            }
            PreferenceGroup("让 AI 做什么", "text.quote") {
                PromptEditor(text: bind(\.prompt), height: 120, skills: true)
                SkillMenu(text: bind(\.prompt))
                if task.missingPrompt {
                    Label("写下要做的事之后，这个任务才会运行。", systemImage: "exclamationmark.circle")
                        .font(.callout).foregroundStyle(PelorusTheme.amber)
                }
                HStack {
                    Text("模型").foregroundStyle(PelorusTheme.subtle)
                    Spacer()
                    ToolModelButton(selection: task.model) { id in auto.update(taskId) { $0.model = id } }
                }
                if let model = models.model(task.model), model.isCloud {
                    Text("任务内容和它读到的文件会发送给 \(model.providerName)。").modifier(Hint())
                }
            }
            PreferenceGroup("什么时候运行", "clock") { trigger }
            PreferenceGroup("权限", "lock.shield") { permissions }
            if let n = task.notes, !n.isEmpty {
                PreferenceGroup("运行笔记", "note.text") {
                    Text("AI 记下的进度，下次运行会带上。").modifier(Hint())
                    Text(verbatim: n).font(.callout).textSelection(.enabled)
                    Button("清空笔记") { auto.update(taskId) { $0.notes = nil } }
                }
            }
            PreferenceGroup("运行记录", "list.bullet.rectangle") {
                let runs = Array(auto.runs.filter { $0.taskId == taskId }.prefix(20))
                if runs.isEmpty { Text("还没有运行过").foregroundStyle(PelorusTheme.subtle) }
                ForEach(Array(runs.enumerated()), id: \.element.id) { i, r in
                    if i > 0 { FineRule() }
                    RunRow(run: r, confirmTrial: r.trial == true && task.trial == true && i == 0 ? { auto.confirmTrial(taskId) } : nil)
                }
            }
            BackgroundRunGroup()
        }
    }

    private struct Hint: ViewModifier {
        func body(content: Content) -> some View {
            content.font(.callout).foregroundStyle(PelorusTheme.subtle).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                TextField("名称", text: bind(\.name)).textFieldStyle(.plain).font(TypeScale.title)
                HStack(spacing: 5) {
                    Text(verbatim: task.triggerText)
                    if let d = task.lastRun { Text(verbatim: "·"); Text("上次运行：") + Text(d, style: .relative) }
                }
                .font(.callout).foregroundStyle(PelorusTheme.subtle).lineLimit(1)
            }
            Spacer(minLength: 8)
            if auto.runningTask == taskId { ProgressView().controlSize(.small); Text("运行中…").foregroundStyle(PelorusTheme.subtle) }
            Toggle("启用", isOn: bind(\.enabled)).toggleStyle(.switch).labelsHidden().help(Text("启用"))
            Button { auto.run(taskId) } label: { Label("立即运行", systemImage: "play.fill") }
                .buttonStyle(.pelorusPrimary)
                .disabled(auto.runningTask != nil || task.missingPrompt)
            Button { confirmDelete = true } label: { Image(systemName: "trash") }
                .help(Text("删除任务")).accessibilityLabel(Text("删除任务"))
                .confirmationDialog(Text("删除「\(task.name)」？"), isPresented: $confirmDelete) {
                    Button("删除任务", role: .destructive) { auto.delete(taskId) }
                }
        }
        .padding(.horizontal, 4).padding(.bottom, 4)
    }

    @ViewBuilder private var trigger: some View {
        StudioSelect(title: "触发方式", selection: bind(\.kind), options: TriggerKind.allCases.map { ($0, LocalizedStringKey($0.label)) })
        switch task.kind {
        case .interval:
            FineRule()
            Stepper("每 \(task.intervalMinutes) 分钟", value: bind(\.intervalMinutes), in: 5...1440, step: 5)
        case .daily, .weekly:
            FineRule()
            if task.kind == .weekly {
                StudioSelect(title: "星期", selection: bind(\.weekday), options: (1...7).map { ($0, LocalizedStringKey(Calendar.current.weekdaySymbols[$0 - 1])) })
            }
            DatePicker("时间", selection: Binding(
                get: { Calendar.current.date(bySettingHour: task.hour, minute: task.minute, second: 0, of: Date()) ?? Date() },
                set: { date in
                    let c = Calendar.current.dateComponents([.hour, .minute], from: date)
                    auto.update(taskId) { $0.hour = c.hour ?? 9; $0.minute = c.minute ?? 0 }
                }), displayedComponents: .hourAndMinute)
        case .folder:
            FineRule()
            HStack {
                (task.folder.isEmpty ? Text("还没选文件夹") : Text(verbatim: task.folder)).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button("选择文件夹…") {
                    let p = NSOpenPanel(); p.canChooseDirectories = true; p.canChooseFiles = false
                    if p.runModal() == .OK, let u = p.url { auto.setFolder(taskId, u.path) }
                }
            }
            Text("只处理选好文件夹之后新放进去的文件，新文件的路径会自动附在任务后面。").modifier(Hint())
        case .diskMounted:
            Text("插入 U 盘、移动硬盘、相机存储卡时运行，磁盘的路径会自动附在任务后面（例如：把存储卡里的新照片导入并修图）。").modifier(Hint())
        case .appLaunched:
            FineRule()
            HStack {
                TextField("程序名", text: Binding(get: { task.appName ?? "" }, set: { v in auto.update(taskId) { $0.appName = v } }),
                          prompt: Text(verbatim: "Lightroom")).studioField()
                Menu("从正在运行的程序选") {
                    ForEach(NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.compactMap(\.localizedName).sorted(), id: \.self) { n in
                        Button(n) { auto.update(taskId) { $0.appName = n } }
                    }
                }
                .fixedSize()
            }
            Text("打开这个程序时运行（名字写一部分就行）。").modifier(Hint())
        case .wake:
            Text("每次电脑从睡眠中唤醒时运行（例如：早上打开电脑时汇总今天的日程和待办）。").modifier(Hint())
        case .manual:
            Text("只在你点「立即运行」时执行。").modifier(Hint())
        }
    }

    @ViewBuilder private var permissions: some View {
        PreferenceSwitch("允许直接执行命令和写文件（没有人确认）", isOn: bind(\.allowActions))
        (task.allowActions
             ? Text("⚠️ AI 会在无人确认的情况下执行命令。只给你信任的任务打开，并在任务里写清楚不要删除文件。")
             : Text("关闭时 AI 只能查看文件夹、读文件、修图和发通知，不能执行命令或改文件。"))
            .font(.callout).foregroundStyle(task.allowActions ? PelorusTheme.amber : PelorusTheme.subtle)
            .fixedSize(horizontal: false, vertical: true)
        if task.allowActions {
            Text("只允许改动这些文件夹（不填 = 不限）").font(.callout.weight(.medium))
            ForEach(task.allowedFolders ?? [], id: \.self) { f in
                HStack {
                    Image(systemName: "folder").foregroundStyle(PelorusTheme.subtle)
                    Text(verbatim: f).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button { auto.setAllowedFolders(taskId, (task.allowedFolders ?? []).filter { $0 != f }) } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless).accessibilityLabel(Text("移除"))
                }
            }
            Button("添加文件夹…") {
                let p = NSOpenPanel(); p.canChooseDirectories = true; p.canChooseFiles = false; p.allowsMultipleSelection = true
                if p.runModal() == .OK { auto.setAllowedFolders(taskId, (task.allowedFolders ?? []) + p.urls.map(\.path)) }
            }
            Text("超出这些文件夹的操作不会直接执行，而是发通知请你确认。").modifier(Hint())
        }
        FineRule()
        PreferenceSwitch("完成后发通知", isOn: bind(\.notify))
    }
}

struct RunRow: View {
    let run: AutomationRun
    var confirmTrial: (() -> Void)?
    @State private var open = false
    var body: some View {
        DisclosureGroup(isExpanded: $open) {
            VStack(alignment: .leading, spacing: 6) {
                MarkdownText(text: run.output)
                HStack {
                    if let confirmTrial {
                        Button("确认，以后正式执行") { confirmTrial() }.buttonStyle(.pelorusPrimary)
                    }
                    UndoButton(turn: run.id)
                }
                if !run.log.isEmpty {
                    Text(run.log).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
        } label: {
            HStack {
                Image(systemName: run.trial == true ? "testtube.2" : run.ok ? "checkmark.circle.fill" : "xmark.octagon.fill")
                    .foregroundStyle(run.trial == true ? PelorusTheme.accentText : run.ok ? PelorusTheme.live : PelorusTheme.danger)
                Text(run.date, format: .dateTime.month().day().hour().minute())
                if run.trial == true { Text("试运行").font(.caption).foregroundStyle(PelorusTheme.accentText) }
                if (run.attempts ?? 1) > 1 { Text("重试过").font(.caption).foregroundStyle(PelorusTheme.amber) }
                Text(run.output.replacingOccurrences(of: "\n", with: " ")).lineLimit(1).foregroundStyle(.secondary)
            }
        }
    }
}

