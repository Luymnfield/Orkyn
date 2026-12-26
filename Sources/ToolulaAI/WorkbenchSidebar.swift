import AppKit
import SwiftUI
import ToolulaCore

/// Shared navigation with a single context list for each destination.
struct WorkbenchSidebar: View {
    @ObservedObject var workbench: WorkbenchState
    @ObservedObject var fleet = FleetOrchestrator.shared
    @ObservedObject var bots = BotOrchestrator.shared
    @ObservedObject var models = ModelManager.shared
    @ObservedObject var github = GitHubMonitor.shared
    @EnvironmentObject var app: AppState
    @EnvironmentObject var chat: ChatStore
    @EnvironmentObject var automations: AutomationStore

    @State private var newChildParent: WorktreeRecord?
    @State private var tidying: ProjectRecord?
    @State private var choosingAgent = false
    @State private var searchOpen = false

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
                SidebarSearch(workbench: workbench, open: $searchOpen)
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
        .frame(minWidth: 246, idealWidth: 262, maxWidth: 326, maxHeight: .infinity)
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
        .padding(.horizontal, 12).padding(.bottom, 12)
    }

    private func modeButton(_ section: AppSection, _ title: LocalizedStringKey, icon: String) -> some View {
        let active = section == .home ? ![.workspace,.chat].contains(app.section) : app.section == section
        return Button {
            searchOpen = false
            workbench.showTaskBoard = false
            workbench.showFleetBoard = false
            workbench.showBotsBoard = false
            app.section = section
        } label: {
            HStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 12, weight: .medium))
                Text(title)
            }
                .font(.callout.weight(active ? .semibold : .regular))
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
                    Button {
                        searchOpen = false
                        if workbench.selectedWorktree != nil || workbench.pickAndAddProject() {
                            choosingAgent = true
                        }
                    } label: {
                        HStack {
                            Image(systemName: "square.and.pencil")
                            Text("新建编程会话").fontWeight(.medium)
                            Spacer()
                            Image(systemName: "chevron.down").font(.caption)
                        }
                        .padding(.horizontal, 12).frame(height: 35)
                        .foregroundStyle(PelorusTheme.onAccent)
                        .background(PelorusTheme.accent, in: RoundedRectangle(cornerRadius: 10))
                    }.buttonStyle(.plain)
                        .popover(isPresented: $choosingAgent, arrowEdge: .bottom) {
                            VStack(alignment: .leading, spacing: 3) {
                                if let wt = workbench.selectedWorktree {
                                    Label(wt.displayName ?? wt.name, systemImage: "folder").lineLimit(1)
                                        .font(.caption).foregroundStyle(PelorusTheme.subtle).padding(8)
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
                                            Image(systemName: "arrow.up.right").font(.caption).foregroundStyle(.secondary)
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
                                    app.newChat(chat)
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
                            ShortcutText(.newChat).font(.callout).opacity(0.8)
                        }
                        .padding(.horizontal, 12).frame(height: 35)
                        .foregroundStyle(PelorusTheme.onAccent)
                        .background(PelorusTheme.accent, in: RoundedRectangle(cornerRadius: 10))
                    }.buttonStyle(.plain)
                }
            }
            SidebarNavRow(icon: "magnifyingglass", title: "搜索", active: searchOpen) { searchOpen.toggle() }
            let pending =
                chat.approvals.count + (automations.approval == nil ? 0 : 1)
                + bots.pendingRequests.count + bots.unpublishedReplies + fleet.pendingRequests.count + workbench.agentReviews.count
                + github.pendingRepairs.count
                + workbench.waitingForCredit.count + bots.waitingCreditIDs.count
            if pending > 0 {
                SidebarNavRow(icon: "tray.full", title: "待处理", badge: String(pending)) { app.showRequests = true }
            }
            if app.section == .workspace {
                let count = fleet.activeWorkersCount + fleet.unresolvedMailboxCount
                let approvalsOnly = chat.approvals.count + (automations.approval == nil ? 0 : 1)
                    + bots.pendingRequests.count + bots.unpublishedReplies + fleet.pendingRequests.count
                    + workbench.agentReviews.count + github.pendingRepairs.count
                let hubCount = approvalsOnly + fleet.workers.filter { $0.status == .failed }.count
                    + fleet.checks.values.filter { [.conflict, .failed, .changesRequested, .error].contains($0.state) }.count
                let runningHub = workbench.activeAgents.filter { $0.state == .running }.count
                    + bots.runs.filter { $0.status == .running }.count
                let badge: String? = hubCount > 0 ? String(hubCount) : (runningHub > 0 ? String(runningHub) : nil)
                SidebarNavRow(
                    icon: "checklist", title: "任务看板", badge: badge, active: workbench.showTaskBoard
                ) {
                    searchOpen = false
                    workbench.showTaskBoard = true
                }
                HStack(spacing: 0) {
                    SidebarNavRow(
                        icon: "square.stack.3d.up", title: "分配台", badge: count > 0 ? String(count) : nil, active: workbench.showFleetBoard
                    ) {
                        searchOpen = false
                        workbench.showFleetBoard = true
                    }
                    SidebarNavRow(
                        icon: "person.text.rectangle", title: "岗位", badge: bots.activeBotCount > 0 ? String(bots.activeBotCount) : nil,
                        active: workbench.showBotsBoard
                    ) {
                        searchOpen = false
                        workbench.showBotsBoard = true
                    }
                }
            } else if app.section == .chat {
                SidebarNavRow(icon: "folder.badge.plus", title: "添加项目") {
                    if workbench.pickAndAddProject() {
                        workbench.showTaskBoard = false
                        workbench.showFleetBoard = false
                        workbench.showBotsBoard = false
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
                ForEach(AppSection.tools) { item in
                    SidebarNavRow(icon: item.icon, title: item.rawValue.locKey, active: app.section == item) {
                        app.section = item
                    }
                }
                if app.section == .automation || app.section == .skills {
                    FineRule().padding(.vertical, 8)
                    if app.section == .automation { AutomationList() } else { SkillList() }
                }
            }
            .padding(.horizontal, 12).padding(.bottom, 12)
        }
    }

    private var projectWorktreeList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("工作区")
                        .font(.caption.weight(.semibold))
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
                            .font(.callout.weight(.medium))
                        Button("添加项目") { workbench.pickAndAddProject() }
                            .buttonStyle(.link)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                } else {
                    ForEach(workbench.projects) { project in
                        ProjectTreeSection(
                            project: project,
                            workbench: workbench,
                            onNewChild: { wt in newChildParent = wt },
                            onTidy: { tidying = $0 }
                        )
                    }
                }
                if !workbench.unclaimedLocal.isEmpty {
                    UnclaimedSessionsSection(workbench: workbench)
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
                Button { app.showTasks.toggle() } label: { Label("任务中心", systemImage: "tray.and.arrow.down") }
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
                            .font(.callout.weight(.medium))
                            .foregroundStyle(PelorusTheme.ink)
                            .lineLimit(1)
                        ModelAndMemory(model: modelShort)
                            .font(.caption2)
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
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            SidebarNavLabel(icon: icon, title: title, trailingBadge: badge, active: active)
                .background(
                    RoundedRectangle(cornerRadius: 10)
                        .fill(active ? PelorusTheme.navSelected : (hover ? PelorusTheme.navSelected.opacity(0.55) : .clear))
                )
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .onHover { hover = $0 }
    }
}

