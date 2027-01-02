import AppKit
import SwiftUI
import ToolulaCore

/// Shared navigation with a single context list for each destination.
struct WorkbenchSidebar: View {
    @ObservedObject var workbench: WorkbenchState
    @ObservedObject var positions = PositionCenter.shared
    @AppStorage("teamOpen") private var teamExpanded = false
    @ObservedObject var bots = BotOrchestrator.shared
    @ObservedObject var models = ModelManager.shared
    @Environment(\.taskHub) private var taskHub
    @EnvironmentObject var app: AppState
    @EnvironmentObject var chat: ChatStore

    @State private var newChildParent: WorktreeRecord?
    @State private var tidying: ProjectRecord?
    @State private var choosingAgent = false
    @State private var searchOpen = false
    @State private var codingSearch = false
    @State private var showOtherProjects = false

    var body: some View {
        VStack(spacing: 0) {
            sidebarTopHeader
                .task { workbench.refreshLocalSessions() }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    workbench.refreshLocalSessions()
                }
                .onChange(of: workbench.worktrees.map(\.path)) { _, _ in workbench.refreshLocalSessions(force: true) }
            modePicker
            primaryNavSection
            PelorusTheme.border.frame(height: 1).padding(.horizontal, 16).padding(.vertical, 8)
            if searchOpen {
                SidebarSearch(workbench: workbench, open: $searchOpen, codingOnly: codingSearch)
            } else {
                switch app.section {
                case .chat: ChatHistoryList()
                case .workspace: projectWorktreeList
                default: studioList
                }
            }
            PelorusTheme.border.frame(height: 1)
            sidebarFooter
        }
        .ignoresSafeArea(.container, edges: .top)
        .frame(minWidth: 260, idealWidth: 288, maxWidth: 360, maxHeight: .infinity)
        .background(PelorusTheme.sidebar)
        .onChange(of: app.section) { _, _ in searchOpen = false }
        .sheet(item: $newChildParent) { parent in
            if let project = workbench.projects.first(where: { $0.id == parent.projectId }) { NewWorkspaceSheet(project: project, parent: parent) }
        }
        .sheet(item: $tidying) { TidySheet(project: $0) }
    }

    // MARK: - Window controls

    @State private var trafficLightEndX: CGFloat = 62

    private var sidebarTopHeader: some View {
        HStack(spacing: 4) {
            Color.clear.frame(width: trafficLightEndX, height: 1)

            HStack(spacing: 2) {
                Button { workbench.showSidebar.toggle() } label: {
                    Image(systemName: "sidebar.left")
                        .font(.system(size: 13))
                        .foregroundStyle(PelorusTheme.subtle)
                        .frame(width: 20, height: 22)
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .accessibilityLabel(Text("显示或隐藏左侧边栏"))
                .help(Text("显示或隐藏左侧边栏"))

                if app.section == .workspace {
                    Button { workbench.goBack() } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(workbench.canGoBack ? .primary : .tertiary)
                            .frame(width: 16, height: 22)
                    }
                    .buttonStyle(.plain)
                    .disabled(!workbench.canGoBack)
                    .accessibilityLabel(Text("返回上一个工作区"))

                    Button { workbench.goForward() } label: {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(workbench.canGoForward ? .primary : .tertiary)
                            .frame(width: 16, height: 22)
                    }
                    .buttonStyle(.plain)
                    .disabled(!workbench.canGoForward)
                    .accessibilityLabel(Text("前进到下一个工作区"))
                }
            }

            Spacer(minLength: 4)

            Button { app.showPalette = true } label: {
                Image(systemName: "command").frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .foregroundStyle(PelorusTheme.subtle)
            .accessibilityLabel(Text("命令面板…")).help(Text("命令面板…"))
        }
        .padding(.trailing, 12)
        .frame(height: 40)
        .clipped()
        .padding(.bottom, 6)
        .background(TrafficLightMeasure { endX in
            let next = endX > 10 ? endX + 6 : 10
            if abs(trafficLightEndX - next) > 0.5 {
                trafficLightEndX = next
            }
        })
    }

    private var modePicker: some View {
        HStack(spacing: 2) {
            modeButton(.chat, "对话", icon: "bubble.left")
            modeButton(.workspace, "代码", icon: "chevron.left.forwardslash.chevron.right")
            modeButton(.home, "工具", icon: "square.grid.2x2")
        }
        .padding(4)
        .background(PelorusTheme.ink.opacity(0.055), in: RoundedRectangle(cornerRadius: 10))
        .padding(.horizontal, 12).padding(.bottom, 14)
    }

    private func modeButton(_ section: AppSection, _ title: LocalizedStringKey, icon: String) -> some View {
        let active = section == .home ? ![.workspace,.chat].contains(app.section) : app.section == section
        return Button {
            searchOpen = false
            workbench.board = nil
            app.section = section
        } label: {
            HStack(spacing: 5) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 5) {
                        Image(systemName: icon).font(.system(size: 12, weight: .medium))
                        Text(title)
                    }.fixedSize()
                    Text(title)
                }
            }
                .font(.note.weight(active ? .semibold : .regular))
                .lineLimit(1).minimumScaleFactor(0.75)
                .padding(.horizontal, 4)
                .foregroundStyle(active ? PelorusTheme.accentText : PelorusTheme.subtle)
                .frame(maxWidth: .infinity, minHeight: 30)
                .background(active ? PelorusTheme.surface : .clear, in: RoundedRectangle(cornerRadius: 8))
                .shadow(color: .black.opacity(active ? 0.06 : 0), radius: 2, y: 1)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private var primaryNavSection: some View {
        VStack(spacing: 2) {
            if app.section == .workspace || app.section == .chat {
                if app.section == .workspace {
                    HStack(spacing: 0) {
                        Button {
                            searchOpen = false
                            if workbench.selectedWorktree != nil || workbench.pickAndAddProject() { workbench.start() }
                        } label: {
                            HStack {
                                Image(systemName: "square.and.pencil")
                                Text("新建编程会话").fontWeight(.medium)
                                Spacer()
                            }.padding(.leading, 12).frame(height: 35).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        Button {
                            searchOpen = false
                            if workbench.selectedWorktree != nil || workbench.pickAndAddProject() { choosingAgent = true }
                        } label: { Image(systemName: "chevron.down").font(.small).frame(width: 34, height: 35).contentShape(Rectangle()) }
                            .buttonStyle(.plain).help(Text("直接打开某个智能体")).accessibilityLabel(Text("直接打开某个智能体"))
                    }
                        .foregroundStyle(PelorusTheme.onAccent)
                        .background(PelorusTheme.accent, in: RoundedRectangle(cornerRadius: 10))
                        .popover(isPresented: $choosingAgent, arrowEdge: .bottom) {
                            VStack(alignment: .leading, spacing: 3) {
                                if let wt = workbench.selectedWorktree {
                                    Label(wt.displayName ?? wt.name, systemImage: "folder").lineLimit(1)
                                        .font(.small).foregroundStyle(PelorusTheme.subtle).padding(8)
                                }
                                ForEach(AgentPreferences.offered, id: \.self) { agent in
                                    Button {
                                        choosingAgent = false
                                        workbench.startAgent(agent)
                                    } label: {
                                        HStack(spacing: 10) {
                                            ProviderMark(name: agent.name)
                                            Text(verbatim: agent.name)
                                            Spacer()
                                            Image(systemName: "arrow.up.right").font(.small).foregroundStyle(.secondary)
                                        }.padding(8).contentShape(Rectangle())
                                    }.buttonStyle(.plain)
                                }
                                if AgentPreferences.more {
                                    SidebarNavRow(icon: "plus", title: "添加更多 AI…") {
                                        choosingAgent = false
                                        app.openSettings(.agents)
                                    }
                                }
                                Divider()
                                if let tree = workbench.selectedWorktree {
                                    SidebarNavRow(icon: "arrow.triangle.branch", title: "新建工作区…") {
                                        choosingAgent = false
                                        newChildParent = tree
                                    }
                                }
                                SidebarNavRow(icon: "bubble.left", title: "新对话") {
                                    choosingAgent = false
                                    workbench.board = nil
                                    workbench.openNewChat(chat: chat)
                                }
                                SidebarNavRow(icon: "clock.arrow.circlepath", title: "编程会话历史") {
                                    choosingAgent = false
                                    workbench.agentHistoryLeaf = workbench.focusedLeaf.id
                                }
                            }.padding(8).frame(width: 232)
                        }
                } else {
                    Button {
                        searchOpen = false
                        app.newChat(chat)
                    } label: {
                        HStack(spacing: 9) {
                            Image(systemName: "square.and.pencil")
                            Text("新对话").fontWeight(.medium)
                            Spacer()
                            ShortcutText(.newChat).font(.note).opacity(0.8)
                        }
                        .padding(.horizontal, 12).frame(height: 35)
                        .foregroundStyle(PelorusTheme.onAccent)
                        .background(PelorusTheme.accent, in: RoundedRectangle(cornerRadius: 10))
                    }.buttonStyle(.plain)
                }
            }
            SidebarNavRow(icon: "magnifyingglass", title: "搜索", active: searchOpen) { codingSearch = false; searchOpen.toggle() }
            let workspace = app.section == .workspace
            let count = taskHub.attentionCount
            SidebarNavRow(icon: "checklist", title: "任务", badge: count > 0 ? String(count) : nil,
                          active: workspace && (workbench.showTaskBoard || workbench.showFleetBoard), mark: .tasks) {
                searchOpen = false
                app.openTasks()
            }
            SidebarNavRow(icon: "clock", title: "自动化", active: app.section == .automation, mark: .automation) {
                searchOpen = false
                app.section = .automation
            }
            HStack(spacing: 0) {
                SidebarNavRow(icon: "person.2", title: "AI 团队", active: workspace && workbench.showBotsBoard, mark: .team) {
                    searchOpen = false
                    app.openTeam()
                }
                Button { teamExpanded.toggle() } label: {
                    Image(systemName: teamExpanded ? "chevron.down" : "chevron.right")
                        .font(.small.weight(.medium)).frame(width: 30, height: 28).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel(Text(teamExpanded ? "收起 AI 团队" : "展开 AI 团队"))
            }
            .background(workspace && workbench.showBotsBoard ? PelorusTheme.navSelected : .clear, in: RoundedRectangle(cornerRadius: 10))
            if teamExpanded {
                VStack(spacing: 2) {
                    SidebarNavRow(icon: "person.text.rectangle", title: "岗位", badge: positions.positions.isEmpty ? nil : String(positions.positions.count),
                                  active: workspace && workbench.teamPage == .positions) {
                        searchOpen = false
                        app.openTeam(.positions)
                    }
                    SidebarNavRow(icon: "cpu", title: "Bots", badge: bots.bots.isEmpty ? nil : String(bots.bots.count),
                                  active: workspace && workbench.teamPage == .bots, mark: .bot) {
                        searchOpen = false
                        app.openTeam(.bots)
                    }
                }.padding(.leading, 7).overlay(alignment: .leading) { PelorusTheme.border.frame(width: 1) }.padding(.leading, 20)
            }
            if app.section == .chat {
                SidebarNavRow(icon: "folder.badge.plus", title: "添加项目") {
                    if workbench.pickAndAddProject() {
                        workbench.board = nil
                        app.section = .workspace
                    }
                }
            }
        }
        .padding(.horizontal, 12)
    }

    private var studioList: some View {
        ScrollView {
            VStack(spacing: 4) {
                if app.section == .automation {
                    AutomationList()
                    FineRule().padding(.vertical, 8)
                }
                ForEach(AppSection.tools) { item in
                    SidebarNavRow(icon: item.icon, title: item.rawValue.locKey, active: app.section == item) {
                        app.section = item
                    }
                }
                if app.section == .skills {
                    FineRule().padding(.vertical, 8)
                    SkillList()
                }
            }
            .padding(.horizontal, 12).padding(.bottom, 12)
        }
    }

    private var projectWorktreeList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text("工作区")
                        .font(.small.weight(.semibold))
                        .foregroundStyle(PelorusTheme.subtle)
                    Spacer()
                    Button {
                        workbench.pickAndAddProject()
                    } label: {
                        Image(systemName: "folder.badge.plus")
                            .font(.system(size: 11))
                            .foregroundStyle(PelorusTheme.subtle)
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                    .accessibilityLabel(Text("添加项目"))
                    .help(Text("添加项目"))
                }
                .padding(.horizontal, 6)

                if workbench.projects.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("还没有项目")
                            .font(.note.weight(.medium))
                        Button("添加项目") { workbench.pickAndAddProject() }
                            .buttonStyle(.link)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                } else {
                    // Keep work in progress visible even when its project isn't selected.
                    let running = Set(workbench.activeAgents.map(\.worktreeId))
                    let visible = Set(workbench.worktrees.filter {
                        $0.projectId == workbench.selectedWorktree?.projectId || running.contains($0.id)
                    }.map(\.projectId))
                    let others = workbench.projects.filter { !visible.contains($0.id) }
                    ForEach(workbench.projects.filter { visible.contains($0.id) }) { project in
                        ProjectTreeSection(
                            project: project,
                            workbench: workbench,
                            onNewChild: { wt in newChildParent = wt },
                            onTidy: { tidying = $0 }
                        )
                    }
                    if !others.isEmpty {
                        DisclosureGroup(isExpanded: $showOtherProjects) {
                            ForEach(others) { project in
                                ProjectTreeSection(project: project, workbench: workbench,
                                                   onNewChild: { newChildParent = $0 }, onTidy: { tidying = $0 })
                            }
                        } label: {
                            Text("其他项目").font(.small.weight(.medium)).foregroundStyle(PelorusTheme.subtle)
                        }
                    }
                }
                RecentSessionsSection(workbench: workbench) {
                    codingSearch = true
                    searchOpen = true
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 12)
        }
    }

    // MARK: - Account / Local AI Footer

    private var sidebarFooter: some View {
        let modelShort = models.model(models.chatModel)?.displayName ?? (models.chatModel.split(separator: "/").last.map(String.init) ?? models.chatModel)
        return HStack(spacing: 8) {
            Menu {
                Button { app.showPalette = true } label: { Label("命令面板…", systemImage: "magnifyingglass") }
                Button { app.section = .models } label: { Label("管理模型", systemImage: "cpu") }
                Button { app.section = .home } label: { Label("主页", systemImage: "house") }
                Divider()
                ForEach(AppAppearance.allCases) { ap in
                    Button(ap.title) { AppAppearance.apply(ap) }
                }
                Divider()
                Button { app.openSettings() } label: { Label("打开设置", systemImage: "gearshape") }
            } label: {
                HStack(spacing: 8) {
                    PelorusMark(size: 26)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(verbatim: "Orkyn")
                            .font(.note.weight(.medium))
                            .foregroundStyle(PelorusTheme.ink)
                            .lineLimit(1)
                        ModelAndMemory(model: modelShort)
                            .font(.tiny)
                            .foregroundStyle(PelorusTheme.subtle)
                            .lineLimit(1)
                    }
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton).tint(PelorusTheme.ink)
            .menuIndicator(.hidden)
            .help(Text("Orkyn · 本地 AI 与设置"))

            Spacer(minLength: 4)
            Button { app.openSettings() } label: {
                Image(systemName: "gearshape").font(.system(size: 15)).frame(width: 28, height: 28)
            }.buttonStyle(.plain).help(Text("打开设置")).accessibilityLabel(Text("打开设置"))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
}

/// On its own, so a new memory reading does not redraw the whole sidebar.
private struct ModelAndMemory: View {
    let model: String
    @ObservedObject private var info = SystemInfo.shared

    var body: some View {
        Text(verbatim: "\(model) · \(Int(info.usedGB.rounded()))/\(Int(info.totalGB.rounded())) GB")
    }
}

private struct SidebarNavRow: View {
    let icon: String
    let title: LocalizedStringKey
    var badge: String? = nil
    var active: Bool = false
    var mark: TeamMark.Kind? = nil
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            SidebarNavLabel(icon: icon, title: title, trailingBadge: badge, active: active, mark: mark)
                .background(
                    RoundedRectangle(cornerRadius: 10)
                        .fill(active ? PelorusTheme.navSelected : (hover ? PelorusTheme.navSelected.opacity(0.55) : .clear))
                )
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .accessibilityAddTraits(active ? .isSelected : [])
        .onHover { hover = $0 }
    }
}

