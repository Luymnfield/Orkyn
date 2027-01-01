import SwiftUI
import ToolulaCore

/// Window-level controls stay available regardless of pane count.
struct WorkbenchCanvas: View {
    @ObservedObject var workbench: WorkbenchState
    @EnvironmentObject var app: AppState
    @EnvironmentObject var chat: ChatStore
    @EnvironmentObject var store: Store
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(spacing: 0) {
            switch app.section {
            case .workspace:
                if workbench.showTaskBoard {
                    centerTopHeader
                    TaskHubView(workbench: workbench)
                } else if workbench.showFleetBoard {
                    centerTopHeader
                    FleetBoardView(workbench: workbench)
                } else if workbench.showBotsBoard {
                    centerTopHeader
                    switch workbench.board {
                    case .team(.positions): PositionsView(workbench: workbench)
                    case .team(.bots): BotsBoardView(workbench: workbench)
                    default: TeamView(workbench: workbench)
                    }
                } else {
                    centerTopHeader
                    Group {
                        if let wt = workbench.selectedWorktree, workbench.showStart {
                            StartPage(worktree: wt, workbench: workbench)
                        } else if let wt = workbench.selectedWorktree {
                            SplitNodeView(node: workbench.mainLayout, worktree: wt, workbench: workbench)
                        } else {
                            emptyWorkbench
                        }
                    }
                }
            default:
                sectionTopHeader
                Group {
                    switch app.section {
                    case .workspace, .home: HomeView()
                    case .chat: ChatView()
                    case .photo: ContentView()
                    case .image: ImageView()
                    case .video: VideoView()
                    case .automation: AutomationView()
                    case .skills: SkillsView()
                    case .memory: MemoryView()
                    case .models: ModelsView()
                    case .music: MusicView()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onChange(of: workbench.floatingWindows, initial: true) { previous, windows in
            for id in windows where !previous.contains(id) || windows == previous {
                openWindow(id: "workspace-pane", value: id)
            }
        }
        .sheet(isPresented: Binding(get: { workbench.agentHistoryLeaf != nil }, set: {
            if !$0 { workbench.agentHistoryLeaf = nil }
        })) { AgentHistoryView(workbench: workbench) }
        .ignoresSafeArea(.container, edges: .top)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(PelorusTheme.canvas)
    }

    private var sectionTopHeader: some View {
        HStack(spacing: 8) {
            if !workbench.showSidebar {
                Button { workbench.showSidebar = true } label: {
                    Image(systemName: "sidebar.left")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .padding(.leading, 68)
                .accessibilityLabel(Text("显示左侧边栏"))
                .help(Text("显示左侧边栏"))
            }

            if app.section != .home && app.section != .chat && app.section != .automation {
                Button {
                    app.section = .home
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 10, weight: .semibold))
                        Text("工作室")
                            .font(.caption.weight(.medium))
                    }
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
            }

            if app.section == .chat {
                Label {
                    Text(verbatim: chat.current.flatMap { $0.title.isEmpty ? nil : $0.title } ?? String(localized: "对话"))
                        .lineLimit(1)
                } icon: { Image(systemName: app.section.icon) }
                .font(.callout.weight(.medium))
            } else if app.section != .home {
                Label(app.section.rawValue.locKey, systemImage: app.section.icon)
                    .font(.callout.weight(.medium))
            }

            Spacer(minLength: 8)

            if !workbench.showSidebar {
                Button {
                    app.section = .workspace
                    workbench.board = nil
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left.forwardslash.chevron.right")
                            .font(.system(size: 11, weight: .medium))
                        Text("返回工作区")
                            .font(.caption.weight(.medium))
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)
                    .background(PelorusTheme.surfaceMuted, in: Capsule())
                    .overlay(Capsule().stroke(PelorusTheme.border))
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()

            }
            if app.section == .chat {
                ComputerControlButton().labelStyle(.titleAndIcon).buttonStyle(.plain).font(TypeScale.caption.weight(.medium))
            }
            HStack(spacing: 12) {
                if !workbench.showSidebar {
                    TaskCenterButton()
                        .buttonStyle(.plain)
                        .labelStyle(.titleAndIcon)
                        .font(TypeScale.caption.weight(.medium))
                        .foregroundStyle(PelorusTheme.subtle)
                }
                AppearanceButton()
                    .buttonStyle(.plain)
                    .labelStyle(.iconOnly)
                    .foregroundStyle(.secondary)
            }
            .padding(.leading, 4)
        }
        .padding(.horizontal, 16)
        .frame(height: 44)
        .padding(.bottom, 2)
        .background(PelorusTheme.canvas)
    }

    private var centerTopHeader: some View {
        let leaf = workbench.focusedLeaf
        let activeTab = leaf.tabs.first(where: { $0.id == leaf.activeTabId }) ?? leaf.tabs.first
        let showTabStrip = workbench.isSinglePane && !leaf.tabs.isEmpty

        return HStack(spacing: 8) {
            if !workbench.showSidebar {
                Button { workbench.showSidebar = true } label: {
                    Image(systemName: "sidebar.left")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .padding(.leading, 68)
                .accessibilityLabel(Text("显示左侧边栏"))
                .help(Text("显示左侧边栏"))
            }

            if workbench.board != nil {
                if let page = workbench.teamPage {
                    Button { app.openTeam() } label: { Label("AI 团队", systemImage: "person.2") }
                        .buttonStyle(.plain)
                    if page != .overview {
                        Image(systemName: "chevron.right").font(.caption).accessibilityHidden(true)
                        Button(page.rawValue.locKey) { app.openTeam(page) }.buttonStyle(.plain)
                    }
                } else {
                    Button { app.openTasks() } label: { Label("任务", systemImage: "checklist") }
                        .buttonStyle(.plain)
                    if workbench.showFleetBoard {
                        Image(systemName: "chevron.right").font(.caption).accessibilityHidden(true)
                        Text("多助手分工")
                    }
                }
            } else if showTabStrip {
                TabStrip(leafId: leaf.id, tabs: leaf.tabs, active: workbench.showStart ? nil : activeTab?.id, workbench: workbench)
            } else {
                Text(verbatim: workbench.selectedWorktree?.name ?? String(localized: "工作台"))
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            if workbench.isSinglePane && workbench.selectedWorktree != nil && workbench.board == nil {
                HStack(spacing: 6) {
                    AddTabMenu(leafId: leaf.id, workbench: workbench)

                    Menu {
                        Button { workbench.splitLeaf(leaf.id, axis: .horizontal, chat: chat) } label: {
                            Label("左右分屏", systemImage: "rectangle.split.2x1")
                        }
                        Button { workbench.splitLeaf(leaf.id, axis: .vertical, chat: chat) } label: {
                            Label("上下分屏", systemImage: "rectangle.split.1x2")
                        }
                    } label: { Label("分屏", systemImage: "rectangle.split.2x1").labelStyle(.iconOnly).frame(width: 24, height: 24) }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help(Text("分屏"))
                }
            }

            if !workbench.inspectorVisible && workbench.selectedWorktree != nil {
                ForEach([WorkbenchState.InspectorTab.changes, .files, .terminal, .browser]) { tab in
                    Button { workbench.openInspector(tab) } label: {
                        Image(systemName: tab.icon).frame(width: 24, height: 24)
                    }.buttonStyle(.plain).foregroundStyle(PelorusTheme.subtle)
                        .accessibilityLabel(Text(tab.rawValue.locKey)).help(Text(tab.rawValue.locKey))
                }
                Button { workbench.toggleInspector() } label: {
                    Image(systemName: "sidebar.right")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .accessibilityLabel(Text("显示右侧检查器"))
                .help(Text("显示右侧检查器"))
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 44)
        .padding(.bottom, 2)
        .background(PelorusTheme.canvas)
    }

    private var emptyWorkbench: some View {
        VStack(spacing: 20) {
            OrkynWake().frame(height: 92)
            Text(verbatim: "Orkyn").font(TypeScale.greeting)
            Text("添加一个 Git 仓库或本地文件夹，在隔离的工作区里同时使用助手、终端、浏览器和修图工作室。")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 460)
            HStack(spacing: 12) {
                Button {
                    workbench.pickAndAddProject()
                } label: {
                    Label("添加项目", systemImage: "folder.badge.plus")
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .foregroundStyle(PelorusTheme.sendForeground)
                        .background(PelorusTheme.sendFill, in: RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)

                Button {
                    app.section = .home
                } label: {
                    Label("打开工作室", systemImage: "square.grid.2x2")
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .background(PelorusTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: 10))
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(PelorusTheme.border))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct SplitNodeView: View {
    let node: WorkspacePaneNode
    let worktree: WorktreeRecord
    @ObservedObject var workbench: WorkbenchState

    var body: some View {
        switch node {
        case .leaf(let id, let tabs, let activeTabId):
            LeafPaneView(leafId: id, tabs: tabs, activeTabId: activeTabId, worktree: worktree, workbench: workbench)
        case .split(let id, let axis, let ratio, let first, let second):
            ResizablePanes(horizontal: axis == .horizontal, ratio: ratio, save: {
                workbench.updateSplitRatio(id, ratio: $0)
            }) {
                SplitNodeView(node: first, worktree: worktree, workbench: workbench)
            } second: {
                SplitNodeView(node: second, worktree: worktree, workbench: workbench)
            }
        }
    }
}

private struct LeafPaneView: View {
    let leafId: UUID
    let tabs: [WorkspaceTab]
    let activeTabId: UUID?
    let worktree: WorktreeRecord
    @ObservedObject var workbench: WorkbenchState
    @EnvironmentObject var chat: ChatStore

    private var activeTab: WorkspaceTab? {
        tabs.first(where: { $0.id == activeTabId }) ?? tabs.first
    }

    private var isFocused: Bool {
        workbench.focusedLeafId == leafId
    }

    var body: some View {
        VStack(spacing: 0) {
            if !workbench.isSinglePane {
                splitPaneHeader
                Divider().hidden().overlay(PelorusTheme.border)
            }
            paneBody
                .modifier(PaneDropSurface(leaf: leafId, state: workbench))
                .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
        }
        .overlay(
            RoundedRectangle(cornerRadius: 0)
                .stroke(!workbench.isSinglePane && isFocused ? PelorusTheme.accent.opacity(0.45) : Color.clear, lineWidth: 1)
        )
        .contentShape(Rectangle())
        .onTapGesture {
            if workbench.focusedLeafId != leafId {
                workbench.focusedLeafId = leafId
            }
        }
    }

    private var splitPaneHeader: some View {
        HStack(spacing: 4) {
            TabStrip(leafId: leafId, tabs: tabs, active: activeTab?.id, workbench: workbench)
            AddTabMenu(leafId: leafId, workbench: workbench)

            Menu {
                Button("左右分屏") { workbench.splitLeaf(leafId, axis: .horizontal, chat: chat) }
                Button("上下分屏") { workbench.splitLeaf(leafId, axis: .vertical, chat: chat) }
                if let window = workbench.paneWindows[leafId] {
                    Button("移回主窗口") { workbench.attachWindow(window) }
                }
            } label: {
                Label("分屏", systemImage: "rectangle.split.2x1").labelStyle(.iconOnly)
                    .font(.caption)
                    .frame(width: 22, height: 22)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel(Text("分屏"))

            Button {
                workbench.closeLeaf(leafId)
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2)
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .accessibilityLabel(Text("关闭分屏"))
        }
        .padding(.vertical, 6)
        .padding(.trailing, 8)
        .frame(height: 36)
        .background(PelorusTheme.canvas)
    }

    @ViewBuilder
    private var paneBody: some View {
        if let tab = activeTab {
            switch tab.kind {
            case .agent(let id):
                NativeAgentView(id: id, worktree: worktree, workbench: workbench).id(id)
            case .chat(let conversationId):
                if chat.conversations.contains(where: { $0.id == conversationId }) {
                    ConversationView(conversationId: conversationId, inWorkbench: true, branchName: worktree.branch)
                } else {
                    paneEmpty
                }
            case .terminal(let handle):
                TerminalPaneView(handle: handle, worktree: worktree, workbench: workbench)
            case .browser(let pageId, let profileId, let url):
                EmbeddedBrowserView(
                    tabId: tab.id,
                    leafId: leafId,
                    pageId: pageId,
                    profileId: profileId,
                    initialURL: url,
                    workbench: workbench
                )
            case .linear:
                TaskWorkspace(tree: worktree, leaf: leafId, workbench: workbench).id(tab.id)
            case .github:
                GitHubWorkspace(tree: worktree, leaf: leafId, workbench: workbench,
                                model: workbench.githubModel(tab.id)).id(tab.id)
            case .diff(let path, let staged):
                DiffViewerView(worktree: worktree, filePath: path, staged: staged, leaf: leafId, workbench: workbench)
                    .id(tab.id)
            case .changes:
                AllChangesView(tree: worktree, leaf: leafId, workbench: workbench,
                               model: workbench.changesModel(tab.id, root: worktree.path)).id(tab.id)
            case .file(let path, let line):
                if WorkspacePreview.handles(path) {
                    WorkspacePreviewView(root: URL(fileURLWithPath: worktree.path), path: path, workbench: workbench)
                        .id(tab.id)
                } else {
                    FileViewerView(focusLine: line, leaf: leafId, workbench: workbench,
                        editor: EditorRegistry.shared.editor(tab: tab.id, tree: worktree.id,
                            root: URL(fileURLWithPath: worktree.path), path: path))
                        .id(tab.id)
                }
            case .studio(let kind):
                switch kind {
                case .photo: ContentView()
                case .image: ImageView()
                case .video: VideoView()
                }
            }
        } else {
            paneEmpty
        }
    }

    @ViewBuilder private var paneEmpty: some View {
        // Beside other panes there is only room for the short list. A window of another project must not take the message along.
        if workbench.isSinglePane, worktree.id == workbench.selectedWorktreeId { StartPage(worktree: worktree, workbench: workbench, recent: true) }
        else { ConversationLauncherFallback(worktree: worktree, leafId: leafId, workbench: workbench) }
    }
}

/// Sessions that were started in a terminal and can go on here.
struct LocalSessionList: View {
    let worktree: WorktreeRecord
    let leafId: UUID
    @ObservedObject var workbench: WorkbenchState

    var body: some View {
        let local = workbench.localSessions(for: worktree)
        if !local.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                Text("本机最近的会话").font(.caption.weight(.semibold)).foregroundStyle(PelorusTheme.subtle)
                    .padding(.horizontal, 10).padding(.bottom, 4)
                ForEach(local.prefix(5)) { item in
                    Button {
                        Task { await workbench.openLocalSession(item, from: worktree, inLeaf: leafId) }
                    } label: {
                        HStack(spacing: 8) {
                            ProviderMark(name: item.provider.name, size: 16)
                                .foregroundStyle(PelorusTheme.subtle)
                            Text(verbatim: item.title).lineLimit(1)
                            Spacer(minLength: 8)
                            if workbench.importingLocal == item.id {
                                ProgressView().controlSize(.mini)
                            } else {
                                Text(verbatim: item.provider.name).font(.caption).foregroundStyle(PelorusTheme.tertiary)
                            }
                        }
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(workbench.importingLocal != nil)
                }
            }
            .frame(maxWidth: 460)
            .padding(10)
            .background(PelorusTheme.surface, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(PelorusTheme.border))
        }
    }
}

/// Empty pane beside others.
struct ConversationLauncherFallback: View {
    let worktree: WorktreeRecord
    let leafId: UUID
    @ObservedObject var workbench: WorkbenchState
    @EnvironmentObject var chat: ChatStore

    var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                OrkynWake().frame(height: 66)
                Text(verbatim: worktree.displayName ?? worktree.name)
                    .font(TypeScale.greeting).lineLimit(1).truncationMode(.middle)
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3), spacing: 10) {
                    ForEach(AgentPreferences.ordered, id: \.self) { agent in
                        Button {
                            workbench.startAgent(agent, inLeaf: leafId)
                        } label: {
                            VStack(spacing: 10) {
                                ProviderMark(name: agent.name, size: 26)
                                Text(verbatim: agent.name).font(.body.weight(.medium))
                            }.frame(maxWidth: .infinity).padding(.vertical, 18)
                                .pelorusCard(cornerRadius: 14).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }
                HStack(spacing: 18) {
                    Button {
                        workbench.openNewChat(chat: chat, inLeaf: leafId)
                    } label: {
                        Label("新对话", systemImage: "bubble.left")
                    }
                    Button {
                        workbench.openNewTerminal(inLeaf: leafId)
                    } label: {
                        Label("终端", systemImage: "terminal")
                    }
                    Button {
                        workbench.openBrowserTab(inLeaf: leafId)
                    } label: {
                        Label("浏览器", systemImage: "globe")
                    }
                    Button {
                        workbench.agentHistoryLeaf = leafId
                    } label: {
                        Image(systemName: "clock.arrow.circlepath")
                    }.help(Text("编程会话历史")).accessibilityLabel(Text("编程会话历史"))
                }.buttonStyle(.plain).foregroundStyle(PelorusTheme.subtle)
                LocalSessionList(worktree: worktree, leafId: leafId, workbench: workbench)
                Text(verbatim: worktree.path)
                    .font(.caption.monospaced())
                    .foregroundStyle(.tertiary)
            }
            .padding(.vertical, 48).padding(.horizontal, 24).frame(maxWidth: 540)
            .frame(maxWidth: .infinity)
        }
    }
}

struct TabChip: View {
    let tab: WorkspaceTab
    let selected: Bool
    @ObservedObject private var editors = EditorRegistry.shared
    let onSelect: () -> Void
    let onClose: () -> Void
    @State private var hover = false

    private var icon: String {
        switch tab.kind {
        case .agent: return "chevron.left.forwardslash.chevron.right"
        case .chat: return "bubble.left"
        case .terminal: return "terminal"
        case .browser: return "globe"
        case .linear: return "checklist"
        case .github: return "point.3.connected.trianglepath.dotted"
        case .diff: return "doc.text.magnifyingglass"
        case .changes: return "rectangle.split.2x1"
        case .file: return "doc.text"
        case .studio(let kind):
            switch kind {
            case .photo: return "camera.filters"
            case .image: return "paintbrush.pointed"
            case .video: return "film"
            }
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            // A Button here takes the mouse press, so the tab can never be dragged.
            HStack(spacing: 4) {
                Image(systemName: editors.dirty.contains(tab.id) ? "circle.fill" : icon)
                    .font(.caption2)
                    .foregroundStyle(selected ? PelorusTheme.accentText : PelorusTheme.subtle)
                Text(verbatim: tab.title)
                    .font(.callout.weight(selected ? .medium : .regular))
                    .foregroundStyle(selected ? PelorusTheme.accentText : PelorusTheme.subtle)
                    .lineLimit(1)
                    .frame(maxWidth: 218, alignment: .leading)
                    .help(Text(verbatim: tab.title))
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: onSelect)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: tab.title))
            .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction(.default, onSelect)

            ZStack {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 14, height: 14)
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .accessibilityLabel(Text("关闭标签页"))
                .opacity(hover || selected ? 1 : 0)
                .allowsHitTesting(hover || selected)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(selected ? PelorusTheme.navSelected : (hover ? PelorusTheme.surfaceMuted : .clear))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(selected ? PelorusTheme.accent.opacity(0.12) : .clear)
        )
        .onHover { hover = $0 }
    }
}


private struct AddTabMenu: View {
    let leafId: UUID
    @ObservedObject var workbench: WorkbenchState
    @EnvironmentObject var chat: ChatStore

    var body: some View {
        Menu {
            Button { workbench.openNewChat(chat: chat, inLeaf: leafId) } label: {
                Label("新对话", systemImage: "bubble.left.and.text.bubble.right")
            }
            AgentMenuItems(workbench: workbench, leafId: leafId)
            Button { workbench.openTasks(inLeaf: leafId) } label: {
                Label("Linear、GitLab、Jira 任务", systemImage: "checklist")
            }
            if let tree = workbench.selectedWorktree, workbench.projects.contains(where: { $0.id == tree.projectId && $0.kind == .git }) {
                Button { workbench.openGitHub(inLeaf: leafId) } label: {
                    Label("GitHub", systemImage: "point.3.connected.trianglepath.dotted")
                }
            }
            Divider()
            Button { workbench.openNewTerminal(inLeaf: leafId) } label: {
                Label("终端", systemImage: "terminal")
            }
            Button { WindowOpener.open?(id: "remote") } label: {
                Label("远程与设备", systemImage: "network")
            }
            Button { workbench.openBrowserTab(inLeaf: leafId) } label: {
                Label("浏览器", systemImage: "globe")
            }
            Divider()
            Button { workbench.openStudioTab(.photo, inLeaf: leafId) } label: {
                Label("修图", systemImage: "camera.filters")
            }
            Button { workbench.openStudioTab(.image, inLeaf: leafId) } label: {
                Label("绘图", systemImage: "paintbrush.pointed")
            }
            Button { workbench.openStudioTab(.video, inLeaf: leafId) } label: {
                Label("视频", systemImage: "film")
            }
        } label: {
            Label("新建标签页", systemImage: "plus").labelStyle(.iconOnly)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 24)
        }
        .menuStyle(.borderlessButton).tint(PelorusTheme.ink)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(workbench.selectedWorktree == nil)
        .help(Text("新建标签页"))
    }
}

private struct TabStrip: View {
    let leafId: UUID
    let tabs: [WorkspaceTab]
    let active: UUID?
    @ObservedObject var workbench: WorkbenchState

    var body: some View {
        ScrollViewReader { reader in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(tabs) { tab in
                        let drag = WorkspaceDrag(tree: workbench.selectedWorktreeId ?? "", leaf: leafId, tab: tab.id)
                        TabChip(tab: displayTab(tab), selected: tab.id == active,
                                onSelect: { workbench.selectTab(tab.id, inLeaf: leafId) },
                                onClose: { workbench.closeTab(tab.id, inLeaf: leafId) })
                            .draggable(drag) { Text(verbatim: displayTab(tab).title).padding(8).background(.regularMaterial) }
                            .dropDestination(for: WorkspaceDrag.self) { items, _ in
                                guard let source = items.first else { return false }
                                return workbench.moveTab(source, to: leafId, edge: .center, before: tab.id)
                            }
                            .contextMenu {
                                Button("移到新窗口") { workbench.moveTab(drag, to: leafId, edge: .center, detach: true) }
                                if workbench.paneWindows[leafId] != nil {
                                    Button("移回主窗口") { workbench.moveTab(drag, to: workbench.mainLayout.firstLeafId, edge: .center) }
                                }
                                Button("左右分屏") { workbench.moveTab(drag, to: leafId, edge: .right) }.disabled(tabs.count < 2)
                                Button("上下分屏") { workbench.moveTab(drag, to: leafId, edge: .bottom) }.disabled(tabs.count < 2)
                            }
                            .id(tab.id)
                    }
                }
                .padding(.horizontal, 4)
            }
            .onChange(of: active, initial: true) { _, value in
                if let value { reader.scrollTo(value, anchor: .center) }
            }
            .onChange(of: tabs.map(\.id)) { _, _ in
                if let active { reader.scrollTo(active, anchor: .center) }
            }
        }
        if tabs.count > 1 {
            Menu {
                ForEach(tabs) { tab in
                    Button { workbench.selectTab(tab.id, inLeaf: leafId) } label: {
                        Label(displayTab(tab).title, systemImage: tab.id == active ? "checkmark" : "rectangle")
                    }
                }
            } label: { Image(systemName: "chevron.down").accessibilityLabel(Text("所有标签页")) }
            .menuStyle(.borderlessButton).tint(PelorusTheme.ink).menuIndicator(.hidden).fixedSize()
            .help(Text("所有标签页"))
        }
    }

    private func displayTab(_ tab: WorkspaceTab) -> WorkspaceTab {
        guard case .agent(let id) = tab.kind, let title = workbench.agentTitles[id] else { return tab }
        var result = tab
        result.title = title
        return result
    }
}
