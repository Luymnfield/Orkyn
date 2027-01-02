import SwiftUI
import ToolulaCore

/// ⌘K 命令面板: 搜索对话、跳到各页面、切换对话模型、新建对话、导出诊断……全程键盘操作。
struct PaletteCommand: Identifiable {
    enum Kind { case action, page, conversation, model, setting }
    let id: String
    let kind: Kind
    let icon: String
    let title: String
    var subtitle: String = ""
    var keywords: String = ""
    let run: @MainActor () -> Void

    /// 搜索打分: 0 = 不匹配。标题开头 > 标题包含 > 关键词/副标题包含 > 字母按顺序出现
    func score(_ query: String) -> Int {
        rank(query.lowercased().trimmingCharacters(in: .whitespacesAndNewlines))
    }

    fileprivate func rank(_ q: String) -> Int {
        if q.isEmpty { return 1 }
        let t = title.lowercased()
        if t.hasPrefix(q) { return 100 }
        if t.contains(q) { return 80 }
        let extra = (subtitle + " " + keywords).lowercased()
        if extra.contains(q) { return 60 }
        // 所有词都出现
        let words = q.split(separator: " ")
        if words.count > 1, words.allSatisfy({ t.contains($0) || extra.contains($0) }) { return 50 }
        // 子序列 (如 "nc" 匹配 "new chat")
        var it = t.makeIterator()
        for ch in q where ch != " " {
            var found = false
            while let c = it.next() { if c == ch { found = true; break } }
            if !found { return 0 }
        }
        return 20
    }
}

enum PaletteSearch {
    static func filter(_ cmds: [PaletteCommand], _ query: String, limit: Int = 60) -> [PaletteCommand] {
        guard limit > 0 else { return [] }
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if query.isEmpty { return Array(cmds.prefix(limit)) }
        // Keep only visible candidates within each rank, preserving the original order of ties.
        var buckets: [Int: [PaletteCommand]] = [:]
        for cmd in cmds {
            let score = cmd.rank(query)
            if score > 0, (buckets[score]?.count ?? 0) < limit {
                buckets[score, default: []].append(cmd)
            }
            if buckets[100]?.count == limit { break }
        }
        return Array(buckets.keys.sorted(by: >).flatMap { buckets[$0] ?? [] }.prefix(limit))
    }
}

struct CommandPalette: View {
    @EnvironmentObject var app: AppState
    @EnvironmentObject var chat: ChatStore
    @ObservedObject var models = ModelManager.shared
    @ObservedObject private var workbench = WorkbenchState.shared
    @ObservedObject private var bots = BotOrchestrator.shared
    @ObservedObject private var fleet = FleetOrchestrator.shared
    @State private var history: [TaskSession] = []
    @State private var historyError: String?
    @Environment(\.dismiss) private var dismiss
    nonisolated(unsafe) static var seed = ""      // 自测用: 打开时预填的搜索词
    @State private var query = CommandPalette.seed
    @State private var index = 0
    @FocusState private var focused: Bool

    private var taskCommands: [PaletteCommand] {
        let links = TaskLink.index(trees: workbench.worktrees, projects: workbench.projects, sessions: history,
                                   active: workbench.activeAgents, runs: fleet.runs, workers: fleet.workers,
                                   bots: bots.bots, jobs: bots.runs, background: bots.backgroundIDs, waiting: bots.waitingCreditIDs)
        return links.map { link in
            PaletteCommand(id: link.id, kind: .action, icon: link.icon, title: link.title, subtitle: link.detail,
                           keywords: "task 任务 " + link.keywords) {
                workbench.navigate(link.target, app: app)
            }
        }
    }

