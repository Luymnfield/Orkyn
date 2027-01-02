import AppKit
import ToolulaCore
import SwiftUI
import UserNotifications

final class AppDelegate: NSObject, NSApplicationDelegate {
    var store: Store?
    var chat: ChatStore?
    /// SwiftUI installs its own `NSApp.delegate` and forwards to this one, so casting that never works.
    private(set) static weak var current: AppDelegate?
    var app: AppState?

    override init() {
        super.init()
        Self.current = self
    }

    var pending: [URL] = []
    var pendingLinks: [URL] = []

    @MainActor
    func handleLink(_ u: URL) {
        guard let app, let chat, let store else { return }
        // toolula://ask?q=问题: 只弹出快速提问小窗直接问, 不打开主窗口
        if u.host == "ask" {
            let q = QuickAsk.shared
            q.newQuestion()
            q.show()
            if let text = URLActions.query(u, "q"), !text.isEmpty { q.text = text; q.ask() }
            return
        }
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        WindowOpener.showMain()
        let parts = [u.host ?? ""] + u.pathComponents.filter { $0 != "/" }
        switch parts.first ?? "" {
        case "chat":
            if parts.count > 1, let id = UUID(uuidString: parts[1]), let conv = chat.conversations.first(where: { $0.id == id }) {
                app.openChat(conv, chat: chat)
            } else {
                app.section = .chat
                chat.newConversation()
            }
            if parts.contains("computer") { ComputerControl.shared.showPanel = true }
        case "ask": break   // 上面已经处理
        case "photo":
            app.section = .photo
            if parts.contains("add") { DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { openPanel(store) } }
        case "image":
            app.section = .image
            if parts.count > 1, let id = UUID(uuidString: parts[1]) { ImageStore.shared.selected = id }
            if let p = URLActions.query(u, "prompt"), !p.isEmpty { ImageStore.shared.prompt = p; GenQueue.shared.addImages([p]) }
        case "video":
            app.section = .video
            if parts.count > 1, let id = UUID(uuidString: parts[1]) { VideoStore.shared.selected = id }
            if let p = URLActions.query(u, "prompt"), !p.isEmpty { VideoStore.shared.prompt = p; GenQueue.shared.addVideos([p]) }
        case "tasks":
            app.openTasks()
        case "automation":
            app.section = .automation
            if parts.count > 1, let id = UUID(uuidString: parts[1]) { AutomationStore.shared?.selected = id }
        case "agent":
            if parts.count > 1, let id = UUID(uuidString: parts[1]) { AgentAlerts.shared.open(id, app: app) }
        case "models": app.section = .models
        case "positions":
            app.section = .workspace
            if parts.count > 1 { PositionCenter.shared.selected = parts[1] }
            WorkbenchState.shared.board = .team(.positions)
        default: app.section = .home
        }
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        PluginThemes.shared.reload(OrkynPluginManager(layout: CoreBridge.shared.layout).list())
        AppAppearance.apply(AppAppearance.current)
        #if TOOLULA_SELFTEST
        applySelfTestFlags()
        #endif
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 点通知 -> 跳到对应的结果 (例如生成好的图片)
        UNUserNotificationCenter.current().delegate = self
        // 上次崩溃留下的 llama.cpp / MTP 引擎 / ComfyUI (只清理 Orkyn 自己启动、已失去父进程的)
        Task.detached(priority: .utility) { ProcessJanitor.cleanupOrphans() }
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        AppUpdates.shared.start()
        AgentUpdates.shared.start()
        // Left behind if the app was killed before a warmed-up conversation was used.
        try? CoreBridge.shared.database?.discardPreparedAgentSessions(keeping: NewTask.shared.model?.session.id)
        // 后台常驻: 主窗口关掉后隐藏 Dock 图标, 留在菜单栏
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { note in
            guard BackgroundMode.enabled, let w = note.object as? NSWindow, w.identifier?.rawValue.contains("main") == true else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { NSApp.setActivationPolicy(.accessory) }
        }
        #if TOOLULA_SELFTEST
        runSelfTestIfRequested()
        #endif
    }

