import SwiftUI
import ToolulaCore

/// The message being written for a conversation that does not exist yet. It survives a change of project, agent or page.
@MainActor
final class NewTask: ObservableObject {
    static let shared = NewTask()
    @Published private(set) var model: AgentController?
    /// Why there is no field to write in.
    @Published private(set) var problem: String?
    private(set) var tree: WorktreeRecord?
    private var last: (agent: NativeAgent, model: String?, effort: String?)?

    /// Has a conversation ready for this place. What is already written moves along.
    func prepare(_ tree: WorktreeRecord, agent: NativeAgent? = nil) {
        let old = model, offered = AgentPreferences.offered
        let provider = agent ?? old?.session.provider ?? last?.agent ?? offered.first ?? AgentPreferences.standard
        if let old, old.session.worktreeId == tree.id, old.session.provider == provider { return }
        problem = nil
        guard let database = CoreBridge.shared.database else { return problem = String(localized: "打不开 Orkyn 的数据。请重新启动应用后再试。") }
        var session = AgentSession(worktreeId: tree.id, provider: provider)
        // Hidden from the history until the first message.
        session.prepared = true
        if let old, old.session.provider == provider {
            session.model = old.session.model; session.effort = old.session.effort; session.planning = old.session.planning
        } else if old == nil, let last, last.agent == provider {
            session.model = last.model; session.effort = last.effort
        }
        session.requireApproval = old?.session.requireApproval
        do {
            try database.saveAgentSession(session)
            guard let next = try AgentWorkspace.shared.controller(id: session.id, worktree: tree) else { return }
            if let old {
                next.pictures = old.pictures
                next.draft = old.draft
                AgentWorkspace.shared.close(old.session.id)
                try? database.discardPreparedAgentSessions(only: old.session.id)
            } else {
                next.draft = UnsentText.load(UnsentText.start)
            }
            self.tree = tree
            model = next
        } catch { problem = error.localizedDescription }
    }

    func choose(_ id: String) {
        guard let (provider, name) = CLIChatModel.parse(id), let tree else { return }
        prepare(tree, agent: provider)
        guard let model else { return }
        let levels = CLIChatModel.model(id)?.efforts ?? []
        model.setModel(name, effort: model.session.effort.flatMap { levels.contains($0) ? $0 : nil })
    }

    /// The first message is on its way: from here on it is a conversation like any other.
    func open(in workbench: WorkbenchState) {
        guard let session = model?.session, !session.entries.isEmpty else { return }
        last = (session.provider, session.model, session.effort)
        // The page goes first. While it is showing it would get the next conversation ready.
        workbench.openAgent(session.provider, id: session.id)
        Task {
            guard model?.session.id == session.id else { return }
            model = nil
            tree = nil
        }
    }

    #if TOOLULA_SELFTEST
    /// As if getting ready had never happened.
    func lose() { model = nil; tree = nil }
    #endif

    /// Up to `limit` projects in their usual order. The chosen one is always among them.
    nonisolated static func shown(_ projects: [ProjectRecord], chosen: String?, limit: Int = 3) -> [ProjectRecord] {
        var first = Array(projects.prefix(limit))
        if let own = projects.first(where: { $0.id == chosen }), !first.contains(where: { $0.id == own.id }), limit > 0 { first[limit - 1] = own }
        return first
    }
}

extension WorkbenchState {
    /// Opens the page for a new conversation in the current project.
    func start() {
        guard selectedWorktree != nil else { return }
        showTaskBoard = false
        showFleetBoard = false
        showBotsBoard = false
        showStart = true
    }
}

/// One question, one field. Project, place and model are already filled in and can be changed with one click.
struct StartPage: View {
    let worktree: WorktreeRecord
    @ObservedObject var workbench: WorkbenchState
    /// Sessions from the terminal, when nothing else is open here.
    var recent = false
    @ObservedObject private var task = NewTask.shared