    var commands: [PaletteCommand] {
        if app.taskSearch { return taskCommands }
        var c: [PaletteCommand] = []
        c.append(.init(id: "new", kind: .action, icon: "square.and.pencil", title: String(localized: "新建对话"), keywords: "new chat") {
            app.newChat(chat)
        })
        c.append(.init(id: "quick", kind: .action, icon: "sparkles", title: String(localized: "快速提问小窗"), subtitle: HotKeyCenter.shared.quickAsk.display, keywords: "quick ask") {
            QuickAsk.shared.show()
        })
        c.append(.init(id: "open-file", kind: .action, icon: "doc.text.magnifyingglass",
                       title: String(localized: "快速打开文件"), subtitle: ShortcutStore.shared.keys(.openFile), keywords: "quick open file path") {
            WorkbenchState.shared.requestFileSearch(.name)
        })
        c.append(.init(id: "search-files", kind: .action, icon: "magnifyingglass",
                       title: String(localized: "搜索文件内容"), subtitle: ShortcutStore.shared.keys(.searchText), keywords: "find in files search") {
            WorkbenchState.shared.requestFileSearch(.content)
        })
        for command in WorkspaceCommand.allCases {
            c.append(.init(id: command.id, kind: .page, icon: command.icon, title: command.title,
                           subtitle: command.shortcut, keywords: command.keywords) { command.perform(app) })
        }
        c.append(.init(id: "task-board", kind: .page, icon: "checklist",
                       title: String(localized: "任务"),
                       keywords: "task board kanban overview fleet agents 任务 看板 总览 多agent") {
            app.section = .workspace
            workbench.board = .tasks
        })
        for page in WorkbenchState.TeamPage.allCases {
            c.append(.init(id: "team-\(page.rawValue)", kind: .page, icon: "person.2",
                           title: String(localized: String.LocalizationValue(page.rawValue)),
                           keywords: "team jobs bots roles AI 团队 岗位 机器人") { app.openTeam(page) })
        }
        if let tree = workbench.selectedWorktree, workbench.projects.contains(where: { $0.id == tree.projectId && $0.kind == .git }) {
            c.append(.init(id: "github", kind: .page, icon: "point.3.connected.trianglepath.dotted",
                           title: "GitHub", subtitle: tree.name, keywords: "PR Issues Actions CI") {
                app.section = .workspace
                workbench.openGitHub()
            })
        }
        if !query.isEmpty { c.append(contentsOf: taskCommands) }
        for s in AppSection.allCases {
            c.append(.init(id: "page-\(s.rawValue)", kind: .page, icon: s.icon, title: String(localized: "前往：\(String(localized: String.LocalizationValue(s.rawValue)))"),
                           keywords: "\(s) go page \(s.rawValue)") { app.section = s })
        }
        c.append(.init(id: "settings", kind: .setting, icon: "gearshape", title: String(localized: "打开设置"), subtitle: "⌘,", keywords: "settings preferences") {
            app.openSettings()
        })
        if let cur = chat.current, !cur.messages.isEmpty {
            c.append(.init(id: "export-md", kind: .action, icon: "square.and.arrow.up", title: String(localized: "导出当前对话为 Markdown"), keywords: "export markdown md") {
                ChatExport.save(cur, pdf: false)
            })
            c.append(.init(id: "export-pdf", kind: .action, icon: "doc.richtext", title: String(localized: "导出当前对话为 PDF"), keywords: "export pdf") {
                ChatExport.save(cur, pdf: true)
            })
        }
        c.append(.init(id: "diag", kind: .action, icon: "stethoscope", title: String(localized: "导出诊断报告"), keywords: "diagnostics log") {
            Diagnostics.exportAndReveal()
        })
        for o in Lang.options where o.code != Lang.current.code {
            c.append(.init(id: "lang-\(o.code)", kind: .setting, icon: "globe", title: String(localized: "界面语言：\(o.name)"),
                           subtitle: String(localized: "重新打开 Orkyn 后生效"), keywords: "language lang 语言 \(o.code)") {
                Lang.override = o.code
                Lang.relaunch()
            })
        }
        for a in AppAppearance.allCases {
            c.append(.init(id: "appearance-\(a.rawValue)", kind: .setting, icon: "circle.lefthalf.filled", title: String(localized: "外观：\(a.title)"), keywords: "appearance theme dark light") {
                AppAppearance.apply(a)
            })
        }
        let current = chat.current
        for m in models.chatModels {
            let isCurrent = (current?.model ?? models.chatModel) == m.id
            c.append(.init(id: "model-\(m.id)", kind: .model, icon: isCurrent ? "checkmark.circle.fill" : "cpu",
                           title: String(localized: "对话模型：\(m.displayName)"), subtitle: m.isCloud ? String(localized: "云端") : String(localized: "本地"),
                           keywords: "model \(m.id)") {
                models.chatModel = m.id
                if let id = chat.selected, !chat.running.contains(id) { chat.update(id) { $0.model = m.id }; chat.save() }
            })
        }
        for conv in chat.conversations where !conv.messages.isEmpty {
            if query.isEmpty && c.count >= 60 { break }
            let title = conv.title.isEmpty ? String(localized: "新对话") : conv.title
            c.append(.init(id: "conv-\(conv.id)", kind: .conversation, icon: "bubble.left", title: title,
                           subtitle: conv.updated.formatted(date: .abbreviated, time: .shortened),
                           keywords: conv.messages.prefix(4).map { String($0.text.prefix(200)) }.joined(separator: " ")) {
                app.openChat(conv, chat: chat)
            })
        }
        return c
    }