    /// 把照片拖到 Dock / 桌面图标上 -> 打开修图页
    func application(_ application: NSApplication, open urls: [URL]) {
        // 桌面小组件的按钮: toolula://chat, toolula://photo/add ...
        let links = urls.filter { $0.scheme == "toolula" }
        for l in links {
            if store != nil { Task { @MainActor in self.handleLink(l) } } else { pendingLinks.append(l) }
        }
        var urls = urls.filter { $0.isFileURL }
        // 聚焦搜索里点了某个对话 (.toolulachat 文件)
        for f in urls where f.pathExtension == SpotlightIndex.ext {
            if let id = SpotlightIndex.id(in: f), let l = URL(string: "toolula://chat/\(id.uuidString)") {
                if store != nil { Task { @MainActor in self.handleLink(l) } } else { pendingLinks.append(l) }
            }
        }
        urls.removeAll { $0.pathExtension == SpotlightIndex.ext }
        guard !urls.isEmpty else { return }
        if let store {
            Task { @MainActor in
                self.app?.section = .photo
                store.add(urls: urls)
            }
        } else { pending += urls }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated { EditorRegistry.shared.close() ? .terminateNow : .terminateCancel }
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            CLIChatModel.discardPrepared()
            WorkflowCenter.shared.stopChecks()
            TerminalManager.shared.save()
            BrowserMemory.saveAll()
            AgentWorkspace.shared.detachAll()
            PhoneShare.shared.stop(); DaemonBridge.shared.stop(); AgentToolHost.shared.stop()
            ComfyEngine.shared.stopOwned(); MusicEngine.shared.stopOwned(); BuiltinEngine.shared.stop(); MLXEngine.shared.stop()
            if let chat { chat.save(); chat.storage.flush() }
            WorkflowKeeper.appQuits()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { !BackgroundMode.enabled }

}

/// The menu bar. It observes the user's keys itself.
private struct MainCommands: Commands {
    let store: Store
    let chat: ChatStore
    @ObservedObject var app: AppState
    @ObservedObject private var shortcuts = ShortcutStore.shared

    init(store: Store, chat: ChatStore, app: AppState) {
        self.store = store
        self.chat = chat
        self.app = app
    }

    var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button("关于 Orkyn") { AboutPanel.show() }
        }
        CommandGroup(after: .appInfo) { UpdateButton() }
        // 设置在主窗口里打开 (⌘,)
        CommandGroup(replacing: .appSettings) {
            Button("设置…") { app.openSettings() }.keyboardShortcut(",")
        }
        CommandGroup(replacing: .newItem) {
            ShortcutButton(.newChat) { app.newChat(chat) }
            ShortcutButton(.addPhoto) { app.section = .photo; openPanel(store) }
        }
        CommandMenu("修图") {
            ShortcutButton(.aiEdit) { store.aiEdit() }
            Button("AI 选片") { store.cull() }
            Button("AI 关键词和描述") { store.tag() }
            Divider()
            ShortcutButton(.copyLook) { store.copySettings() }
            ShortcutButton(.pasteLook) { store.pasteSettings() }
            Divider()
            ShortcutButton(.export) { store.exportJPEG(maxSide: nil) }
            Button("发送到 Lightroom") { store.sendToLightroom() }
            Button("发送到 Photoshop（Camera Raw）") { store.sendToPhotoshop() }
            Button("发送到 Luminar Neo（16 位 TIFF）") { store.sendToLuminar() }
            Button("发送到 Toolula Luma") { store.sendToToolula() }
            Divider()
            Button("存成 Lightroom / Photoshop 预设…") { store.savePresetForAdobe() }
            Button("导出 LUT…") { store.exportLUT() }
        }
        CommandGroup(after: .appSettings) {
            Button("设置向导…") { SetupWizardState.shared.show = true }
        }
        CommandGroup(replacing: .help) {
            Button("导出诊断报告…") { Diagnostics.exportAndReveal() }
        }
        CommandGroup(after: .toolbar) {
            ShortcutButton(.sidebar) { WorkbenchState.shared.showSidebar.toggle() }
            ShortcutButton(.inspector) { WorkbenchState.shared.toggleInspector() }
                .disabled(app.section != .workspace)
            Divider()
            Picker("外观", selection: Binding(get: { AppAppearance.current }, set: { AppAppearance.apply($0) })) {
                ForEach(AppAppearance.allCases) { Text($0.title).tag($0) }
            }
        }
        CommandMenu("前往") {
            ShortcutButton(.palette, "命令面板…") { app.showPalette.toggle() }
            ShortcutButton(.taskSearch) { app.taskSearch = true; app.showPalette = true }
            ShortcutButton(.openFile) { WorkbenchState.shared.requestFileSearch(.name) }
            ShortcutButton(.searchText) { WorkbenchState.shared.requestFileSearch(.content) }
            Divider()
            ForEach(WorkspaceCommand.allCases) { command in
                ShortcutButton(command.keys) { command.perform(app) }
            }
            ShortcutButton(.fleet) { app.section = .workspace; WorkbenchState.shared.board = .fleet }
            ShortcutButton(.bots) { app.openTeam() }
            ShortcutButton(.changes) { app.section = .workspace; WorkbenchState.shared.openInspector(.changes) }
            ShortcutButton(.browser) { app.section = .workspace; WorkbenchState.shared.openInspector(.browser) }
            ShortcutButton(.files) { app.section = .workspace; WorkbenchState.shared.openInspector(.files) }
            ShortcutButton(.terminal) { app.section = .workspace; WorkbenchState.shared.openInspector(.terminal) }
            ShortcutButton(.usage) { app.section = .workspace; WorkbenchState.shared.openInspector(.usage) }
            Divider()
            ForEach(Array(AppSection.allCases.prefix(10).enumerated()), id: \.element) { i, s in
                Button(s.rawValue.locKey) { app.section = s }
                    .keyboardShortcut(KeyEquivalent(Character(i < 9 ? "\(i + 1)" : "0")), modifiers: .command)
            }
        }
    }
}

