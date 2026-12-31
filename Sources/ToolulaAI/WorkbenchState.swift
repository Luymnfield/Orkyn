import AppKit
import Foundation
import SwiftUI
import ToolulaCore

/// Drives the Orkyn Workspace/Worktree workbench state.
@MainActor
final class WorkbenchState: ObservableObject {
    static let shared = WorkbenchState()

    enum InspectorTab: String, CaseIterable, Identifiable {
        case fleet = "分配台"
        case changes = "更改"
        case browser = "浏览器"
        case files = "文件"
        case terminal = "终端"
        case usage = "模型与内存"
        case runtime = "运行"
        case context = "上下文"

        var id: String { rawValue }
        var icon: String {
            switch self {
            case .fleet: return "square.stack.3d.up"
            case .changes: return "arrow.triangle.branch"
            case .browser: return "globe"
            case .files: return "folder"
            case .terminal: return "terminal"
            case .usage: return "chart.bar"
            case .runtime: return "bolt.horizontal.circle"
            case .context: return "text.alignleft"
            }
        }
        @MainActor var shortcutHint: String { MenuAction(rawValue: rawValue).map(ShortcutStore.shared.keys) ?? "" }
        /// Ordered items displayed in Claude-style right utility launcher (workspace tools; Fleet & Bots live in the primary left nav).
        static let launcherItems: [InspectorTab] = [.changes, .files, .terminal, .browser, .runtime, .context]
    }

    /// The page for a new conversation. Whatever else is opened closes it; see `start()`.
    @Published var showStart = false
    private func leaveStart() { if showStart { showStart = false } }
    @Published var showTaskBoard: Bool = false {
        didSet { leaveStart(); if showTaskBoard { showFleetBoard = false; showBotsBoard = false } }
    }
    @Published var showFleetBoard: Bool = false {
        didSet { leaveStart(); if showFleetBoard { showBotsBoard = false; showTaskBoard = false } }
    }
    @Published var showPositions = true
    @Published var showBotsBoard: Bool = false {
        didSet { leaveStart(); if showBotsBoard { showFleetBoard = false; showTaskBoard = false } }
    }
    @Published var projects: [ProjectRecord] = []
    @Published var worktrees: [WorktreeRecord] = []
    @Published var selectedWorktreeId: String? {
        didSet {
            if oldValue != selectedWorktreeId {
                restorePanes(selectedWorktreeId)
                gitSnapshot = nil
                gitError = nil
                changedFiles = []
                fileSearch = nil
                showIgnoredFiles = false
            }
            UserDefaults.standard.set(selectedWorktreeId, forKey: "selectedWorktreeId")
            if !navigatingHistory, let id = selectedWorktreeId {
                recordHistory(id)
            }
            refreshActiveContext()
        }
    }
    @Published var layouts: [String: WorkspacePaneNode] = [:]
    @Published var paneWindows: [UUID: UUID] = [:]
    @Published var focusedLeafId: UUID? {
        didSet {
            if let tree = selectedWorktreeId {
                UserDefaults.standard.set(focusedLeafId?.uuidString, forKey: "paneFocus." + tree)
            }
        }
    }
    @Published var agentHistoryLeaf: UUID?
    @Published var agentTitles: [UUID: String] = [:]
    /// Claude Code and Codex sessions on this Mac, keyed by the standardized project folder that owns them.
    @Published var localSessions: [String: [ExternalAgentSession]] = [:]
    /// Local sessions whose folder is not a project yet, newest first.
    @Published var unclaimedLocal: [ExternalAgentSession] = []
    @Published var importingLocal: UUID?
    private var localScan: Task<Void, Never>?
    private var localScanned = Date.distantPast
    @Published private(set) var activeAgents: [AgentRuntime.Active] = []

    @Published private(set) var agentReviews: [AgentRuntime.Review] = []
    @Published var reviewError: String?

    func decide(_ item: AgentRuntime.Review, allow: Bool, answer: String? = nil) {
        guard let database = CoreBridge.shared.database else { return }
        let runtime = AgentRuntime(store: database)
        do {
            try runtime.decide(item.id, allow: allow, answer: answer)
            reviewError = nil
        } catch { reviewError = error.localizedDescription }
        reloadReviews()
    }

    // A synchronous refresh can finish while the background observer is still reading.
    private var agentRefreshRevision = 0

    private func publishAgents(_ jobs: [AgentRuntime.Active], _ requests: [AgentRuntime.Review]) {
        if requests != agentReviews { agentReviews = requests }
        if jobs != activeAgents {
            activeAgents = jobs
            if !GitHubMonitor.shared.repairs.isEmpty { GitHubMonitor.shared.reloadRepairs() }
        }
    }

    func reloadReviews() {
        guard let database = CoreBridge.shared.database else { return }
        let runtime = AgentRuntime(store: database)
        do {
            let jobs = try runtime.active()
            let requests = try runtime.reviews()
            agentRefreshRevision &+= 1
            publishAgents(jobs, requests)
        } catch { lastError = error.localizedDescription }
    }

    func refreshFleetState() {
        guard let db = CoreBridge.shared.database else { return }
        do {
            reloadReviews()
            worktrees = try db.listWorktrees()
        } catch { lastError = error.localizedDescription }
    }