private struct SidebarNavLabel: View {
    let icon: String
    let title: LocalizedStringKey
    var trailingBadge: String? = nil
    var active = false
    var mark: TeamMark.Kind? = nil

    var body: some View {
        HStack(spacing: 8) {
            Group {
                if let mark { TeamMark(kind: mark).frame(width: 17, height: 17) }
                else { Image(systemName: icon) }
            }
                .font(.system(size: 14, weight: active ? .semibold : .regular))
                .foregroundStyle(active ? PelorusTheme.accentText : PelorusTheme.subtle)
                .frame(width: 20)
            Text(title)
                .font(.base.weight(active ? .semibold : .regular))
                .foregroundStyle(active ? PelorusTheme.accentText : PelorusTheme.ink)
                .lineLimit(1)
            Spacer(minLength: 0)
            if let trailingBadge {
                Text(verbatim: trailingBadge)
                    .font(.tiny.weight(.medium))
                    .foregroundStyle(PelorusTheme.subtle)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(PelorusTheme.surface, in: RoundedRectangle(cornerRadius: 5))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .contentShape(Rectangle())
    }
}

private struct ProjectTreeSection: View {
    let project: ProjectRecord
    @ObservedObject var workbench: WorkbenchState
    let onNewChild: (WorktreeRecord) -> Void
    let onTidy: (ProjectRecord) -> Void
    var body: some View {
        ForEach(workbench.rootWorktrees(in: project.id)) { wt in
            WorktreeTreeRow(worktree: wt, project: project, depth: 0, workbench: workbench, onNewChild: onNewChild, onTidy: onTidy)
        }
    }
}

private struct WorktreeTreeRow: View {
    let worktree: WorktreeRecord
    let project: ProjectRecord
    let depth: Int
    @ObservedObject var workbench: WorkbenchState
    @EnvironmentObject var app: AppState
    @ObservedObject private var git = WorkspaceGitStatus.shared
    let onNewChild: (WorktreeRecord) -> Void
    let onTidy: (ProjectRecord) -> Void
    @State private var hover = false

    @State private var expanded = true
    private var selected: Bool {
        app.section == .workspace && workbench.selectedWorktreeId == worktree.id
    }

    private var pulls: [PullRequestStatus] { git.pulls[worktree.id] ?? [] }
    private var ports: [ListeningPort] { git.ports[worktree.id] ?? [] }
    /// The open workspace is read every 3 seconds, the others less often.
    private var changes: Int { selected ? workbench.changedFiles.count : git.facts[worktree.id]?.changes ?? 0 }

    private var leadIcon: String {
        if project.kind == .folder { return "folder" }
        return worktree.isMain ? "folder" : "arrow.triangle.branch"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 0) {
                Button {
                    expanded.toggle()
                } label: {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .medium)).foregroundStyle(PelorusTheme.subtle)
                        .frame(width: 16, height: 28).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel(Text(verbatim: worktree.name))
                HStack(spacing: 0) {
                    Button {
                        expanded = true
                        app.section = .workspace
                        workbench.board = nil
                        workbench.selectedWorktreeId = worktree.id
                        if worktree.unread {
                            workbench.toggleWorktreeUnread(worktree)
                        }
                    } label: {
                        HStack(spacing: 8) {
                            let tint = selected ? PelorusTheme.accentText : PelorusTheme.subtle
                            if worktree.isMain {
                                ProjectIcon(project: project, fallback: leadIcon, tint: tint)
                            } else {
                                Image(systemName: leadIcon).font(.system(size: 11)).foregroundStyle(tint).frame(width: 16)
                            }

                            Text(verbatim: worktree.displayName ?? worktree.name)
                                .font(.base.weight(selected ? .semibold : .medium))
                                .truncationMode(.middle)
                                .help(Text(verbatim: worktree.path))
                                .foregroundStyle(selected ? PelorusTheme.accentText : PelorusTheme.ink)
                                .lineLimit(1)

                            Spacer(minLength: 4)

                            if let facts = git.facts[worktree.id], facts.ahead + facts.behind > 0 {
                                let text = [facts.ahead > 0 ? "↑\(facts.ahead)" : nil, facts.behind > 0 ? "↓\(facts.behind)" : nil]
                                    .compactMap { $0 }.joined()
                                Text(verbatim: text)
                                    .font(.tiny.weight(.medium).monospaced())
                                    .foregroundStyle(PelorusTheme.subtle).fixedSize()
                                    .help(Text("\(facts.ahead) 个提交未推送，\(facts.behind) 个提交未拉取"))
                            }
                            if changes > 0 {
                                Text(verbatim: "+\(changes)")
                                    .font(.tiny.weight(.semibold).monospaced())
                                    .foregroundStyle(selected ? PelorusTheme.accentText : PelorusTheme.subtle).fixedSize()
                                    .help(Text("\(changes) 个文件有改动"))
                            }

                            if worktree.status == .working {
                                StatusDot(color: PelorusTheme.live, size: 6, pulsing: true).help(Text("进行中"))
                            } else if worktree.status == .blocked {
                                StatusDot(color: PelorusTheme.danger, size: 6).help(Text("受阻"))
                            } else if worktree.unread {
                                StatusDot(color: PelorusTheme.amber, size: 6).help(Text("有新内容"))
                            } else if worktree.status == .done {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(PelorusTheme.live)
                            }

                            if hover {
                                Button {
                                    onNewChild(worktree)
                                } label: {
                                    Image(systemName: "plus")
                                        .font(.tiny)
                                        .foregroundStyle(PelorusTheme.subtle)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(Text("新建子工作区"))
                                .help(Text("新建子工作区"))
                            }
                        }
                        .padding(.leading, CGFloat(6 + depth * 12))
                        .padding(.trailing, pulls.isEmpty && ports.isEmpty ? 12 : 4)
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                    .contextMenu {
                        if !pulls.isEmpty {
                            Menu("拉取请求") {
                                ForEach(pulls) { item in
                                    Button { NSWorkspace.shared.open(item.url) } label: { Text(verbatim: item.summary) }
                                }
                            }
                        }
                        if project.kind == .git {
                            Button("刷新 Git 状态") { Task { await git.refresh(workbench, now: true) } }
                        }
                        Button("新建工作区…") { onNewChild(worktree) }
                        Button("编程会话历史") {
                            workbench.board = nil
                            workbench.selectedWorktreeId = worktree.id
                            workbench.agentHistoryLeaf = workbench.focusedLeaf.id
                        }
                        if worktree.isMain, project.kind == .git { Button("清理工作区…") { onTidy(project) } }
                        Menu("状态") {
                            ForEach(WorkspaceStatus.allCases, id: \.self) { st in
                                Button(st.displayTitle) { workbench.setWorktreeStatus(worktree, status: st) }
                            }
                        }
                        Button(worktree.unread ? "标为已读" : "标为未读") {
                            workbench.toggleWorktreeUnread(worktree)
                        }
                        Button("在访达中显示") {
                            NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: worktree.path)
                        }
                        if !worktree.isMain {
                            Divider()
                            Button("移除工作区", role: .destructive) {
                                workbench.removeWorktree(worktree)
                            }
                        }
                    }
                    PortBadge(ports: ports)
                    PullRequestBadge(items: pulls)
                }
                .padding(.trailing, pulls.isEmpty && ports.isEmpty ? 0 : 8)
                .background(
                    RoundedRectangle(cornerRadius: 10)
                        .fill(hover ? PelorusTheme.ink.opacity(0.055) : .clear)
                )
                .onHover { hover = $0 }
            }
            if expanded {
                ForEach(workbench.activeAgents.filter { $0.worktreeId == worktree.id }) { job in
                    Button {
                        app.section = .workspace
                        workbench.selectedWorktreeId = worktree.id
                        workbench.openAgent(job.provider, id: job.id)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: job.manuallyPaused == true ? "pause.circle" : job.state.icon)
                                .foregroundStyle(job.state == .running && job.manuallyPaused != true ? PelorusTheme.live : PelorusTheme.subtle)
                                .frame(width: 14)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: job.title.isEmpty ? job.provider.name : job.title).fontWeight(.medium).lineLimit(1)
                                HStack(spacing: 4) {
                                    Text(verbatim: job.provider.name)
                                    Text(job.displayTitle).truncationMode(.middle)
                                }.font(.tiny).foregroundStyle(
                                    job.state == .waitingCredit || job.state == .awaitingApproval ? PelorusTheme.amber : PelorusTheme.subtle)
                            }
                            Spacer(minLength: 0)
                        }
                        .lineLimit(1).font(.note)
                        .padding(.leading, CGFloat(24 + depth * 12)).padding(.trailing, 12)
                        .padding(.vertical, 6).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(Text(verbatim: job.title))
                    .accessibilityHint(Text(verbatim: job.title))
                }