@main
enum Program {
    static func main() {
        if WorkflowKeeper.active { WorkflowKeeper.run() }
        ToolulaAIApp.main()
    }
}

struct ToolulaAIApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var store = Store()
    @StateObject private var chat = ChatStore()
    @StateObject private var app = AppState()
    @StateObject private var automations = AutomationStore()
    @AppStorage("backgroundMode") private var backgroundMode = false

    init() {
        // 第一次启动新版本: 把旧位置的数据和作品搬进 ~/Toolula (要在任何地方读写数据之前)
        StorageMigration.runIfNeeded()
        WorkflowKeeper.appOpened()
        StorageUsage.trimMLXCache()     // 引擎还没启动, 这时清提示词缓存最安全
        // 滚动条只在滚动时出现 (只影响 Orkyn 自己, 不改系统设置)
        UserDefaults.standard.set("WhenScrolling", forKey: "AppleShowScrollBars")
    }

    var body: some Scene {
        Window("Orkyn", id: "main") {
            RootView()
                .environmentObject(store)
                .environmentObject(chat)
                .environmentObject(app)
                .environmentObject(automations)
                .frame(minWidth: 1080, idealWidth: 1440, maxWidth: .infinity, minHeight: 660, idealHeight: 820, maxHeight: .infinity)
                .toastHost()
                .font(.base)
                .onAppear(perform: startup)
        }
        .defaultSize(width: 1440, height: 820)
        .windowStyle(.hiddenTitleBar)

        WindowGroup("工作台", id: "workspace-pane", for: UUID.self) { $window in
            FloatingWorkspace(window: window)
                .environmentObject(store)
                .environmentObject(chat)
                .environmentObject(app)
                .environmentObject(automations)
                .toastHost()
                .font(.base)
        }
        .defaultSize(width: 940, height: 680)

        Window("远程与设备", id: "remote") {
            RemoteView().environmentObject(app).font(.base)
        }
        .defaultSize(width: 640, height: 680)

        Window("插件市场", id: "market") {
            PluginMarketView().font(.base)
        }
        .defaultSize(width: 825, height: 600)

        Window("GitHub 资源中心", id: "resources") {
            GitHubResourceCenter().font(.base)
        }
        .defaultSize(width: 940, height: 640)

        // 后台常驻时菜单栏里的图标
        MenuBarExtra(isInserted: $backgroundMode) {
            MenuBarContent()
                .environmentObject(automations)
                .environmentObject(app)
        } label: {
            Image(systemName: automations.runningTask == nil ? "sparkles" : "sparkles.rectangle.stack")
        }
        .commands { MainCommands(store: store, chat: chat, app: app) }
    }

    private func startup() {
        delegate.store = store
        delegate.chat = chat
        delegate.app = app
        chat.photoStore = store
        Diagnostics.chat = chat
        QuickAsk.shared.setup(chat: chat, app: app)
        TextAssist.shared.setup(chat: chat, app: app)
        IntentRunner.app = app; IntentRunner.store = store
        AutomationStore.shared = automations
        // 访达右键菜单 (服务)
        ServiceProvider.shared.chat = chat; ServiceProvider.shared.app = app; ServiceProvider.shared.store = store
        NSApp.servicesProvider = ServiceProvider.shared
        NSUpdateDynamicServices()
        SpotlightIndex.schedule(chat.conversations)
        CoreBridge.shared.syncOnLaunch()
        BotOrchestrator.shared.reload()
        BotOrchestrator.shared.chatStore = chat
        DaemonBridge.shared.startIfNeeded()
        // 连上设置里配置的 MCP 外部工具服务器 (在后台握手, 不耽误启动)
        if !SelfTest.isActive || CommandLine.arguments.contains("--mcp-config") { MCPManager.shared.startAll() }
        automations.photoStore = store
        AgentToolHost.shared.photoStore = store
        if !SelfTest.isActive { AgentToolHost.shared.start(); PositionCenter.shared.start(); WorkflowCenter.shared.start(); GitHubMonitor.shared.resume() }
        SystemInfo.shared.start()
        Task.detached(priority: .background) { StorageUsage.routineCleanup() }
        Task.detached { LightroomSetup.syncPlugin() }
        ModelManager.shared.refresh()
        if BuiltinEngine.installed { BuiltinEngine.writeInfo() }
        Task {
            try? await Task.sleep(for: .seconds(1.5))   // 等模型列表刷新
            guard !SelfTest.isActive else { return }
            if !UserDefaults.standard.bool(forKey: "guideShown"),
               !UserDefaults.standard.bool(forKey: "setupShown"),
               !SetupWizardState.shared.show, !app.showPalette, !app.showRequests,
               WorkbenchState.shared.projects.isEmpty, chat.conversations.allSatisfy({ $0.messages.isEmpty }) {
                app.showGuide = true
            } else if !UserDefaults.standard.bool(forKey: "guideShown") {
                SetupWizardState.shared.showOnLaunchIfNeeded()
            }
        }
        automations.start()
        store.refreshTaste()
        Task {
            // 把电脑信息写进 AI 的系统提示
            for _ in 0..<20 where SystemInfo.shared.chip.isEmpty { try? await Task.sleep(for: .milliseconds(250)) }
            SystemInfoSnapshot.text = SystemInfo.shared.promptText
        }
        if !delegate.pendingLinks.isEmpty {
            let links = delegate.pendingLinks
            delegate.pendingLinks = []
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { for l in links { delegate.handleLink(l) } }
        }
        if !delegate.pending.isEmpty {
            app.section = .photo
            store.add(urls: delegate.pending)
            delegate.pending = []
        }
    }
}

@MainActor
func openPanel(_ store: Store) {
    let p = NSOpenPanel()
    p.allowsMultipleSelection = true
    p.canChooseDirectories = true
    p.allowedContentTypes = [.image, .rawImage, .folder]
    p.message = String(localized: "选择照片或文件夹（支持 JPEG / HEIC / PNG / TIFF / RAW）")
    if p.runModal() == .OK { store.add(urls: p.urls) }
}


/// 窗口被关掉 (后台常驻模式) 时, 用它重新打开主窗口
@MainActor
enum WindowOpener {
    static var open: OpenWindowAction?
    static func showMain() {
        if let w = NSApp.windows.first(where: { $0.identifier?.rawValue.contains("main") == true }) {
            if w.isMiniaturized { w.deminiaturize(nil) }
            w.makeKeyAndOrderFront(nil)
        } else {
            open?(id: "main")
        }
    }
}

extension AppDelegate: UNUserNotificationCenterDelegate {
    /// Orkyn 在前台时也显示通知横幅
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard let s = response.notification.request.content.userInfo["link"] as? String, let u = URL(string: s) else { return }
        await MainActor.run { self.handleLink(u) }
    }
}

