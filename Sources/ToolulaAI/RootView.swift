import AppKit
import SwiftUI

enum AppSection: String, CaseIterable, Identifiable {
    case workspace = "工作台"
    case home = "主页"
    case chat = "助手"
    case photo = "修图"
    case video = "视频"
    case image = "绘图"
    case automation = "自动化"
    case skills = "技能"
    case memory = "记忆"
    case models = "模型"
    // Last, so the number shortcuts of the other pages stay the same.
    case music = "音乐"
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .workspace: return "square.split.2x2"
        case .home: return "house"
        case .chat: return "bubble.left.and.text.bubble.right"
        case .photo: return "camera.filters"
        case .video: return "film"
        case .image: return "paintbrush.pointed"
        case .automation: return "clock.arrow.2.circlepath"
        case .skills: return "sparkles"
        case .memory: return "brain"
        case .models: return "cpu"
        case .music: return "music.note"
        }
    }
    /// 工具页侧边栏里的顺序
    static let tools: [AppSection] = [.photo, .image, .video, .music, .automation, .skills, .memory, .models]
}

@MainActor
final class AppState: ObservableObject {
    @Published var section: AppSection = AppSection(rawValue: UserDefaults.standard.string(forKey: "section") ?? "") ?? .chat {
        didSet { UserDefaults.standard.set(section.rawValue, forKey: "section") }
    }
    func newChat(_ chat: ChatStore) {
        let workbench = WorkbenchState.shared
        if section == .workspace, workbench.selectedWorktree != nil {
            workbench.showTaskBoard = false
            workbench.showFleetBoard = false
            workbench.showBotsBoard = false
            workbench.openNewChat(chat: chat)
        } else {
            section = .chat
            chat.newConversation()
        }
    }

    func openChat(_ conversation: Conversation, chat: ChatStore) {
        let wb = WorkbenchState.shared
        if let tree = wb.worktrees.first(where: { $0.path == conversation.workDir }),
           conversation.workDir != NSHomeDirectory() {
            section = .workspace
            wb.showTaskBoard = false
            wb.showFleetBoard = false
            wb.showBotsBoard = false
            wb.selectedWorktreeId = tree.id
            wb.openExistingChat(conversation, chat: chat)
        } else {
            section = .chat
            chat.selected = conversation.id
        }
    }

    /// The settings page shown in the main window. `nil` shows the app.
    @Published var settingsPage: SettingsPage?

    func openSettings(_ page: SettingsPage? = nil) {
        let last = SettingsPage(rawValue: UserDefaults.standard.string(forKey: "settingsPage") ?? "") ?? .general
        settingsPage = page ?? settingsPage ?? last
        WindowOpener.showMain()
    }

    func closeSettings() {
        if let settingsPage { UserDefaults.standard.set(settingsPage.rawValue, forKey: "settingsPage") }
        settingsPage = nil
    }

    @Published var showGuide = false
    @Published var showRequests = false
    @Published var taskSearch = false
    @Published var showPalette = false
    @Published var showTasks = false
}

struct RootView: View {
    @EnvironmentObject var app: AppState
    @EnvironmentObject var chat: ChatStore
    @EnvironmentObject var automations: AutomationStore
    @ObservedObject var workbench = WorkbenchState.shared
    @ObservedObject var models = ModelManager.shared
    @ObservedObject var wizard = SetupWizardState.shared
    @Environment(\.openWindow) private var openWindow

    @State private var pendingFile: (worktree: String, hit: ProjectFileSearch.Hit)?

    // Let the sheet return focus before scrolling the destination pane.
    private func openPendingFile() {
        guard let pending = pendingFile else { return }
        pendingFile = nil
        guard workbench.selectedWorktreeId == pending.worktree else { return }
        app.section = .workspace
        workbench.openFileTab(path: pending.hit.path, line: pending.hit.line)
    }