                ForEach(workbench.children(of: worktree.id, in: project.id)) { child in
                    WorktreeTreeRow(worktree: child, project: project, depth: depth + 1, workbench: workbench, onNewChild: onNewChild, onTidy: onTidy)
                }
            }
        }
    }
}

private struct RecentSessionsSection: View {
    @ObservedObject var workbench: WorkbenchState
    let showAll: () -> Void
    @State private var saved: [RecentSession] = []

    var body: some View {
        let active = workbench.activeAgents.map(\.id)
        let items = RecentSession.latest(local: RecentSession.local(in: workbench), saved: saved, active: Set(active))
        VStack(alignment: .leading, spacing: 6) {
            if !items.isEmpty {
                HStack {
                    Text("最近会话").font(.small.weight(.semibold)).foregroundStyle(PelorusTheme.subtle)
                    Spacer()
                    Button(action: showAll) {
                        HStack(spacing: 3) {
                            Text("全部会话")
                            Image(systemName: "chevron.right").font(.tiny).accessibilityHidden(true)
                        }
                        .frame(minHeight: 24).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).font(.small).foregroundStyle(PelorusTheme.accentText)
                }
                .padding(.horizontal, 6)
            }
            ForEach(items) { item in
                LocalSessionRow(item: item, importing: workbench.importingLocal == item.id,
                                active: workbench.focusedLeaf.tabs.contains {
                                    $0.id == workbench.focusedLeaf.activeTabId && $0.kind == .agent(sessionId: item.id)
                                }) {
                    item.open(in: workbench)
                }
                .contextMenu {
                    if let directory = item.external?.directory, item.tree == nil {
                        Button("添加为项目") { workbench.addProject(path: directory) }
                    }
                }
            }
        }
        .task(id: workbench.worktrees.map(\.id) + active.map(\.uuidString)) {
            let items = await RecentSession.history(in: workbench)
            if !Task.isCancelled { saved = items }
        }
    }
}