    var body: some View {
        GeometryReader { geo in
            ScrollView {
                VStack(spacing: 22) {
                    GreetingLine().padding(.bottom, 4)
                    VStack(spacing: 14) {
                        StartProjects(worktree: worktree, workbench: workbench)
                        if let model = task.model, model.session.worktreeId == worktree.id {
                            StartComposer(model: model, worktree: worktree, workbench: workbench).id(model.session.id)
                        } else {
                            // Whatever the reason the field is missing, showing this gets it ready.
                            VStack(spacing: 10) {
                                if let problem = task.problem {
                                    Text(verbatim: problem).font(.callout).foregroundStyle(PelorusTheme.amber).textSelection(.enabled)
                                    Button("重试") { task.prepare(worktree) }
                                }
                            }
                            .frame(maxWidth: .infinity, minHeight: 80).padding(16).orkComposer()
                            .onAppear { task.prepare(worktree) }.id(worktree.id)
                        }
                        StartPlace(worktree: worktree, workbench: workbench)
                    }
                    if recent { LocalSessionList(worktree: worktree, leafId: workbench.focusedLeaf.id, workbench: workbench).padding(.top, 10) }
                }
                .frame(maxWidth: 680).padding(.horizontal, 28).padding(.vertical, 32)
                .frame(maxWidth: .infinity, minHeight: geo.size.height * 0.92)
            }
        }
        .background(PelorusTheme.canvas)
    }
}

/// A plain chat, or one of the projects.
private struct StartProjects: View {
    let worktree: WorktreeRecord
    @ObservedObject var workbench: WorkbenchState
    @EnvironmentObject private var chat: ChatStore

    var body: some View {
        let shown = NewTask.shown(workbench.projects, chosen: worktree.projectId)
        let rest = workbench.projects.filter { project in !shown.contains { $0.id == project.id } }
        ViewThatFits(in: .horizontal) {
            row(shown, rest)
            row(shown.filter { $0.id == worktree.projectId }, workbench.projects.filter { $0.id != worktree.projectId })
        }.font(.callout)
    }

    private func row(_ shown: [ProjectRecord], _ rest: [ProjectRecord]) -> some View {
        HStack(spacing: 8) {
            Button { workbench.openNewChat(chat: chat) } label: { Label("聊天", systemImage: "bubble.left").padding(.horizontal, 8).frame(height: 32).contentShape(Rectangle()) }
                .buttonStyle(.plain).foregroundStyle(PelorusTheme.subtle).help(Text("只聊天，不运行编程智能体"))
            PelorusTheme.border.frame(width: 1, height: 18)
            ForEach(shown) { project in chip(project) }
            if rest.isEmpty {
                Button { add() } label: { Label("添加项目", systemImage: "plus").padding(.horizontal, 8).frame(height: 32).contentShape(Rectangle()) }
                    .buttonStyle(.plain).foregroundStyle(PelorusTheme.subtle)
            } else {
                Menu {
                    ForEach(rest) { project in Button { choose(project) } label: { Text(verbatim: project.name) } }
                    Divider()
                    Button("添加项目…") { add() }
                } label: {
                    HStack(spacing: 5) { Text("另有 \(String(rest.count)) 个"); Image(systemName: "chevron.down").font(.caption2).accessibilityHidden(true) }
                        .padding(.horizontal, 8).frame(height: 32).contentShape(Rectangle())
                }.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().foregroundStyle(PelorusTheme.subtle)
            }
        }
    }