    var body: some View {
        let showRightInspector = workbench.inspectorVisible && app.section == .workspace
        VStack(spacing: 0) {
            if let page = app.settingsPage {
                SettingsScreen(page: page)
            } else {
                HSplitView {
                    if workbench.showSidebar {
                        WorkbenchSidebar(workbench: workbench)
                    }
                    WorkbenchCanvas(workbench: workbench)
                        .frame(minWidth: 560, idealWidth: 976, maxWidth: .infinity, maxHeight: .infinity)
                        .layoutPriority(1)
                    if showRightInspector {
                        WorkbenchInspector(workbench: workbench)
                    }
                }
            }
            StatusBar(workbench: workbench)
        }
        .modifier(TaskHubProvider(workbench: workbench))
        .foregroundStyle(PelorusTheme.ink, PelorusTheme.subtle)
        .tint(PelorusTheme.accent)
        .background(PelorusTheme.canvas)
        .ignoresSafeArea(.container, edges: .top)
        .onAppear { workbench.reload(chat: chat) }
        .task { await workbench.observeAgents() }
        .task { await WorkspaceGitStatus.shared.observe(workbench) }
        .onChange(of: app.section) { _, target in
            app.closeSettings()
            if target != .workspace { workbench.revealInspector = false }
        }
        .onChange(of: workbench.focusedLeaf.activeTabId) { _, _ in workbench.revealInspector = false }
        .onChange(of: workbench.showTaskBoard) { _, _ in workbench.revealInspector = false }
        .onChange(of: workbench.showFleetBoard) { _, _ in workbench.revealInspector = false }
        .onChange(of: workbench.showBotsBoard) { _, _ in workbench.revealInspector = false }
        .sheet(isPresented: $app.showGuide) {
            StartGuide().environmentObject(app)
                .onAppear { UserDefaults.standard.set(true, forKey: "guideShown") }
        }
        .sheet(isPresented: $wizard.show) { SetupWizard().environmentObject(app) }
        .sheet(item: $workbench.fileSearch, onDismiss: openPendingFile) { mode in
            if let wt = workbench.selectedWorktree {
                ProjectFileSearchView(worktree: wt, includeIgnored: workbench.showIgnoredFiles, open: { hit in
                    pendingFile = (wt.id, hit)
                }, search: ProjectFileSearch(mode: mode, query: ""))
            }
        }
        .sheet(isPresented: $app.showRequests) { NeedsYouView(workbench: workbench) }
        .sheet(isPresented: $app.showPalette, onDismiss: { app.taskSearch = false }) {
            CommandPalette().environmentObject(app).environmentObject(chat)
        }
        .onAppear { WindowOpener.open = openWindow }
        .modifier(PageTitle(section: app.section))
    }
}

// MARK: - 统一主页总览 (Orkyn Home + Studio Launchpad)