    var body: some View {
        let results = PaletteSearch.filter(commands, query)
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                TextField(app.taskSearch ? "搜索任务、项目、分支或状态…" : "搜索命令、页面、对话、模型…", text: $query)
                    .textFieldStyle(.plain).font(.title3)
                    .focused($focused)
                    .onSubmit { run(results) }
                    .accessibilityLabel(Text("命令面板搜索"))
                Button {
                    app.taskSearch.toggle()
                    index = 0
                    focused = true
                } label: {
                    Label("任务", systemImage: app.taskSearch ? "checkmark.circle.fill" : "list.bullet")
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(app.taskSearch ? PelorusTheme.navSelected : PelorusTheme.surfaceMuted, in: Capsule())
                }.buttonStyle(.plain).help("搜索任务…")
                Text("esc").font(.caption.monospaced()).foregroundStyle(.tertiary)
            }
            .padding(16)
            Divider()
            if let historyError { Text(verbatim: historyError).font(.caption).foregroundStyle(PelorusTheme.amber) }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(Array(results.enumerated()), id: \.element.id) { i, cmd in
                            row(cmd, selected: i == index)
                                .id(cmd.id)
                                .onTapGesture { index = i; run(results) }
                        }
                        if results.isEmpty { Text("没有匹配的结果").foregroundStyle(.secondary).padding(20) }
                    }
                    .padding(6)
                }
                .onChange(of: index) { _, i in
                    if results.indices.contains(i) { proxy.scrollTo(results[i].id) }
                }
                .onChange(of: query) { _, _ in
                    if let first = results.first { proxy.scrollTo(first.id, anchor: .top) }
                }
            }
        }
        .frame(width: 620, height: 420)
        .background(PelorusTheme.surface)
        .onAppear { focused = true }
        .task {
            guard let store = CoreBridge.shared.database else { return }
            do {
                history = try await Task.detached(priority: .userInitiated) { try TaskSession.history(store) }.value
            } catch { historyError = error.localizedDescription }
        }
        .onChange(of: results.map(\.id)) { old, new in
            if index > 0, old.indices.contains(index) { index = new.firstIndex(of: old[index]) ?? 0 }
            else if !new.indices.contains(index) { index = 0 }
        }
        .onChange(of: query) { _, _ in index = 0 }
        .onKeyPress(.downArrow) { index = min(index + 1, max(results.count - 1, 0)); return .handled }
        .onKeyPress(.upArrow) { index = max(index - 1, 0); return .handled }
        .onExitCommand { dismiss() }
    }

    func row(_ c: PaletteCommand, selected: Bool) -> some View {
        HStack(spacing: 12) {
            Image(systemName: c.icon).frame(width: 22).foregroundStyle(selected ? PelorusTheme.sendForeground : .secondary).accessibilityHidden(true)
            Text(verbatim: c.title).lineLimit(1).truncationMode(.middle)
            Spacer()
            if !c.subtitle.isEmpty { Text(verbatim: c.subtitle).font(.caption).foregroundStyle(selected ? PelorusTheme.sendForeground.opacity(0.85) : .secondary).lineLimit(1).frame(maxWidth: 250, alignment: .trailing) }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .foregroundStyle(selected ? PelorusTheme.sendForeground : .primary)
        .background(RoundedRectangle(cornerRadius: 10).fill(selected ? PelorusTheme.sendFill : .clear))
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }

    func run(_ results: [PaletteCommand]) {
        guard results.indices.contains(index) else { return }
        let cmd = results[index]
        dismiss()
        DispatchQueue.main.async { cmd.run() }
    }
}