private struct SidebarNavLabel: View {
    let icon: String
    let title: LocalizedStringKey
    var trailingBadge: String? = nil
    var active = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: active ? .semibold : .regular))
                .foregroundStyle(active ? PelorusTheme.accentText : PelorusTheme.subtle)
                .frame(width: 18)
            Text(title)
                .font(.body.weight(active ? .semibold : .regular))
                .foregroundStyle(active ? PelorusTheme.accentText : PelorusTheme.ink)
                .lineLimit(1)
            if let trailingBadge {
                Text(verbatim: trailingBadge)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(PelorusTheme.subtle)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(PelorusTheme.surface, in: RoundedRectangle(cornerRadius: 5))
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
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
    @State private var history: [AgentHistoryItem] = []

    private var recent: [RecentSession] {
        let local = workbench.localSessions(for: worktree)
        let excluded = Set(local.map(\.id) + workbench.activeAgents.map(\.id))
        let saved = history.filter { !excluded.contains($0.id) && $0.title != $0.provider.name }
        return (local.map(RecentSession.init) + saved.map(RecentSession.init)).sorted { $0.date > $1.date }
    }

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
                        workbench.showTaskBoard = false
                        workbench.showFleetBoard = false
                        workbench.showBotsBoard = false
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
                                .font(.body.weight(selected ? .semibold : .medium))
                                .truncationMode(.middle)
                                .help(Text(verbatim: worktree.path))
                                .foregroundStyle(selected ? PelorusTheme.accentText : PelorusTheme.ink)
                                .lineLimit(1)

                            Spacer(minLength: 4)

                            if let facts = git.facts[worktree.id], facts.ahead + facts.behind > 0 {
                                let text = [facts.ahead > 0 ? "↑\(facts.ahead)" : nil, facts.behind > 0 ? "↓\(facts.behind)" : nil]
                                    .compactMap { $0 }.joined()
                                Text(verbatim: text)
                                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                                    .foregroundStyle(PelorusTheme.subtle).fixedSize()
                                    .help(Text("\(facts.ahead) 个提交未推送，\(facts.behind) 个提交未拉取"))
                            }
                            if changes > 0 {
                                Text(verbatim: "+\(changes)")
                                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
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
                                        .font(.caption2)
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
                            Image(systemName: job.state.icon)
                                .foregroundStyle(job.state == .running ? PelorusTheme.live : PelorusTheme.subtle)
                                .frame(width: 14)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: job.title.isEmpty ? job.provider.name : job.title).fontWeight(.medium).lineLimit(1)
                                HStack(spacing: 4) {
                                    Text(verbatim: job.provider.name)
                                    Text(job.displayTitle).truncationMode(.middle)
                                }.font(.caption2).foregroundStyle(
                                    job.state == .waitingCredit || job.state == .awaitingApproval ? PelorusTheme.amber : PelorusTheme.subtle)
                            }
                            Spacer(minLength: 0)
                        }
                        .lineLimit(1).font(.caption)
                        .padding(.leading, CGFloat(24 + depth * 12)).padding(.trailing, 12)
                        .padding(.vertical, 4).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(Text(verbatim: job.title))
                    .accessibilityHint(Text(verbatim: job.title))
                }

                let sessions = recent
                ForEach(sessions.prefix(3)) { item in
                    LocalSessionRow(
                        item: item, depth: depth, importing: workbench.importingLocal == item.id,
                        active: selected
                            && workbench.focusedLeaf.tabs.contains {
                                $0.id == workbench.focusedLeaf.activeTabId && $0.kind == .agent(sessionId: item.id)
                            }
                    ) {
                        app.section = .workspace
                        if let external = item.external {
                            Task { await workbench.openLocalSession(external, from: worktree) }
                        } else {
                            workbench.selectedWorktreeId = worktree.id
                            workbench.openAgent(item.provider, id: item.id)
                        }
                    }
                }
                if sessions.count > 3 {
                    Button {
                        app.section = .workspace
                        workbench.showTaskBoard = false
                        workbench.showFleetBoard = false
                        workbench.showBotsBoard = false
                        workbench.selectedWorktreeId = worktree.id
                        workbench.agentHistoryLeaf = workbench.focusedLeafId ?? workbench.activeLayout.firstLeafId
                    } label: {
                        Text("全部 \(sessions.count) 个会话")
                            .font(.caption2).foregroundStyle(PelorusTheme.subtle)
                            .padding(.leading, CGFloat(42 + depth * 12)).padding(.vertical, 2)
                            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }

                ForEach(workbench.children(of: worktree.id, in: project.id)) { child in
                    WorktreeTreeRow(worktree: child, project: project, depth: depth + 1, workbench: workbench, onNewChild: onNewChild, onTidy: onTidy)
                }
            }
        }
        .task(id: workbench.activeAgents.filter { $0.worktreeId == worktree.id }.map(\.id)) {
            let id = worktree.id
            guard let db = CoreBridge.shared.database else { return }
            let items = await Task.detached(priority: .utility) { (try? db.agentHistory(worktreeId: id)) ?? [] }.value
            if !Task.isCancelled { history = items }
        }
    }
}