struct HomeView: View {
    @EnvironmentObject var app: AppState
    @EnvironmentObject var chat: ChatStore
    @EnvironmentObject var automations: AutomationStore
    @ObservedObject var models = ModelManager.shared
    @ObservedObject var sysInfo = SystemInfo.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                header
                SetupBanner()
                creativeStudioSection
                coreCapabilitiesSection
                HStack(alignment: .top, spacing: 16) {
                    recentChats
                    automationStatus
                }
            }
            .padding(.horizontal, 32)
            .padding(.top, 14).padding(.bottom, 32)
            .frame(maxWidth: 900)
            .frame(maxWidth: .infinity)
        }
        .background(PelorusTheme.canvas)
    }

    var header: some View {
        HStack(alignment: .center, spacing: 20) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 12) {
                    Image(systemName: "square.grid.2x2.fill").font(.title2).foregroundStyle(PelorusTheme.accentText)
                        .frame(width: 38, height: 38).background(PelorusTheme.navSelected, in: RoundedRectangle(cornerRadius: 12))
                    Text("工具")
                        .font(TypeScale.display)
                }
                HStack(spacing: 8) {
                    Circle().fill(models.online ? PelorusTheme.live : .secondary).frame(width: 6, height: 6)
                    (models.online ? Text("本地 AI 在线") : Text("本地 AI 离线"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if !models.online && !(LocalEngine.installed && !models.lmOnline && models.cloudModels.isEmpty && !BuiltinEngine.installed) {
                        Button("启动") { models.startServer() }
                            .buttonStyle(.plain).foregroundStyle(PelorusTheme.accentText)
                            .font(.callout.weight(.medium))
                    }
                }
            }

            Spacer(minLength: 16)

            // Whisper-quiet hardware telemetry pill (no neon bars)
            studioTelemetryCard
        }
    }

    private var studioTelemetryCard: some View {
        let memFraction = sysInfo.totalGB > 0 ? min(1, max(0, sysInfo.usedGB / sysInfo.totalGB)) : 0
        let disk = sysInfo.systemDisk
        let diskFraction = disk?.usedFraction ?? 0
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(verbatim: sysInfo.chip.isEmpty ? sysInfo.machine : "\(sysInfo.chip) · \(sysInfo.memory)")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
                Spacer(minLength: 8)
                Text(verbatim: sysInfo.machine)
                    .font(.caption2)
                    .foregroundStyle(PelorusTheme.subtle)
                    .lineLimit(1)
            }

            HStack(spacing: 16) {
                TelemetryMeter(
                    label: "RAM",
                    detail: String(format: "%.0f/%.0fG", sysInfo.usedGB, sysInfo.totalGB),
                    fraction: memFraction
                )
                if let disk {
                    TelemetryMeter(
                        label: "SSD",
                        detail: "\(SystemInfo.size(disk.free))",
                        fraction: diskFraction
                    )
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(width: 280)
        .pelorusCard(elevated: true, cornerRadius: 10)
    }

    private var creativeStudioSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("创作工具")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 175), spacing: 12)], spacing: 12) {
                StudioTileCard(
                    icon: "camera.filters",
                    title: "修图",
                    subtitle: "AI 调色、人像精修与 Lightroom 联动"
                ) { app.section = .photo }

                StudioTileCard(
                    icon: "paintbrush.pointed",
                    title: "绘图",
                    subtitle: "本地图文生图，几十秒出图"
                ) { app.section = .image }

                StudioTileCard(
                    icon: "film",
                    title: "视频",
                    subtitle: "图生视频与文生视频（MiniMax / Wan）"
                ) { app.section = .video }

                StudioTileCard(
                    icon: "music.note",
                    title: "音乐",
                    subtitle: "用文字和歌词在本机写歌（ACE Music）"
                ) { app.section = .music }
            }
        }
    }

    private var coreCapabilitiesSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("助手与本地能力")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            VStack(spacing: 0) {
                CapabilityRow(icon: "bubble.left.and.text.bubble.right", title: "助手", subtitle: "对话、执行终端命令、读写文件与编程") {
                    app.newChat(chat)
                }
                Divider().hidden().overlay(PelorusTheme.border).padding(.leading, 40)
                CapabilityRow(icon: "clock.arrow.2.circlepath", title: "自动化", subtitle: "定时或文件夹监听触发后台运行") {
                    app.section = .automation
                }
                Divider().hidden().overlay(PelorusTheme.border).padding(.leading, 40)
                CapabilityRow(icon: "sparkles", title: "技能", subtitle: "可复用指令规范与 GitHub 技能导入") {
                    app.section = .skills
                }
                Divider().hidden().overlay(PelorusTheme.border).padding(.leading, 40)
                CapabilityRow(icon: "brain", title: "记忆", subtitle: "跨对话沉淀个人偏好与工作习惯") {
                    app.section = .memory
                }
                Divider().hidden().overlay(PelorusTheme.border).padding(.leading, 40)
                CapabilityRow(icon: "cpu", title: "模型", subtitle: "管理本地 MLX / GGUF 模型与云端 API") {
                    app.section = .models
                }
            }
            .pelorusCard(elevated: true, cornerRadius: 10)
        }
    }

    var recentChats: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("最近的对话")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 4) {
                if chat.conversations.allSatisfy({ $0.messages.isEmpty }) {
                    Text("还没有对话")
                        .font(.callout)
                        .foregroundStyle(PelorusTheme.subtle)
                        .padding(.vertical, 6)
                } else {
                    ForEach(chat.conversations.filter { !$0.messages.isEmpty }.prefix(4)) { c in
                        Button {
                            app.openChat(c, chat: chat)
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "bubble.left")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                (c.title.isEmpty || c.title == "新对话" ? Text("新对话") : Text(c.title))
                                    .font(.callout)
                                    .lineLimit(1)
                                Spacer()
                                Text(c.updated, style: .relative)
                                    .font(.caption2)
                                    .foregroundStyle(PelorusTheme.subtle)
                            }
                            .padding(.vertical, 4)
                            .padding(.horizontal, 6)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .focusEffectDisabled()
                    }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .pelorusCard(elevated: true, cornerRadius: 10)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    var automationStatus: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("自动化")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 4) {
                if automations.tasks.isEmpty {
                    Text("还没有自动化任务")
                        .font(.callout)
                        .foregroundStyle(PelorusTheme.subtle)
                        .padding(.vertical, 6)
                } else {
                    ForEach(automations.tasks.prefix(4)) { t in
                        Button {
                            automations.selected = t.id
                            app.section = .automation
                        } label: {
                            HStack(spacing: 8) {
                                Circle()
                                    .fill(t.enabled ? PelorusTheme.live : .secondary.opacity(0.4))
                                    .frame(width: 6, height: 6)
                                Text(t.name)
                                    .font(.callout)
                                    .lineLimit(1)
                                Spacer()
                                if automations.runningTask == t.id { ProgressView().controlSize(.mini) }
                                Text(t.triggerText)
                                    .font(.caption2)
                                    .foregroundStyle(PelorusTheme.subtle)
                            }
                            .padding(.vertical, 4)
                            .padding(.horizontal, 6)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .focusEffectDisabled()
                    }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .pelorusCard(elevated: true, cornerRadius: 10)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }
}

private struct TelemetryMeter: View {
    let label: String
    let detail: String
    let fraction: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(verbatim: label)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(verbatim: detail)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(PelorusTheme.surfaceMuted)
                    Capsule()
                        .fill(Color.primary.opacity(0.35))
                        .frame(width: max(4, geo.size.width * CGFloat(fraction)))
                }
            }
            .frame(height: 3)
        }
        .frame(maxWidth: .infinity)
    }
}