struct RecentSession: Identifiable, Sendable {
    let id: UUID
    let provider: NativeAgent
    let title: String
    let date: Date
    let external: ExternalAgentSession?
    let tree: WorktreeRecord?

    init(_ item: ExternalAgentSession, tree: WorktreeRecord?) {
        self.tree = tree
        id = item.id
        provider = item.provider
        title = item.title
        date = item.updatedAt
        external = item
    }

    init(_ item: AgentHistoryItem, tree: WorktreeRecord) {
        self.tree = tree
        id = item.id
        provider = item.provider
        title = item.title
        date = item.updatedAt
        external = nil
    }

    var folder: String {
        if let tree { return tree.displayName ?? tree.name }
        let path = external?.directory ?? ""
        let parts = path.components(separatedBy: "/.claude/worktrees/")
        if parts.count == 2 { return (parts[0] as NSString).lastPathComponent + " › " + parts[1] }
        return path == NSHomeDirectory() ? "~" : (path as NSString).lastPathComponent
    }

    @MainActor func open(in workbench: WorkbenchState) {
        if let external {
            Task { await workbench.openLocalSession(external, from: tree) }
        } else if let tree {
            workbench.selectedWorktreeId = tree.id
            workbench.openAgent(provider, id: id)
        }
    }

    @MainActor static func history(in workbench: WorkbenchState) async -> [Self] {
        let trees = workbench.worktrees
        guard let db = CoreBridge.shared.database else { return [] }
        return await Task.detached(priority: .utility) {
            trees.flatMap { tree in
                ((try? db.agentHistory(worktreeId: tree.id)) ?? []).map { RecentSession($0, tree: tree) }
            }
        }.value
    }