    func observeAgents() async {
        guard let database = CoreBridge.shared.database else { return }
        let runtime = AgentRuntime(store: database)
        while !Task.isCancelled {
            do {
                let revision = agentRefreshRevision
                let ids = AgentWorkspace.shared.openSessionIDs
                let (jobs, requests, versions) = try await Task.detached(priority: .utility) {
                    try runtime.resumeQueue()
                    try WorkspaceManager(store: database).resumeFleet()
                    var versions = [UUID: Double]()
                    for id in ids {
                        let row = try database.db.query("SELECT updated_at FROM agent_sessions WHERE id=?", [.text(id.uuidString)]).first
                        versions[id] = row?.double("updated_at")
                    }
                    return try (runtime.active(), runtime.reviews(), versions)
                }.value
                AgentWorkspace.shared.refreshExternalTurns(versions)
                if revision == agentRefreshRevision { publishAgents(jobs, requests) }
            } catch {
                if lastError != error.localizedDescription { lastError = error.localizedDescription }
            }
            // Nothing at work and Orkyn in the background: look less often.
            let quiet = activeAgents.isEmpty && agentReviews.isEmpty && !NSApplication.shared.isActive
            try? await Task.sleep(for: .seconds(quiet ? 3 : 1))
        }
    }
    @Published var showSidebar: Bool = UserDefaults.standard.object(forKey: "workbenchSidebar") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showSidebar, forKey: "workbenchSidebar") }
    }
    @Published var showInspector: Bool = UserDefaults.standard.object(forKey: "workbenchInspector") as? Bool ?? false {
        didSet { UserDefaults.standard.set(showInspector, forKey: "workbenchInspector") }
    }
    @Published var revealInspector = false

    var studioTabActive: Bool {
        let leaf = focusedLeaf
        guard let tab = leaf.tabs.first(where: { $0.id == leaf.activeTabId }) ?? leaf.tabs.first else { return false }
        if case .studio = tab.kind { return true }
        return false
    }

    var inspectorVisible: Bool {
        if revealInspector { return true }
        return showInspector && selectedWorktree != nil && !showTaskBoard && !showFleetBoard && !showBotsBoard && !showStart
            && !studioTabActive && isSinglePane
    }

    func toggleInspector() {
        let next = !inspectorVisible
        if !isSinglePane || studioTabActive || showTaskBoard || showFleetBoard || showBotsBoard || showStart || selectedWorktree == nil {
            revealInspector = next
        } else {
            revealInspector = false
            showInspector = next
        }
    }

    @Published var inspectorTab: InspectorTab = .changes
    /// Defaults to `.changes` for immediate Git diff/file/terminal visibility; `nil` shows overview launcher.
    @Published var inspectorPanel: InspectorTab? = WorkbenchState.savedPanel {
        didSet { if oldValue != inspectorPanel { UserDefaults.standard.set(inspectorPanel?.rawValue ?? "", forKey: "inspectorPanel") } }
    }
    private static var savedPanel: InspectorTab? {
        guard let saved = UserDefaults.standard.string(forKey: "inspectorPanel") else { return .changes }
        return saved.isEmpty ? nil : InspectorTab(rawValue: saved) ?? .changes
    }
    @Published var fileSearch: FileSearchMode?
    @Published var showIgnoredFiles = false
    @Published var gitSnapshot: GitSnapshot?
    @Published var gitError: String?
    @Published var gitRevision = UUID()
    @Published var gitBusy = false
    @Published var gitMessages: [String: String] = [:]
    /// Notes on changed lines that no agent has been given yet, by workspace.
    @Published var reviewNotes: [String: [ReviewNote]] = [:]
    private var metricsRequest = UUID()
    @Published var changedFiles: [ChangedFile] = []
    @Published var listeningPorts: [ListeningPort] = []
    @Published var terminals: [TerminalInfo] = []
    @Published var browserProfiles: [BrowserProfile] = []
    @Published var searchQuery: String = ""
    @Published var searchHits: [SearchHit] = []
    @Published var lastError: String?
    @Published var coreStatus: CoreStatusReport?

    private var history: [String] = []
    private var historyIndex: Int = -1
    private var navigatingHistory = false
    private var refreshTimer: Timer?

    private init() {
        reload()
        forgetClosedTabs()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tick()
            }
        }
    }

    private var ticks = 0

    /// Every 3 seconds. In the background with no agent at work, Git is read every 15 seconds; ports are looked up less often still.
    private func tick() {
        ticks += 1
        if ticks % 5 == 0 { Task.detached(priority: .utility) { TerminalManager.shared.save() } }
        let watched = NSApplication.shared.isActive || !activeAgents.isEmpty
        guard watched || ticks % 5 == 0 else { return }
        refreshRuntimeMetrics(ports: ticks % 5 == 0)
    }

    /// Publishing an unchanged value would still redraw every view that observes this object.
    private func update<T: Equatable>(_ path: ReferenceWritableKeyPath<WorkbenchState, T>, _ value: T) {
        if self[keyPath: path] != value { self[keyPath: path] = value }
    }

    var selectedWorktree: WorktreeRecord? {
        guard let id = selectedWorktreeId else { return nil }
        return worktrees.first { $0.id == id }
    }

    var activeLayout: WorkspacePaneNode {
        guard let wid = selectedWorktreeId else { return .emptyLeaf() }
        return layouts[wid] ?? .emptyLeaf()
    }

    var isSinglePane: Bool {
        if case .leaf = activeLayout { return true }
        return false
    }

    var focusedLeaf: (id: UUID, tabs: [WorkspaceTab], activeTabId: UUID?) {
        let layout = activeLayout
        let target = focusedLeafId.flatMap { layout.containsLeaf($0) ? $0 : nil } ?? layout.firstLeafId
        if let found = findLeaf(in: layout, id: target) { return found }
        return (target, [], nil)
    }

    private func findLeaf(in node: WorkspacePaneNode, id: UUID) -> (UUID, [WorkspaceTab], UUID?)? {
        switch node {
        case .leaf(let lid, let tabs, let active):
            return lid == id ? (lid, tabs, active) : nil
        case .split(_, _, _, let first, let second):
            return findLeaf(in: first, id: id) ?? findLeaf(in: second, id: id)
        }
    }

    var canGoBack: Bool { historyIndex > 0 }
    var canGoForward: Bool { historyIndex >= 0 && historyIndex + 1 < history.count }

    func goBack() {
        guard canGoBack else { return }
        historyIndex -= 1
        navigatingHistory = true
        leaveStart()
        selectedWorktreeId = history[historyIndex]
        navigatingHistory = false
    }

    func goForward() {
        guard canGoForward else { return }
        historyIndex += 1
        navigatingHistory = true
        leaveStart()
        selectedWorktreeId = history[historyIndex]
        navigatingHistory = false
    }

    private func recordHistory(_ id: String) {
        if historyIndex >= 0 && historyIndex < history.count && history[historyIndex] == id { return }
        if historyIndex + 1 < history.count {
            history.removeSubrange((historyIndex + 1)...)
        }
        history.append(id)
        historyIndex = history.count - 1
    }

    func worktrees(for projectId: String) -> [WorktreeRecord] {
        worktrees.filter { $0.projectId == projectId }
    }

    func children(of worktreeId: String, in projectId: String) -> [WorktreeRecord] {
        worktrees.filter { $0.projectId == projectId && $0.parentWorktreeId == worktreeId }
    }

    func rootWorktrees(in projectId: String) -> [WorktreeRecord] {
        let projectSet = Set(worktrees.filter { $0.projectId == projectId }.map(\.id))
        return worktrees.filter {
            $0.projectId == projectId && ($0.parentWorktreeId == nil || !projectSet.contains($0.parentWorktreeId!))
        }
    }

    // MARK: - Reload & Persistence

    func reload(chat _: ChatStore? = nil) {
        guard let db = CoreBridge.shared.database, let mgr = CoreBridge.shared.workspaces else { return }
        do {
            projects = try mgr.listProjects()
            worktrees = try mgr.listWorktrees()
            browserProfiles = try db.listBrowserProfiles()
            if selectedWorktreeId == nil || !worktrees.contains(where: { $0.id == selectedWorktreeId }) {
                let saved = UserDefaults.standard.string(forKey: "selectedWorktreeId")
                selectedWorktreeId = worktrees.first(where: { $0.id == saved })?.id ?? worktrees.first?.id
            }
            for wt in worktrees where layouts[wt.id] == nil {
                if let stored = try db.loadLayout(forWorktreeId: wt.id) {
                    layouts[wt.id] = sanitizeLayout(stored)
                }
            }
            refreshActiveContext()
        } catch {
            lastError = error.localizedDescription
        }
    }

    private func sanitizeLayout(_ node: WorkspacePaneNode) -> WorkspacePaneNode {
        // A terminal comes back when its tab is shown. Those that a bot or a fleet drove are not saved and go.
        switch node {
        case .leaf(let id, let tabs, let active):
            let kept = tabs.filter { tab in
                if case .terminal(let handle) = tab.kind {
                    return TerminalManager.shared.session(handle: handle) != nil || (RestoreStore.enabled && RestoreStore.shared.hasTerminal(handle))
                }
                return true
            }
            let nextActive = kept.contains(where: { $0.id == active }) ? active : kept.first?.id
            return .leaf(id: id, tabs: kept, activeTabId: nextActive)
        case .split(let id, let axis, let ratio, let first, let second):
            return .split(id: id, axis: axis, ratio: ratio, first: sanitizeLayout(first), second: sanitizeLayout(second))
        }
    }

    /// Once per launch. Without every layout it is not known what may go.
    private func forgetClosedTabs() {
        guard let db = CoreBridge.shared.database, !worktrees.isEmpty else { return }
        var names = Set<String>()
        do { for tree in worktrees { names.formUnion(try db.loadLayout(forWorktreeId: tree.id)?.savedNames ?? []) } } catch { return }
        RestoreStore.shared.prune(keeping: names)
    }

    /// The terminal of a tab from before the restart.
    func restoreTerminal(_ handle: String, in tree: WorktreeRecord) -> TerminalSession? {
        do {
            let session = try TerminalManager.shared.restore(handle: handle, in: tree.path) { date in
                TerminalSurface.divider + String(localized: "以上是重新打开 Orkyn 前的内容，\(date.formatted(date: .abbreviated, time: .shortened))") + " ──"
            }
            if tree.id == selectedWorktreeId { terminals = TerminalManager.shared.list(worktreeId: tree.id) }
            return session
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    func refreshActiveContext() {
        guard let wt = selectedWorktree else {
            changedFiles = []
            listeningPorts = []
            terminals = []
            return
        }
        if layouts[wt.id] == nil, let stored = try? CoreBridge.shared.database?.loadLayout(forWorktreeId: wt.id) {
            layouts[wt.id] = sanitizeLayout(stored)
        }
        if layouts[wt.id] == nil {
            layouts[wt.id] = .emptyLeaf()
        }
        if let currentLayout = layouts[wt.id], (focusedLeafId == nil || !currentLayout.containsLeaf(focusedLeafId!)) {
            focusedLeafId = currentLayout.firstLeafId
        }
        refreshRuntimeMetrics()
    }

    func refreshRuntimeMetrics(ports lookUpPorts: Bool = true) {
        guard let wt = selectedWorktree else { return }
        update(\.terminals, TerminalManager.shared.list(worktreeId: wt.id))
        let wtId = wt.id
        let request = UUID()
        metricsRequest = request
        let isGit = projects.first(where: { $0.id == wt.projectId })?.kind == .git
        let wtPath = wt.path
        let mgr = CoreBridge.shared.workspaces
        let db = CoreBridge.shared.database
        let layout = CoreBridge.shared.layout
        Task.detached(priority: .utility) {
            let result = Result<GitSnapshot?, Error> { isGit ? try mgr?.gitSnapshot(wt) : nil }
            let ports = !lookUpPorts ? nil : TerminalManager.shared.detectListeningPorts(worktreeId: wtId, worktreePath: wtPath)
            let status = try? db?.statusReport(layout: layout)
            await MainActor.run {
                guard self.selectedWorktreeId == wtId, self.metricsRequest == request else { return }
                switch result {
                case .success(let snapshot):
                    self.update(\.gitError, nil)
                    self.update(\.gitSnapshot, snapshot)
                    self.update(\.changedFiles, snapshot?.files ?? [])
                    if let snapshot, let index = self.worktrees.firstIndex(where: { $0.id == wtId }),
                       self.worktrees[index].branch != snapshot.branch {
                        self.worktrees[index].branch = snapshot.branch
                        self.gitRevision = UUID()
                    }
                case .failure(let error):
                    self.update(\.gitSnapshot, nil)
                    self.update(\.changedFiles, [])
                    self.update(\.gitError, error.localizedDescription)
                }
                if let ports { self.update(\.listeningPorts, ports) }
                self.update(\.terminals, TerminalManager.shared.list(worktreeId: wtId))
                if let status { self.update(\.coreStatus, status) }
            }
        }
    }

    func openInspector(_ tab: InspectorTab) {
        if tab == .terminal, terminals.isEmpty, let wt = selectedWorktree {
            _ = try? TerminalManager.shared.createSession(worktreeId: wt.id, workDir: wt.path, title: "zsh", keeps: true)
            terminals = TerminalManager.shared.list(worktreeId: wt.id)
        }
        inspectorTab = tab
        inspectorPanel = tab
        if !inspectorVisible { toggleInspector() }
    }

    // MARK: - Project & Worktree Actions

    @discardableResult
    func pickAndAddProject() -> Bool {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "添加项目")
        guard panel.runModal() == .OK, let url = panel.url else { return false }
        addProject(path: url.path)
        return lastError == nil && selectedWorktree != nil
    }

    func addProject(path: String, kind: ProjectKind? = nil) {
        guard let mgr = CoreBridge.shared.workspaces else { return }
        do {
            let proj = try mgr.addProject(path: path, kind: kind)
            reload()
            if let mainWT = worktrees.first(where: { $0.projectId == proj.id }) {
                selectedWorktreeId = mainWT.id
            }
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    func setWorktreeStatus(_ wt: WorktreeRecord, status: WorkspaceStatus) {
        guard let mgr = CoreBridge.shared.workspaces else { return }
        do {
            _ = try mgr.setWorktree(selector: "id:\(wt.id)", status: status)
            reload()
        } catch {
            lastError = error.localizedDescription
        }
    }

    func setWorktreeComment(_ wt: WorktreeRecord, comment: String) {
        guard let mgr = CoreBridge.shared.workspaces else { return }
        do {
            _ = try mgr.setWorktree(selector: "id:\(wt.id)", comment: comment)
            reload()
        } catch {
            lastError = error.localizedDescription
        }
    }

    func toggleWorktreeUnread(_ wt: WorktreeRecord) {
        guard let mgr = CoreBridge.shared.workspaces else { return }
        do {
            _ = try mgr.setWorktree(selector: "id:\(wt.id)", unread: !wt.unread)
            reload()
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// The folder goes. Conversations move to the main workspace, and commits stay on the branch.
    func removeWorktree(_ wt: WorktreeRecord) {
        guard let mgr = CoreBridge.shared.workspaces else { return }
        Task {
            do {
                try await Task.detached { try mgr.mayClose(wt) }.value
                guard EditorRegistry.shared.closeTree(wt.id) else {
                    lastError = String(localized: "工作区中有未保存的文件，请先保存或关闭文件。")
                    return
                }
                TerminalManager.shared.closeAll(worktreeId: wt.id)
                try await Task.detached { try mgr.close(wt) }.value
                AgentWorkspace.shared.close(in: wt.id)
                forget(wt.id)
                reload()
                lastError = nil
            } catch { lastError = error.localizedDescription }
        }
    }

    func forget(_ tree: String) { layouts[tree] = nil }

    // MARK: - Search

    func requestFileSearch(_ mode: FileSearchMode) {
        guard selectedWorktree != nil || pickAndAddProject() else { return }
        fileSearch = mode
    }

    func runSearch(_ query: String) {
        searchQuery = query
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let db = CoreBridge.shared.database else {
            searchHits = []
            return
        }
        searchHits = (try? db.searchMessages(query: trimmed, limit: 30)) ?? []
    }

    // MARK: - Tab & Split Pane Operations

    private func targetLeafId(preferred: UUID?) -> UUID {
        let layout = activeLayout
        if let preferred, layout.containsLeaf(preferred) { return preferred }
        if let focusedLeafId, layout.containsLeaf(focusedLeafId) { return focusedLeafId }
        return layout.firstLeafId
    }

    func updateActiveLayout(_ transform: (WorkspacePaneNode) -> WorkspacePaneNode) {
        guard let wid = selectedWorktreeId else { return }
        let updated = transform(layouts[wid] ?? .emptyLeaf())
        layouts[wid] = updated
        persistPanes(updated)
        if let focused = focusedLeafId, !updated.containsLeaf(focused) {
            focusedLeafId = updated.firstLeafId
        }
        try? CoreBridge.shared.database?.saveLayout(updated, forWorktreeId: wid)
    }

    func openTab(_ tab: WorkspaceTab, inLeaf preferredLeaf: UUID? = nil) {
        leaveStart()
        let leafId = targetLeafId(preferred: preferredLeaf)
        focusedLeafId = leafId
        updateActiveLayout { node in
            node.updatingLeaf(leafId) { id, tabs, _ in
                if let existing = tabs.first(where: { $0.kind == tab.kind }) {
                    return .leaf(id: id, tabs: tabs, activeTabId: existing.id)
                }
                return .leaf(id: id, tabs: tabs + [tab], activeTabId: tab.id)
            }
        }
    }

    func openAgent(_ provider: NativeAgent, id: UUID? = nil, inLeaf leaf: UUID? = nil, draft: String? = nil, transfer: FleetTransfer? = nil) {
        guard let wt = selectedWorktree, let db = CoreBridge.shared.database else { return }
        do {
            let sessionID: UUID
            if let id {
                sessionID = id
            } else {
                let session = AgentSession(worktreeId: wt.id, provider: provider)
                try db.saveAgentSession(session)
                sessionID = session.id
            }
            showTaskBoard = false
            showFleetBoard = false
            showBotsBoard = false
            if let draft, let controller = try AgentWorkspace.shared.controller(id: sessionID, worktree: wt) {
                if let transfer { controller.pendingTransfer = transfer }
                controller.load(draft)
            }
            let kind = WorkspaceTabKind.agent(sessionId: sessionID)
            if let (leafID, tabID) = activeLayout.agentTab(sessionID) {
                selectTab(tabID, inLeaf: leafID)
            } else {
                openTab(WorkspaceTab(title: provider.name, kind: kind), inLeaf: leaf)
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    private static func folder(_ path: String) -> String { URL(fileURLWithPath: path).standardizedFileURL.path }

    /// Local CLI sessions for this worktree that Orkyn is not already running.
    func localSessions(for worktree: WorktreeRecord) -> [ExternalAgentSession] {
        let running = Set(activeAgents.map(\.id))
        return (localSessions[Self.folder(worktree.path)] ?? []).filter { !running.contains($0.id) }
    }

    /// Reads local transcripts in the background. Reading only touches the start and end of each file.
    func refreshLocalSessions(force: Bool = false) {
        guard localScan == nil, force || Date().timeIntervalSince(localScanned) > 20,
              let db = CoreBridge.shared.database else { return }
        let paths = worktrees.map(\.path)
        let layout = CoreBridge.shared.layout
        localScanned = Date()
        localScan = Task {
            let (groups, unclaimed) = await Task.detached(priority: .utility) {
                let all = ExternalSessions.all(store: db, layout: layout)
                let targets = Set(paths.map { URL(fileURLWithPath: $0).standardizedFileURL.path })
                // App data and temporary folders are not projects.
                let skipped = [FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library").path + "/",
                               "/tmp/", "/private/", "/var/", "/Volumes/"]
                let unclaimed = all.filter { item in
                    !item.directory.isEmpty && !skipped.contains { (item.directory + "/").hasPrefix($0) }
                        && ExternalSessions.owner(of: item.directory, among: targets) == nil
                        && FileManager.default.fileExists(atPath: item.directory)
                }
                return (ExternalSessions.group(all, by: paths), unclaimed)
            }.value
            localSessions = groups
            unclaimedLocal = unclaimed
            localScan = nil
            if paths != worktrees.map(\.path) { refreshLocalSessions(force: true) }
        }
    }

    /// Imports a local session and continues it in its own folder. A folder that no longer exists continues in `worktree`.
    func openLocalSession(_ item: ExternalAgentSession, from worktree: WorktreeRecord? = nil, inLeaf leaf: UUID? = nil) async {
        guard importingLocal == nil, let db = CoreBridge.shared.database else { return }
        var target = worktree
        let dir = item.directory
        if !dir.isEmpty, worktree.map({ Self.folder(dir) != Self.folder($0.path) }) ?? true, FileManager.default.fileExists(atPath: dir) {
            if worktrees.first(where: { Self.folder($0.path) == Self.folder(dir) }) == nil {
                addProject(path: dir, kind: Self.folder(dir) == Self.folder(NSHomeDirectory()) ? .folder : nil)
            }
            if let own = worktrees.first(where: { Self.folder($0.path) == Self.folder(dir) }) { target = own }
        }
        guard let target else {
            lastError = String(localized: "这个会话的文件夹已经不存在：\(dir)")
            return
        }
        selectedWorktreeId = target.id
        showTaskBoard = false
        showFleetBoard = false
        showBotsBoard = false
        importingLocal = item.id
        defer { importingLocal = nil }
        let tree = target
        let layout = CoreBridge.shared.layout
        do {
            let session = try await Task.detached {
                try ExternalSessions.importSession(item, worktree: tree, into: db, layout: layout)
            }.value
            // Drop a cached, closed conversation so the refreshed transcript shows. Never touch an open tab.
            if !hasAgentTab(session.id) { AgentWorkspace.shared.close(session.id) }
            openAgent(item.provider, id: session.id, inLeaf: leaf)
            refreshLocalSessions(force: true)
        } catch {
            lastError = error.localizedDescription
        }
    }

    func openNewChat(chat: ChatStore, inLeaf preferredLeaf: UUID? = nil) {
        guard let wt = selectedWorktree else { return }
        var conv = Conversation(model: CLIChatModel.defaultChatModel, effort: CLIChatModel.defaultEffort)
        conv.workDir = wt.path
        conv.title = wt.displayName ?? wt.name
        chat.conversations.insert(conv, at: 0)
        chat.selected = conv.id
        chat.save()
        openTab(WorkspaceTab(title: conv.title, kind: .chat(conversationId: conv.id)), inLeaf: preferredLeaf)
    }

    func openExistingChat(_ conv: Conversation, chat: ChatStore, inLeaf preferredLeaf: UUID? = nil) {
        chat.selected = conv.id
        let title = conv.title.isEmpty ? String(localized: "新对话") : conv.title
        openTab(WorkspaceTab(title: title, kind: .chat(conversationId: conv.id)), inLeaf: preferredLeaf)
    }

    func openSSH(_ profile: SSHWorkspace, forwards: [SSHWorkspace.Forward] = []) throws {
        guard let wt = selectedWorktree else { throw AgentRunError.wrongSession }
        let suffix = forwards.isEmpty ? "" : " · " + forwards.map { "localhost:\($0.local)" }.joined(separator: ", ")
        let title = "SSH · " + profile.destination + suffix
        let session = try TerminalManager.shared.createSession(worktreeId: wt.id, workDir: wt.path,
            title: title, shell: "/usr/bin/ssh", arguments: profile.arguments(forwards: forwards),
            keeps: true, again: (["ssh"] + profile.arguments(forwards: forwards)).map(\.shellQuoted).joined(separator: " "))
        terminals = TerminalManager.shared.list(worktreeId: wt.id)
        showTaskBoard = false
        showFleetBoard = false
        showBotsBoard = false
        openTab(WorkspaceTab(title: title, kind: .terminal(handle: session.handle)))
    }

    func openNewTerminal(command: String? = nil, title: String = "zsh", folder: String = "", inLeaf preferredLeaf: UUID? = nil) {
        guard let wt = selectedWorktree else { return }
        do {
            let session = try TerminalManager.shared.createSession(
                worktreeId: wt.id,
                workDir: folder.isEmpty ? wt.path : wt.path + "/" + folder,
                title: title,
                command: command,
                keeps: true
            )
            terminals = TerminalManager.shared.list(worktreeId: wt.id)
            openTab(WorkspaceTab(title: title, kind: .terminal(handle: session.handle)), inLeaf: preferredLeaf)
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    func openBrowserTab(url: String = "https://www.google.com", profileId: String = "default", inLeaf preferredLeaf: UUID? = nil) {
        let pageId = "page_" + UUID().uuidString.prefix(8).lowercased()
        let title = URL(string: url)?.host ?? String(localized: "浏览器")
        openTab(WorkspaceTab(title: title, kind: .browser(pageId: pageId, profileId: profileId, url: url)), inLeaf: preferredLeaf)
    }

    private var githubModels: [UUID: GitHubWorkspaceModel] = [:]
    func githubModel(_ tab: UUID) -> GitHubWorkspaceModel {
        if let model = githubModels[tab] { return model }
        let model = GitHubWorkspaceModel()
        githubModels[tab] = model
        return model
    }

    private var changesModels: [UUID: AllChangesModel] = [:]
    func changesModel(_ tab: UUID, root: String) -> AllChangesModel {
        if let model = changesModels[tab] { return model }
        let model = AllChangesModel(root: root)
        changesModels[tab] = model
        return model
    }

    func openAllChanges(_ scope: GitScope? = nil) {
        guard let tree = selectedWorktree else { return }
        showTaskBoard = false
        showFleetBoard = false
        showBotsBoard = false
        openTab(WorkspaceTab(title: String(localized: "全部改动"), kind: .changes))
        if let scope, let tab = focusedLeaf.activeTabId { changesModel(tab, root: tree.path).scope = scope }
    }

    /// Open tabs follow a file that was renamed or moved, and close when it is gone. The caller has made sure that nothing is unsaved.
    func filesMoved(_ path: String, to target: String?) {
        let gone = activeLayout.tabs(at: path)
        guard !gone.isEmpty, EditorRegistry.shared.close(gone) else { return }
        updateActiveLayout { $0.moving(path, to: target) }
    }

    func openTasks(inLeaf preferredLeaf: UUID? = nil) {
        showTaskBoard = false
        showFleetBoard = false
        showBotsBoard = false
        openTab(WorkspaceTab(title: String(localized: "任务"), kind: .linear), inLeaf: preferredLeaf)
    }

    func openTaskDraft(_ issue: TaskIssue, provider: NativeAgent, tree: WorktreeRecord, leaf: UUID) {
        guard selectedWorktreeId == tree.id, let store = CoreBridge.shared.database else { return }
        do {
            let session = try store.newTaskSession(issue, worktree: tree.id, provider: provider)
            openAgent(provider, id: session.id, inLeaf: leaf, draft: issue.draft)
        } catch { lastError = error.localizedDescription }
    }

    func openGitHub(inLeaf preferredLeaf: UUID? = nil) {
        showTaskBoard = false
        showFleetBoard = false
        showBotsBoard = false
        openTab(WorkspaceTab(title: "GitHub", kind: .github), inLeaf: preferredLeaf)
    }

    func openDiffTab(path: String, staged: Bool = false, inLeaf preferredLeaf: UUID? = nil) {
        let name = (path as NSString).lastPathComponent
        openTab(WorkspaceTab(title: name + (staged ? " (Index)" : " (Diff)"), kind: .diff(path: path, staged: staged)), inLeaf: preferredLeaf)
    }

    @Published private(set) var fileNavigation: (tab: UUID, token: UUID)?

    func openFileTab(path: String, line: Int? = nil, inLeaf preferredLeaf: UUID? = nil) {
        guard selectedWorktree != nil else { return }
        showTaskBoard = false
        showFleetBoard = false
        showBotsBoard = false
        let leaf = targetLeafId(preferred: preferredLeaf)
        focusedLeafId = leaf
        updateActiveLayout { $0.openingFile(path, line: line, in: leaf) }
        if let tab = focusedLeaf.activeTabId { fileNavigation = (tab, UUID()) }
    }

    func openStudioTab(_ kind: StudioEmbedKind, inLeaf preferredLeaf: UUID? = nil) {
        let title: String
        switch kind {
        case .photo: title = String(localized: "修图")
        case .image: title = String(localized: "绘图")
        case .video: title = String(localized: "视频")
        }
        openTab(WorkspaceTab(title: title, kind: .studio(kind)), inLeaf: preferredLeaf)
    }

    func selectTab(_ tabId: UUID, inLeaf leafId: UUID) {
        leaveStart()
        focusedLeafId = leafId
        updateActiveLayout { node in
            node.updatingLeaf(leafId) { id, tabs, _ in
                .leaf(id: id, tabs: tabs, activeTabId: tabId)
            }
        }
    }

    func updateBrowserURL(tabId: UUID, inLeaf leafId: UUID, url: String, title: String? = nil) {
        updateActiveLayout { node in
            node.updatingLeaf(leafId) { id, tabs, active in
                let nextTabs = tabs.map { tab -> WorkspaceTab in
                    guard tab.id == tabId, case .browser(let pageId, let profileId, _) = tab.kind else { return tab }
                    var copy = tab
                    copy.kind = .browser(pageId: pageId, profileId: profileId, url: url)
                    if let title, !title.isEmpty { copy.title = title }
                    return copy
                }
                return .leaf(id: id, tabs: nextTabs, activeTabId: active)
            }
        }
    }

    private var closedChats = ClosedChats()

    func reopenChat() -> Bool {
        guard let tree = selectedWorktreeId else { return false }
        while let entry = closedChats.pop(in: tree) {
            switch entry.tab.kind {
            case .chat(let id):
                guard AppDelegate.current?.chat?.conversations.contains(where: { $0.id == id }) == true else { continue }
            case .agent(let id):
                guard (try? CoreBridge.shared.database?.agentSession(id: id, worktreeId: tree)) != nil else { continue }
            default: continue
            }
            showTaskBoard = false
            showFleetBoard = false
            showBotsBoard = false
            if let existing = activeLayout.location(of: entry.tab.kind) {
                selectTab(existing.tab, inLeaf: existing.leaf)
            } else {
                openTab(entry.tab, inLeaf: entry.leaf)
            }
            return true
        }
        return false
    }

    func closeTab(_ tabId: UUID, inLeaf leafId: UUID) {
        guard EditorRegistry.shared.close([tabId]) else { return }
        if let tab = findLeaf(in: activeLayout, id: leafId)?.1.first(where: { $0.id == tabId }) {
            closedChats.record([tab], leaf: leafId, worktree: selectedWorktreeId)
        }
        githubModels[tabId] = nil
        changesModels[tabId] = nil
        updateActiveLayout { node in
            node.updatingLeaf(leafId) { id, tabs, active in
                if let closing = tabs.first(where: { $0.id == tabId }),
                   case .terminal(let handle) = closing.kind {
                    TerminalManager.shared.closeSession(handle: handle)
                }
                if let closing = tabs.first(where: { $0.id == tabId }), case .browser(let page, _, _) = closing.kind { RestoreStore.shared.remove(page) }
                if let closing = tabs.first(where: { $0.id == tabId }), case .agent(let id) = closing.kind {
                    AgentWorkspace.shared.close(id)
                }
                let remaining = tabs.filter { $0.id != tabId }
                let nextActive = (active == tabId) ? remaining.last?.id : active
                return .leaf(id: id, tabs: remaining, activeTabId: nextActive)
            }
        }
        refreshRuntimeMetrics()
    }

    func splitLeaf(_ leafId: UUID, axis: SplitAxis, chat: ChatStore, newTab customTab: WorkspaceTab? = nil) {
        guard let wt = selectedWorktree else { return }
        let newTab: WorkspaceTab
        if let customTab {
            newTab = customTab
        } else if let session = try? TerminalManager.shared.createSession(worktreeId: wt.id, workDir: wt.path, title: "zsh", keeps: true) {
            newTab = WorkspaceTab(title: "zsh", kind: .terminal(handle: session.handle))
        } else {
            var conv = Conversation(model: ModelManager.shared.chatModel)
            conv.workDir = wt.path
            chat.conversations.insert(conv, at: 0)
            chat.save()
            newTab = WorkspaceTab(title: String(localized: "新对话"), kind: .chat(conversationId: conv.id))
        }
        let newLeafId = UUID()
        paneWindows[newLeafId] = paneWindows[leafId]
        focusedLeafId = newLeafId
        updateActiveLayout { node in
            node.splittingLeaf(leafId, axis: axis, newTab: newTab, newLeafId: newLeafId)
        }
        refreshRuntimeMetrics()
    }

    func closeLeaf(_ leafId: UUID) {
        guard activeLayout.id != leafId else { return }
        let tabs = findLeaf(in: activeLayout, id: leafId)?.1 ?? []
        guard EditorRegistry.shared.close(tabs.map(\.id)) else { return }
        closedChats.record(tabs, leaf: leafId, worktree: selectedWorktreeId)
        for tab in tabs {
            githubModels[tab.id] = nil
            changesModels[tab.id] = nil
            if case .agent(let id) = tab.kind { AgentWorkspace.shared.close(id) }
        }
        updateActiveLayout { node in
            node.removingLeaf(leafId) ?? .emptyLeaf()
        }
    }

    func updateSplitRatio(_ splitId: UUID, ratio: Double) {
        updateActiveLayout { $0.updatingSplitRatio(splitId, ratio: ratio) }
    }

    func addBrowserProfile(name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let db = CoreBridge.shared.database else { return }
        let id = trimmed.lowercased().replacingOccurrences(of: " ", with: "-") + "-" + UUID().uuidString.prefix(4).lowercased()
        let profile = BrowserProfile(id: id, name: trimmed)
        try? db.upsertBrowserProfile(profile)
        browserProfiles = (try? db.listBrowserProfiles()) ?? browserProfiles
    }
}

extension WorkbenchState {
    func hasBrowserTab(_ page: String) -> Bool { layouts.values.contains { $0.savedNames.contains(page) } }
    func hasAgentTab(_ id: UUID) -> Bool { activeLayout.agentTab(id) != nil }
}

extension WorkspacePaneNode {
    func agentTab(_ id: UUID) -> (UUID, UUID)? {
        location(of: .agent(sessionId: id))
    }
}

extension WorkspaceStatus {
    var displayTitle: String {
        switch self {
        case .idle: return String(localized: "空闲")
        case .working: return String(localized: "进行中")
        case .inReview: return String(localized: "待审查")
        case .blocked: return String(localized: "已阻塞")
        case .done: return String(localized: "已完成")
        }
    }
}


extension WorkspacePaneNode {
    /// A location is a destination inside a file, not a separate tab.
    func openingFile(_ path: String, line: Int?, in leaf: UUID) -> WorkspacePaneNode {
        updatingLeaf(leaf) { id, tabs, _ in
            var tabs = tabs
            let kind = WorkspaceTabKind.file(path: path, line: line)
            if let i = tabs.firstIndex(where: { tab in
                if case .file(let existing, _) = tab.kind { return existing == path }
                return false
            }) {
                tabs[i].kind = kind
                return .leaf(id: id, tabs: tabs, activeTabId: tabs[i].id)
            }
            let tab = WorkspaceTab(title: (path as NSString).lastPathComponent, kind: kind)
            return .leaf(id: id, tabs: tabs + [tab], activeTabId: tab.id)
        }
    }
}

extension WorkspacePaneNode {
    private static func inside(_ kind: WorkspaceTabKind, _ path: String) -> String? {
        let file: String
        switch kind {
        case .file(let path, _), .diff(let path, _): file = path
        default: return nil
        }
        return file == path || file.hasPrefix(path + "/") ? String(file.dropFirst(path.count)) : nil
    }

    func tabs(at path: String) -> [UUID] {
        switch self {
        case .leaf(_, let tabs, _): return tabs.filter { Self.inside($0.kind, path) != nil }.map(\.id)
        case .split(_, _, _, let first, let second): return first.tabs(at: path) + second.tabs(at: path)
        }
    }

    func moving(_ path: String, to target: String?) -> WorkspacePaneNode {
        switch self {
        case .split(let id, let axis, let ratio, let first, let second):
            return .split(id: id, axis: axis, ratio: ratio, first: first.moving(path, to: target), second: second.moving(path, to: target))
        case .leaf(let id, let tabs, let active):
            var active = active
            let moved = tabs.compactMap { tab -> WorkspaceTab? in
                guard let rest = Self.inside(tab.kind, path) else { return tab }
                // Differences belong to the old place.
                guard let target, case .file(_, let line) = tab.kind else { return nil }
                // A new tab, because an editor belongs to one file.
                let new = WorkspaceTab(title: ((target + rest) as NSString).lastPathComponent, kind: .file(path: target + rest, line: line))
                if active == tab.id { active = new.id }
                return new
            }
            return .leaf(id: id, tabs: moved, activeTabId: moved.contains { $0.id == active } ? active : moved.last?.id)
        }
    }
}