private struct StudioTileCard: View {
    let icon: String
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey
    let action: () -> Void
    @State private var hover = false

    private var color: Color {
        switch icon {
        case "camera.filters": return PelorusTheme.accent
        case "film": return PelorusTheme.adaptive(0xBE5933, 0xFFA478)
        case "music.note": return PelorusTheme.adaptive(0xB03A78, 0xFF9DC5)
        default: return PelorusTheme.adaptive(0x6952CA, 0xBBAAFF)
        }
    }

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 0) {
                StudioArtwork(icon: icon, tint: color)
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(title).font(TypeScale.section)
                        Spacer()
                        Image(systemName: "arrow.up.right").font(.callout.weight(.medium))
                            .foregroundStyle(hover ? PelorusTheme.accentText : PelorusTheme.subtle)
                    }
                    Text(subtitle).font(.callout).foregroundStyle(PelorusTheme.subtle)
                        .lineLimit(2, reservesSpace: true).multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }.padding(14)
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .background(PelorusTheme.surface)
            .clipShape(RoundedRectangle(cornerRadius: 15))
            .overlay(RoundedRectangle(cornerRadius: 15).strokeBorder(hover ? color : PelorusTheme.border))
            .shadow(color: .black.opacity(hover ? 0.08 : 0.025), radius: 7, y: 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.12), value: hover)
    }
}

private struct CapabilityRow: View {
    let icon: String
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .regular))
                    .foregroundStyle(PelorusTheme.accentText)
                    .frame(width: 28, height: 28).background(PelorusTheme.navSelected, in: RoundedRectangle(cornerRadius: 8))
                Text(title)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.primary)
                    .frame(width: 88, alignment: .leading)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(PelorusTheme.subtle)
                    .opacity(hover ? 1 : 0.45)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
            .background(hover ? PelorusTheme.surfaceMuted.opacity(0.55) : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .onHover { hover = $0 }
    }
}

// MARK: - 白天 / 夜间模式

enum AppAppearance: String, CaseIterable, Identifiable {
    case system, light, dark
    var id: String { rawValue }
    var title: String {
        switch self {
        case .system: return String(localized: "跟随系统")
        case .light: return String(localized: "白天模式")
        case .dark: return String(localized: "夜间模式")
        }
    }
    var icon: String {
        switch self {
        case .system: return "circle.lefthalf.filled"
        case .light: return "sun.max"
        case .dark: return "moon"
        }
    }
    static var current: AppAppearance {
        AppAppearance(rawValue: UserDefaults.standard.string(forKey: "appearance") ?? "") ?? .system
    }
    /// 应用到整个 App (所有窗口, 包括菜单栏面板)
    static func apply(_ a: AppAppearance) {
        UserDefaults.standard.set(a.rawValue, forKey: "appearance")
        switch a {
        case .system: NSApp.appearance = nil
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }
}

struct AppearanceButton: View {
    @AppStorage("appearance") private var raw = AppAppearance.system.rawValue
    var body: some View {
        let cur = AppAppearance(rawValue: raw) ?? .system
        Button {
            let all = AppAppearance.allCases
            let next = all[(all.firstIndex(of: cur)! + 1) % all.count]
            AppAppearance.apply(next)
            raw = next.rawValue
        } label: {
            Label { Text("外观") } icon: { Image(systemName: cur.icon) }
        }
        .help(Text("外观：\(cur.title)（点一下切换）"))
        .accessibilityLabel(Text("外观"))
        .accessibilityValue(Text(cur.title))
        .accessibilityHint(Text("点一下切换"))
    }
}