    @MainActor static func local(in workbench: WorkbenchState) -> [Self] {
        return workbench.worktrees.flatMap { tree in
            workbench.localSessions(for: tree).map { RecentSession($0, tree: tree) }
        } + workbench.unclaimedLocal.map { RecentSession($0, tree: nil) }
    }

    static func merged(local: [Self], saved: [Self]) -> [Self] {
        // Prefer the CLI record so opening an imported session refreshes its transcript.
        var seen = Set<UUID>()
        return (local + saved).filter { seen.insert($0.id).inserted }.sorted { $0.date > $1.date }
    }

    static func latest(local: [Self], saved: [Self], active: Set<UUID>) -> [Self] {
        let sessions = merged(local: local, saved: saved.filter { $0.title != $0.provider.name })
        return Array(sessions.lazy.filter { !active.contains($0.id) }.prefix(5))
    }

    func matches(_ query: String) -> Bool {
        query.isEmpty || [provider.name, title, folder, tree?.path ?? "", external?.directory ?? ""]
            .joined(separator: " ").localizedCaseInsensitiveContains(query)
    }
}

private struct LocalSessionRow: View {
    let item: RecentSession
    let importing: Bool
    var active = false
    let open: () -> Void
    @State private var hover = false
    @State private var showsChildren = false
    @State private var reading: LocalChild?