/// Local sessions in folders that are not projects yet. Clicking one adds its folder and continues there.
private struct UnclaimedSessionsSection: View {
    @ObservedObject var workbench: WorkbenchState
    @EnvironmentObject var app: AppState
    @State private var expanded = true
    @State private var showAll = false

    private struct Folder: Identifiable {
        let path: String
        var sessions: [ExternalAgentSession]
        var id: String { path }
        /// Claude Code worktrees read as `repo › worktree`.
        var title: String {
            let parts = path.components(separatedBy: "/.claude/worktrees/")
            if parts.count == 2 { return (parts[0] as NSString).lastPathComponent + " › " + parts[1] }
            return path == NSHomeDirectory() ? "~" : (path as NSString).lastPathComponent
        }
    }

    private var folders: [Folder] {
        var order: [String] = []
        var map: [String: [ExternalAgentSession]] = [:]
        for item in workbench.unclaimedLocal {
            if map[item.directory] == nil { order.append(item.directory) }
            map[item.directory, default: []].append(item)
        }
        return order.map { Folder(path: $0, sessions: map[$0] ?? []) }
    }

    var body: some View {
        let all = folders
        VStack(alignment: .leading, spacing: 2) {
            Button {
                withAnimation(.easeOut(duration: 0.12)) { expanded.toggle() }
            } label: {
                HStack(spacing: 4) {
                    Text("本机会话").font(.caption.weight(.medium)).foregroundStyle(PelorusTheme.subtle)
                    Text(verbatim: "\(workbench.unclaimedLocal.count)").font(.caption2).foregroundStyle(PelorusTheme.tertiary)
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold)).foregroundStyle(.tertiary)
                    Spacer()
                }
                .padding(.horizontal, 12).padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(Text("这台 Mac 上 Claude Code 和 Codex 的会话。点一下会把它的文件夹加为项目，导入会话并在代码页继续。"))
            if expanded {
                ForEach(showAll ? all : Array(all.prefix(6))) { folder in
                    HStack(spacing: 8) {
                        Image(systemName: "folder").font(.system(size: 11)).foregroundStyle(PelorusTheme.subtle).frame(width: 16)
                        Text(verbatim: folder.title).font(.callout).foregroundStyle(PelorusTheme.ink).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 4)
                        Button {
                            app.section = .workspace
                            workbench.addProject(path: folder.path)
                        } label: {
                            Image(systemName: "plus").font(.caption2).foregroundStyle(PelorusTheme.subtle)
                        }
                        .buttonStyle(.plain)
                        .help(Text("添加为项目"))
                        .accessibilityLabel(Text("添加为项目"))
                    }
                    .padding(.leading, 10).padding(.trailing, 12).padding(.vertical, 5)
                    .help(Text(verbatim: folder.path))
                    ForEach(folder.sessions.prefix(3)) { item in
                        LocalSessionRow(item: RecentSession(item), depth: 0, importing: workbench.importingLocal == item.id) {
                            app.section = .workspace
                            Task { await workbench.openLocalSession(item) }
                        }
                    }
                }
                if all.count > 6 {
                    Button(showAll ? "收起" : "显示全部 \(all.count) 个文件夹") { showAll.toggle() }
                        .buttonStyle(.plain).font(.caption2).foregroundStyle(PelorusTheme.subtle)
                        .padding(.leading, 34).padding(.vertical, 2)
                }
            }
        }
    }
}