    private func chip(_ project: ProjectRecord) -> some View {
        let chosen = project.id == worktree.projectId
        return Button { choose(project) } label: {
            HStack(spacing: 7) {
                Image(systemName: "folder").foregroundStyle(chosen ? PelorusTheme.accentText : PelorusTheme.subtle)
                Text(verbatim: project.name).lineLimit(1).truncationMode(.middle).fontWeight(chosen ? .medium : .regular).frame(maxWidth: 130)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 11).frame(height: 32)
            .background(chosen ? PelorusTheme.navSelected : PelorusTheme.surface, in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(chosen ? PelorusTheme.accent.opacity(0.55) : PelorusTheme.border))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityAddTraits(chosen ? .isSelected : []).help(Text(verbatim: project.rootPath))
    }

    private func choose(_ project: ProjectRecord) {
        guard project.id != worktree.projectId, let tree = workbench.worktrees.first(where: { $0.projectId == project.id }) else { return }
        workbench.selectedWorktreeId = tree.id
        workbench.start()
    }

    private func add() { if workbench.pickAndAddProject() { workbench.start() } }
}

private struct StartComposer: View {
    @ObservedObject var model: AgentController
    let worktree: WorktreeRecord
    @ObservedObject var workbench: WorkbenchState
    @EnvironmentObject private var app: AppState
    @StateObject private var keys = ComposerKeys()
    @ObservedObject private var agents = AgentModels.shared
    @State private var picking = false
    @State private var dropping = false
    @FocusState private var focused: Bool
    private var provider: NativeAgent { model.session.provider }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            AgentComposerField(model: model, worktree: worktree, focused: $focused, keys: keys,
                               hint: provider == .claude ? "描述任务，/ 使用命令和技能，@ 引用文件，# 引用议题" : "描述任务，/ 使用技能，@ 引用文件，# 引用议题")
            if let warning = model.warning { Text(verbatim: warning).font(.caption).foregroundStyle(PelorusTheme.amber).textSelection(.enabled) }
            if !model.installed {
                HStack {
                    Text("还没有安装 \(provider.name)。").foregroundStyle(PelorusTheme.amber)
                    Button("去安装") { app.openSettings(.agents) }.buttonStyle(.plain).foregroundStyle(PelorusTheme.accentText)
                }.font(.caption)
            }
            HStack(spacing: 6) {
                Button { model.choose(root: worktree.path); focused = true } label: {
                    Image(systemName: "plus").font(.body.weight(.medium)).frame(width: 28, height: 28).contentShape(Rectangle())
                }.buttonStyle(.plain).disabled(!model.installed)
                    .help(Text("添加图片或文件。也可以拖入、粘贴，或输入 @ 引用文件。")).accessibilityLabel(Text("添加图片或文件"))
                if provider == .claude {
                    Button { model.setPlanning(model.session.planning != true); focused = true } label: {
                        ComposerLabel(title: "先做计划", icon: "list.bullet.clipboard", on: model.session.planning == true)
                    }.buttonStyle(.plain).disabled(!model.installed)
                        .help(Text("Claude 先读代码并给出计划，你同意后才动手。快捷键 ⇧⇥")).accessibilityLabel(Text("先做计划"))
                        .accessibilityAddTraits(model.session.planning == true ? .isSelected : [])
                }
                Spacer(minLength: 0)
                picker
                DictationButton { words in model.draft += (model.draft.isEmpty || model.draft.last?.isWhitespace == true ? "" : " ") + words }
                    .padding(.horizontal, 4)
                Button { model.send() } label: {
                    Image(systemName: "arrow.up").font(.body.weight(.semibold)).foregroundStyle(PelorusTheme.onAccent)
                        .frame(width: 31, height: 31).background(PelorusTheme.accent.opacity(ready ? 1 : 0.4), in: Circle())
                }.buttonStyle(.plain).disabled(!ready).accessibilityLabel(Text("发送"))
            }.font(.callout).foregroundStyle(PelorusTheme.subtle)
        }
        .padding(16).orkComposer()
        .overlay { if dropping { RoundedRectangle(cornerRadius: 19).stroke(PelorusTheme.accent, lineWidth: 2).allowsHitTesting(false) } }
        .onDrop(of: [.fileURL, .image], isTargeted: $dropping) { providers in
            guard model.installed else { return false }
            model.drop(providers, root: worktree.path)
            focused = true
            return true
        }
        .task {
            // After another project or agent is chosen, the old field first has to let go of the keyboard.
            for _ in 0..<10 where keys.editor == nil {
                focused = false
                await Task.yield()
                focused = true
                try? await Task.sleep(for: .milliseconds(50))
                if Task.isCancelled { return }
            }
        }
        .onChange(of: model.session.entries.isEmpty) { _, empty in if !empty { NewTask.shared.open(in: workbench) } }
    }

    private var ready: Bool { model.installed && !model.message.isEmpty }

    private var picker: some View {
        let session = model.session, selection = CLIChatModel.id(provider, session.model ?? "")
        return Button { picking.toggle() } label: {
            HStack(spacing: 6) {
                ProviderMark(name: provider.name, size: 15)
                Text(verbatim: session.model.map { CLIChatModel.model(selection)?.name ?? $0 } ?? provider.name).foregroundStyle(PelorusTheme.ink)
                    .frame(maxWidth: 190).truncationMode(.middle).fixedSize(horizontal: true, vertical: false)
                if session.effort != nil { Text(verbatim: CLIChatModel.effortName(session.effort)) }
                Image(systemName: "chevron.down").font(.caption2)
            }.lineLimit(1).padding(.horizontal, 8).frame(height: 28).contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(Text("选择智能体和模型")).accessibilityLabel(Text("选择智能体和模型"))
        .popover(isPresented: $picking, arrowEdge: .bottom) {
            ModelPickerPanel(selection: selection, reasoning: .constant("none"),
                             effort: Binding(get: { model.session.effort }, set: { model.setModel(model.session.model, effort: $0) }),
                             agentsOnly: true, pick: { NewTask.shared.choose($0) }, manage: {})
        }
    }
}