    private static let age: DateComponentsFormatter = {
        let f = DateComponentsFormatter()
        f.unitsStyle = .abbreviated
        f.allowedUnits = [.minute, .hour, .day, .weekOfMonth, .month, .year]
        f.maximumUnitCount = 1
        return f
    }()

    private var children: [LocalChild] { item.external?.children ?? [] }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            row
            if showsChildren {
                ForEach(children) { child in
                    Button { reading = child } label: {
                        Text(verbatim: child.title).font(.small).foregroundStyle(PelorusTheme.subtle).lineLimit(1)
                            .padding(.leading, 32).padding(.trailing, 10).padding(.vertical, 4)
                            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }.buttonStyle(.plain).help(Text(verbatim: child.title))
                }
            }
        }
        .sheet(item: $reading) { ChildTranscript(child: $0) }
    }

    private var row: some View {
        Button(action: open) {
            HStack(alignment: .top, spacing: 8) {
                ProviderMark(name: item.provider.name, size: 14).frame(height: 18)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(verbatim: item.title).font(.base).lineSpacing(2).lineLimit(2).multilineTextAlignment(.leading)
                            .foregroundStyle(active ? PelorusTheme.accentText : PelorusTheme.ink.opacity(0.9))
                            .fontWeight(active ? .semibold : .regular)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if importing {
                            ProgressView().controlSize(.mini)
                        } else {
                            (item.date.timeIntervalSinceNow > -60 ? Text("刚刚") : Text(verbatim: Self.age.string(from: -item.date.timeIntervalSinceNow) ?? ""))
                                .font(.small).foregroundStyle(PelorusTheme.tertiary).lineLimit(1).fixedSize()
                        }
                    }
                    Text(verbatim: item.folder).lineLimit(1).truncationMode(.middle)
                        .font(.small).foregroundStyle(PelorusTheme.subtle)
                        .padding(.trailing, children.isEmpty ? 0 : 52)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 9)
            .background(RoundedRectangle(cornerRadius: 10).fill(active ? PelorusTheme.navSelected : hover ? PelorusTheme.ink.opacity(0.05) : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(item.external == nil ? Text(verbatim: item.title) : Text("\(item.provider.name) 本机会话：\(item.title)。点一下导入并在代码页继续，原记录不会被修改。"))
        .accessibilityLabel(Text(verbatim: item.provider.name + " " + item.title))
        .overlay(alignment: .bottomTrailing) {
            if !children.isEmpty {
                Button { showsChildren.toggle() } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "arrow.turn.down.right")
                        Text(verbatim: String(children.count)).monospacedDigit()
                        Image(systemName: showsChildren ? "chevron.up" : "chevron.down").font(.system(size: 8, weight: .semibold))
                    }
                    .font(.tiny).foregroundStyle(PelorusTheme.subtle)
                    .padding(.horizontal, 10).padding(.top, 4).padding(.bottom, 9).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(Text("子对话与子任务（\(String(children.count))）")).accessibilityLabel(Text("子对话与子任务（\(String(children.count))）"))
            }
        }
        .onHover { hover = $0 }
    }
}

/// Measures the right edge of the window's native traffic-light buttons in contentView coordinates
/// so the sidebar collapse/history controls hug the green button snugly (or hug the left edge in fullscreen).
private struct TrafficLightMeasure: NSViewRepresentable {
    let onMeasure: (CGFloat) -> Void

    func makeNSView(context: Context) -> NSView {
        let v = NSView(frame: .zero)
        v.translatesAutoresizingMaskIntoConstraints = false
        return v
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            guard let window = nsView.window else { return }
            let isFullScreen = window.styleMask.contains(.fullScreen)
            guard !isFullScreen,
                  let zb = window.standardWindowButton(.zoomButton),
                  !zb.isHidden else {
                onMeasure(0)
                return
            }
            let rect = zb.convert(zb.bounds, to: window.contentView)
            onMeasure(max(0, rect.maxX))
        }
    }
}