private struct RecentSession: Identifiable {
    let id: UUID
    let provider: NativeAgent
    let title: String
    let date: Date
    let external: ExternalAgentSession?

    init(_ item: ExternalAgentSession) {
        id = item.id
        provider = item.provider
        title = item.title
        date = item.updatedAt
        external = item
    }

    init(_ item: AgentHistoryItem) {
        id = item.id
        provider = item.provider
        title = item.title
        date = item.updatedAt
        external = nil
    }
}

private struct LocalSessionRow: View {
    let item: RecentSession
    let depth: Int
    let importing: Bool
    var active = false
    let open: () -> Void
    @State private var hover = false

    private static let age: DateComponentsFormatter = {
        let f = DateComponentsFormatter()
        f.unitsStyle = .abbreviated
        f.allowedUnits = [.minute, .hour, .day, .weekOfMonth, .month, .year]
        f.maximumUnitCount = 1
        return f
    }()

    var body: some View {
        Button(action: open) {
            HStack(spacing: 6) {
                ProviderMark(name: item.provider.name, size: 13)
                Text(verbatim: item.title)
                    .lineLimit(1).truncationMode(.tail)
                    .foregroundStyle(active ? PelorusTheme.accentText : PelorusTheme.ink.opacity(0.85))
                    .fontWeight(active ? .semibold : .regular)
                Spacer(minLength: 4)
                if importing {
                    ProgressView().controlSize(.mini)
                } else {
                    (item.date.timeIntervalSinceNow > -60 ? Text("刚刚") : Text(verbatim: Self.age.string(from: -item.date.timeIntervalSinceNow) ?? ""))
                        .font(.caption2).foregroundStyle(PelorusTheme.tertiary).lineLimit(1)
                }
            }
            .font(.callout)
            .padding(.leading, CGFloat(22 + depth * 12)).padding(.trailing, 6)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 8).fill(active ? PelorusTheme.navSelected : hover ? PelorusTheme.ink.opacity(0.05) : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(item.external == nil ? Text(verbatim: item.title) : Text("\(item.provider.name) 本机会话：\(item.title)。点一下导入并在代码页继续，原记录不会被修改。"))
        .accessibilityLabel(Text(verbatim: item.provider.name + " " + item.title))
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