/// Where the work happens, and the other things one can open here.
private struct StartPlace: View {
    let worktree: WorktreeRecord
    @ObservedObject var workbench: WorkbenchState
    @State private var creating: NewWorkspaceModel?

    var body: some View {
        let project = workbench.projects.first { $0.id == worktree.projectId }
        HStack(spacing: 14) {
            Menu {
                Button("远程与设备…") { WindowOpener.open?(id: "remote") }
            } label: { label(Text("这台 Mac"), "desktopcomputer") }
            Menu {
                ForEach(workbench.worktrees.filter { $0.projectId == worktree.projectId }) { tree in
                    Toggle(isOn: Binding(get: { tree.id == worktree.id }, set: { _ in workbench.selectedWorktreeId = tree.id; workbench.start() })) { Text(verbatim: name(tree)) }
                }
                if let project {
                    Divider()
                    Button("新建工作区…") {
                        let model = NewWorkspaceModel(project: project, parent: worktree)
                        // The message is written here, so no conversation has to open there.
                        model.agent = nil
                        creating = model
                    }
                }
            } label: { label(Text(verbatim: name(worktree)), "arrow.triangle.branch") }
                .help(Text(verbatim: worktree.path)).accessibilityLabel(Text("工作区")).accessibilityValue(Text(verbatim: name(worktree)))
            Spacer(minLength: 8)
            icon("terminal", "终端") { workbench.openNewTerminal() }
            icon("globe", "浏览器") { workbench.openBrowserTab() }
            icon("clock.arrow.circlepath", "编程会话历史") { workbench.agentHistoryLeaf = workbench.focusedLeaf.id }
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .font(.callout).foregroundStyle(PelorusTheme.subtle).padding(.horizontal, 12)
        .sheet(item: $creating, onDismiss: { workbench.start() }) { NewWorkspaceSheet(model: $0) }
    }

    private func name(_ tree: WorktreeRecord) -> String { tree.branch ?? tree.displayName ?? tree.name }

    private func label(_ title: Text, _ symbol: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).accessibilityHidden(true)
            title.lineLimit(1).truncationMode(.middle).frame(maxWidth: 220).fixedSize(horizontal: true, vertical: false)
            Image(systemName: "chevron.down").font(.caption2).accessibilityHidden(true)
        }.frame(height: 26).contentShape(Rectangle())
    }

    private func icon(_ symbol: String, _ title: LocalizedStringKey, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).frame(width: 26, height: 26).contentShape(Rectangle()) }
            .help(Text(title)).accessibilityLabel(Text(title))
    }
}

extension NewWorkspaceModel: Identifiable {}
