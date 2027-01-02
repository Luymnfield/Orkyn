import AppKit
import SwiftUI
import ToolulaCore

struct GeneralSettings: View {
    @EnvironmentObject var automations: AutomationStore

    @AppStorage("backgroundMode") private var backgroundMode = false
    @AppStorage(WorkflowKeeper.setting) private var keepWorkflows = true
    @AppStorage("verifyTasks") private var verify = true

    var body: some View {
        PreferenceList {
            PreferenceGroup("语言", "globe") {
                LanguagePicker()
            }
            GreetingSettings()
            UpdatePreferences()
            PreferenceGroup("助手", "checkmark.shield") {
                PreferenceSwitch("做完会改动文件的任务后，自动核查结果",
                                 detail: "只读助手会先核查结果，发现问题时让执行助手修正。每个任务约多用 10–20 秒。", isOn: $verify)
            }
            if let database = CoreBridge.shared.database {
                PreferenceGroup("并行", "square.stack.3d.up") { AgentCapacityPreference(database: database) }
            }
            CleanupSettings()
            PreferenceGroup("启动", "power") {
                PreferenceSwitch("登录 Mac 时自动打开", isOn: Binding(get: { automations.launchAtLogin },
                                                                       set: { automations.setLaunchAtLogin($0) }))
                FineRule()
                PreferenceSwitch("在后台运行", detail: "关闭窗口后，Orkyn 会留在菜单栏，自动化任务继续运行。", isOn: $backgroundMode)
                FineRule()
                PreferenceSwitch("退出后继续工作流", detail: "退出 Orkyn 后，已经开始的工作流会接着做，需要你决定时会通知你。做图片和视频的岗位会等你打开 Orkyn。", isOn: $keepWorkflows)
            }
            Button { SetupWizardState.shared.show = true; WindowOpener.showMain() } label: {
                Label("设置向导…", systemImage: "wand.and.stars")
            }
        }
    }
}

struct AgentCapacityPreference: View {
    let database: ToolulaDatabase
    @State private var capacity = AgentRuntime.defaultCapacity
    @State private var failure: String?

    var body: some View {
        Stepper(value: Binding(get: { capacity }, set: save), in: AgentRuntime.capacities) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("同时运行的 Agent 数量").font(.body.weight(.medium))
                    Text("对话和 Bot 分别计算，超出的会排队。同一个工作区一次只运行一个任务。数量越多，内存和账号额度用得越快。")
                        .font(.callout).foregroundStyle(PelorusTheme.subtle).lineSpacing(2)
                }.fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                Text(verbatim: "\(capacity)").font(.body.weight(.semibold)).monospacedDigit()
            }
        }
        .onAppear { capacity = (try? database.agentCapacity()) ?? capacity }
        if let failure { Text(verbatim: failure).font(.caption).foregroundStyle(PelorusTheme.danger) }
    }

    private func save(_ value: Int) {
        do {
            try database.setAgentCapacity(value)
            capacity = value
            failure = nil
            // The workbench starts waiting conversations itself. Bots need a worker for the new slots.
            if try BotRuntime(store: database, layout: CoreBridge.shared.layout).hasQueuedWork() { _ = try BotRuntime.launchWorker() }
        } catch { failure = error.localizedDescription }
    }
}

struct AppearanceSettings: View {
    @AppStorage("appearance") private var appearance = AppAppearance.system
    private let themes = PluginThemes.shared

    var body: some View {
        PreferenceList {
            HStack(spacing: 14) {
                ForEach(AppAppearance.allCases) { mode in
                    Button { appearance = mode } label: {
                        AppearanceTile(mode: mode, selected: appearance == mode)
                    }.buttonStyle(.plain)
                        .accessibilityLabel(Text(verbatim: mode.title))
                        .accessibilityAddTraits(appearance == mode ? .isSelected : [])
                }
            }.onChange(of: appearance) { _, v in AppAppearance.apply(v) }
            SettingsPanel {
                HStack(spacing: 12) {
                    Text("强调色").font(TypeScale.section)
                    Text(themes.accent.title).foregroundStyle(PelorusTheme.subtle)
                    Spacer()
                    ForEach(OrkynAccent.allCases, id: \.self) { color in
                        let selected = themes.accent == color
                        Button { themes.accent = color } label: {
                            Circle().fill(PelorusTheme.adaptive(color.light, color.dark)).frame(width: 24, height: 24)
                                .overlay { if selected { Image(systemName: "checkmark").font(.caption.bold()).foregroundStyle(PelorusTheme.canvas) } }
                                .padding(3).overlay(Circle().strokeBorder(selected ? PelorusTheme.ink.opacity(0.55) : .clear, lineWidth: 1.5))
                        }.buttonStyle(.plain).help(Text(color.title)).accessibilityLabel(Text(color.title))
                            .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
                if themes.active.values.contains(where: { !$0.terminal }) {
                    Text("插件主题自带的配色优先。恢复默认主题后会使用所选强调色。")
                        .font(.callout).foregroundStyle(PelorusTheme.subtle)
                }
            }
            PreferenceGroup("主题", "square.on.square") {
                ForEach(["light", "dark", "terminal"], id: \.self) { slot in
                    if let palette = themes.active[slot] {
                        HStack(spacing: 10) {
                            Label(palette.title, systemImage: palette.terminal ? "terminal" : palette.mode == "dark" ? "moon" : "sun.max")
                            Spacer()
                            Button("恢复默认") { themes.toggle(palette) }
                        }
                        FineRule()
                    }
                }
                HStack {
                    Button { WindowOpener.open?(id: "market") } label: { Label("插件市场", systemImage: "puzzlepiece.extension") }
                    Button { WindowOpener.open?(id: "resources") } label: { Label("GitHub 资源中心", systemImage: "shippingbox") }
                }
            }
        }
    }
}

struct ShortcutSettings: View {
    @ObservedObject var hk = HotKeyCenter.shared
    @ObservedObject private var shortcuts = ShortcutStore.shared
    @State private var recording: MenuAction?

    var body: some View {
        PreferenceList {
            SendKeySettings()
            PreferenceGroup("快速提问小窗（全局）", "bubble.left") {
                PreferenceSwitch("在任何程序里用快捷键唤出", isOn: $hk.enabled)
                HotKeyRecorder()
                Text("点按钮后按下新的组合（至少带 ⌘、⌥ 或 ⌃）。被其他程序占用时会提示。")
                    .font(.callout).foregroundStyle(PelorusTheme.subtle)
            }
            PreferenceGroup("处理选中的文字（全局）", "text.cursor") {
                PreferenceSwitch("在任何程序里选中文字后用快捷键翻译、解释、改写", isOn: $hk.textEnabled)
                HotKeyRecorder(text: true)
                Text("需要「辅助功能」权限。改写和翻译的结果可以一键替换原文。")
                    .font(.callout).foregroundStyle(PelorusTheme.subtle)
            }
            PreferenceGroup("程序内", "keyboard") {
                HStack {
                    Text("点一下按键，再按下新的组合。").font(.callout).foregroundStyle(PelorusTheme.subtle)
                    Spacer()
                    if !shortcuts.own.isEmpty { Button("全部恢复默认") { recording = nil; shortcuts.reset() } }
                }
                ForEach(Array(MenuAction.groups.enumerated()), id: \.offset) { _, group in
                    FineRule()
                    Text(group.title).font(.callout.weight(.semibold)).foregroundStyle(PelorusTheme.subtle)
                    ForEach(group.items) { ShortcutRow(item: $0, recording: $recording) }
                }
            }
            PreferenceGroup("固定的快捷键", "lock") {
                row("切换页面", "⌘1 … ⌘9")
                row("设置", "⌘,")
                row("快速提问：在助手中继续", "⌘↩")
                row("关闭小窗 / 面板", "Esc")
            }
        }
    }

    func row(_ t: LocalizedStringKey, _ k: String) -> some View {
        HStack { Text(t); Spacer(); KeyCaps(value: k) }
    }
}

struct PrivacySettings: View {
    @EnvironmentObject var chat: ChatStore
    @State private var backups: [URL] = []
    @State private var restoring = RestoreStore.enabled
    @State private var spotlight = SpotlightIndex.enabled
    @State private var confirmDelete = false
    @State private var note: String?

    var body: some View {
        PreferenceList {
            StorageSection()
            PreferenceGroup("重新打开后恢复", "arrow.counterclockwise") {
                PreferenceSwitch("恢复终端里的内容和网页的前进后退", isOn: Binding(get: { restoring }, set: { restoring = $0; RestoreStore.enabled = $0 }))
                Text("终端输出和网页记录只存在这台 Mac 上，关闭标签时一起删除。命令不会自动重新运行。").font(.callout).foregroundStyle(PelorusTheme.subtle)
            }
            PreferenceGroup("聚焦搜索", "magnifyingglass") {
                PreferenceSwitch("在聚焦搜索（⌘Space）里能搜到对话", isOn: Binding(get: { spotlight }, set: { v in
                    spotlight = v
                    SpotlightIndex.enabled = v
                    if v { SpotlightIndex.rebuild(chat.conversations) }
                }))
                Text("每个对话在 Toolula 文件夹的 Chats/Search 里有一份纯文本索引，只存在这台 Mac 上。关掉后会立即删除。").font(.callout).foregroundStyle(PelorusTheme.subtle)
            }
            PreferenceGroup("对话", "bubble.left") {
                Text("每个对话保存在 Chats 文件夹中的独立文件里。")
                    .font(.callout).foregroundStyle(PelorusTheme.subtle).fixedSize(horizontal: false, vertical: true)
                HStack { Text("对话数量"); Spacer(); Text("\(chat.conversations.count)").monospacedDigit() }
            }
            PreferenceGroup("备份", "clock.arrow.circlepath") {
                Text("启动时自动备份对话（间隔至少 6 小时，保留最近 5 份）。").font(.callout).foregroundStyle(PelorusTheme.subtle)
                ForEach(backups.prefix(5), id: \.self) { b in
                    Text(b.lastPathComponent).font(.callout.monospaced())
                }
                HStack {
                    Button("立即备份") {
                        let st = chat.storage
                        chat.save()
                        st.flush()
                        note = st.backup() == nil ? String(localized: "备份失败") : String(localized: "已备份")
                        backups = st.backupList
                    }
                    Button("打开备份文件夹") { NSWorkspace.shared.open(chat.storage.backups) }
                    if let note { Text(note).font(.callout).foregroundStyle(PelorusTheme.subtle) }
                }
            }
            PreferenceGroup("清除数据", "trash") {
                Button("删除全部对话…", role: .destructive) { confirmDelete = true }
                Text("删除前会先自动备份一份，可以从备份文件夹找回。").font(.callout).foregroundStyle(PelorusTheme.subtle)
            }
        }
        .onAppear { backups = chat.storage.backupList }
        .confirmationDialog("删除全部对话？", isPresented: $confirmDelete) {
            Button("删除全部对话", role: .destructive) {
                chat.save(); chat.storage.flush(); chat.storage.backup()
                chat.deleteAll()
                backups = chat.storage.backupList
            }
        } message: { Text("共 \(chat.conversations.count) 个对话。删除前会先备份。") }
    }
}

struct DiagnosticsSettings: View {
    @State private var exporting = false
    @State private var result: String?

    var body: some View {
        PreferenceList {
            PreferenceGroup("诊断报告", "doc.text.magnifyingglass") {
                Text("把日志、系统信息、模型和引擎状态、最近错误打成 zip 放到 Toolula 文件夹的 Logs/Diagnostics 里，方便排查问题。不包含 API Key、对话内容和照片。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("导出诊断报告…") {
                        exporting = true
                        Task {
                            do {
                                let zip = try await Diagnostics.export()
                                result = zip.lastPathComponent
                                NSWorkspace.shared.activateFileViewerSelecting([zip])
                            } catch { result = error.localizedDescription }
                            exporting = false
                        }
                    }
                    .disabled(exporting)
                    if exporting { ProgressView().controlSize(.small) }
                    if let result { Text(result).font(.callout).foregroundStyle(PelorusTheme.subtle) }
                }
                Button("打开日志所在文件夹") { NSWorkspace.shared.open(AppPaths.logs) }
            }
            PreferenceGroup("最近", "clock") {
                if ProcessJanitor.lastCleanup.isEmpty && SafeJSON.lastErrors.isEmpty {
                    Text("没有记录到问题。").foregroundStyle(.secondary)
                }
                ForEach(ProcessJanitor.lastCleanup, id: \.self) { Text("启动清理：\($0)").font(.caption) }
                ForEach(SafeJSON.lastErrors, id: \.self) { Text(verbatim: $0).font(.caption) }
                if let e = HotKeyCenter.shared.error { Text("快捷键：\(e)").font(.caption).foregroundStyle(PelorusTheme.amber) }
            }
        }
    }
}

/// 存储空间: Toolula 文件夹里每一类占多少, 一键打开、清理缓存
struct StorageSection: View {
    @State private var items: [StorageUsage.Item] = []
    @State private var measuring = false
    @State private var confirmClear = false
    @State private var note: String?

    static func title(_ id: String) -> String {
        switch id {
        case "Images": return String(localized: "生成的图片")
        case "Videos": return String(localized: "生成的视频")
        case "Music": return String(localized: "生成的音乐")
        case "Exports": return String(localized: "修图导出和 LUT")
        case "Chats": return String(localized: "对话")
        case "Attachments": return String(localized: "对话附件和截图")
        case "Backups": return String(localized: "对话备份")
        case "Data": return String(localized: "记忆、技能、自动化等数据")
        case "Logs": return String(localized: "日志和诊断报告")
        case "Cache": return String(localized: "缓存（可以清理）")
        case "Engines": return String(localized: "本地 AI 引擎")
        case "Models": return String(localized: "Orkyn 下载的模型")
        default: return id
        }
    }

    var cacheBytes: Int64 { items.first { $0.id == "Cache" }?.bytes ?? 0 }

    @State private var showAll = false
    private var sorted: [StorageUsage.Item] {
        items.sorted { $0.bytes == $1.bytes ? $0.id < $1.id : $0.bytes > $1.bytes }
    }
    private var total: Int64 { items.reduce(0) { $0 + $1.bytes } }

    private func marker(_ id: String) -> Color {
        switch id {
        case "Data": PelorusTheme.accentText
        case "Models": .indigo
        case "Cache": .orange
        case "Exports": .blue
        case "Engines": .purple
        case "Chats": .pink
        case "Videos": .cyan
        case "Images": .mint
        case "Music": .red
        case "Attachments": .brown
        case "Backups": .green
        default: .gray
        }
    }

    private var usageBar: some View {
        GeometryReader { geo in
            HStack(spacing: 0) {
                ForEach(sorted) { item in
                    marker(item.id)
                        .frame(width: geo.size.width * CGFloat(item.bytes) / CGFloat(max(total, 1)))
                }
            }
        }
        .frame(height: 10).background(PelorusTheme.surfaceMuted).clipShape(Capsule())
        .accessibilityHidden(true)
    }

    var body: some View {
        SettingsPanel {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("存储空间").font(.callout.weight(.medium)).foregroundStyle(PelorusTheme.subtle)
                    if !items.isEmpty {
                        Text(verbatim: ByteCountFormatter.string(fromByteCount: total, countStyle: .file))
                            .font(TypeScale.display).monospacedDigit()
                    }
                }
                Spacer()
                Button { NSWorkspace.shared.open(AppPaths.root) } label: {
                    Label { Text(verbatim: AppPaths.root.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                        .lineLimit(1).truncationMode(.middle) } icon: { Image(systemName: "folder") }
                }.accessibilityLabel(Text("Toolula 文件夹"))
            }
            if items.isEmpty {
                HStack { ProgressView().controlSize(.small); Text("正在计算占用空间…").foregroundStyle(.secondary) }
            } else {
                usageBar
                VStack(spacing: 2) {
                    ForEach(sorted.prefix(showAll ? items.count : 4)) { it in
                        Button { NSWorkspace.shared.open(it.url) } label: {
                            HStack(spacing: 10) {
                                Circle().fill(marker(it.id)).frame(width: 8, height: 8)
                                Text(Self.title(it.id)).multilineTextAlignment(.leading)
                                Spacer(minLength: 4)
                                Text(verbatim: ByteCountFormatter.string(fromByteCount: it.bytes, countStyle: .file))
                                    .monospacedDigit().foregroundStyle(PelorusTheme.subtle)
                                Image(systemName: "arrow.up.right").font(.caption).foregroundStyle(PelorusTheme.tertiary)
                            }.frame(minHeight: 28).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(it.url.path)
                        .accessibilityLabel(Text("在访达中打开 \(Self.title(it.id))"))
                        .accessibilityValue(Text(verbatim: ByteCountFormatter.string(fromByteCount: it.bytes, countStyle: .file)))
                    }
                }
                FineRule()
                HStack {
                    if items.count > 4 {
                        Button { showAll.toggle() } label: {
                            Label(showAll ? "收起" : "全部文件夹", systemImage: showAll ? "chevron.up" : "chevron.down")
                                .foregroundStyle(PelorusTheme.accentText)
                        }.buttonStyle(.plain)
                    }
                    Spacer()
                    if measuring { ProgressView().controlSize(.small) }
                    Button("重新计算") { Task { await measure() } }.disabled(measuring)
                    Button("清理缓存…") { confirmClear = true }.disabled(cacheBytes == 0 || measuring)
                }
                if let note { Text(note).font(.callout).foregroundStyle(PelorusTheme.accentText) }
            }
            Text("所有对话、记忆、作品都只存在这台 Mac 上，按类别放在这个文件夹里。缓存会自动控制大小（提示词缓存最多 4 GB），清理后第一次回答会稍慢。")
                .font(.callout).foregroundStyle(PelorusTheme.subtle).fixedSize(horizontal: false, vertical: true)
        }
        .task { await measure() }
        .confirmationDialog("清理缓存？", isPresented: $confirmClear) {
            Button("清理 \(ByteCountFormatter.string(fromByteCount: cacheBytes, countStyle: .file))") {
                Task {
                    MLXEngine.shared.stop()      // 提示词缓存正在被 MTP 引擎使用时先停掉它
                    let freed = await Task.detached { StorageUsage.clearCache() }.value
                    note = String(localized: "已释放 \(ByteCountFormatter.string(fromByteCount: freed, countStyle: .file))")
                    await measure()
                }
            }
        } message: {
            Text("会删除提示词缓存、视频预览和修图临时图片。对话、作品和模型都不受影响。")
        }
    }

    func measure() async {
        measuring = true
        items = await Task.detached(priority: .utility) { StorageUsage.measure() }.value
        measuring = false
    }
}


// MARK: - 外部工具 (MCP)

struct MCPSettings: View {
    @ObservedObject var mcp = MCPManager.shared
    @State private var name = ""
    @State private var pasted = ""
    @State private var message: String?

    var body: some View {
        PreferenceList {
            SettingsPanel {
                Text("MCP 是一套通用的工具接口。接上别人做好的 MCP 服务器（日历、Notion、GitHub、数据库……），助手就能直接用里面的工具。会改动东西的工具，每次使用前都会先问你。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            PreferenceGroup("已添加", "link") {
                if mcp.names.isEmpty { Text("还没有添加外部工具").foregroundStyle(.secondary) }
                ForEach(mcp.names, id: \.self) { n in MCPServerRow(name: n) }
            }
            PreferenceGroup("添加", "plus.circle") {
                TextField("名字", text: $name, prompt: Text(verbatim: "memory"))
                TextEditor(text: $pasted)
                    .scrollContentBackground(.hidden)
                    .font(.system(.caption, design: .monospaced))
                    .frame(height: 80)
                    .overlay(alignment: .topLeading) {
                        if pasted.isEmpty {
                            Text(verbatim: #"{"command": "npx", "args": ["-y", "@modelcontextprotocol/server-memory"]}"#)
                                .font(.system(.caption, design: .monospaced)).foregroundStyle(.tertiary).padding(4).allowsHitTesting(false)
                        }
                    }
                    .padding(10).background(PelorusTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: 9))
                Text("粘贴服务器的配置 JSON（和 Claude Desktop 的写法一样，可以是一个服务器，也可以是整段 mcpServers）。网络服务写成 {\"url\": \"https://…\"}。")
                    .font(.callout).foregroundStyle(PelorusTheme.subtle)
                HStack {
                    Button("添加") { add() }.disabled(pasted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Spacer()
                    if FileManager.default.fileExists(atPath: MCPManager.claudeDesktopConfig.path) {
                        Button("从 Claude Desktop 导入") {
                            let n = mcp.importFrom(MCPManager.claudeDesktopConfig)
                            message = n > 0 ? String(localized: "导入了 \(String(n)) 个服务器") : String(localized: "没有可以导入的新服务器")
                        }
                    }
                    Button("编辑配置文件") { mcp.openFile() }
                    Button("重新读取") { mcp.reload() }
                }
                if let message { Text(message).font(.callout).foregroundStyle(PelorusTheme.subtle) }
            }
        }
    }

    func add() {
        let n = name.trimmingCharacters(in: .whitespaces)
        guard let servers = MCPManager.parse(pasted, name: n.isEmpty ? nil : n), !servers.isEmpty else {
            message = String(localized: "看不懂这段配置：要有 command（本机程序）或 url（网络服务）")
            return
        }
        for (k, v) in servers { mcp.add(k, v) }
        message = String(localized: "已添加，正在连接…")
        pasted = ""; name = ""
    }
}

struct MCPServerRow: View {
    @ObservedObject var mcp = MCPManager.shared
    let name: String
    @State private var showTools = false

    var body: some View {
        let cfg = mcp.config.mcpServers[name]
        let st = mcp.status[name] ?? .off
        let tools = mcp.tools.filter { $0.server == name }
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Circle().fill(color(st)).frame(width: 8, height: 8)
                Text(verbatim: name).font(.body.weight(.medium))
                switch st {
                case .ready: Text("\(tools.count) 个工具").font(.callout).foregroundStyle(PelorusTheme.subtle)
                case .starting: ProgressView().controlSize(.mini); Text("正在连接…").font(.callout).foregroundStyle(PelorusTheme.subtle)
                case .off: Text("已关闭").font(.callout).foregroundStyle(PelorusTheme.subtle)
                case .failed: Text("连接失败").font(.caption).foregroundStyle(PelorusTheme.danger)
                }
                Spacer()
                Toggle("", isOn: Binding(get: { cfg?.disabled != true }, set: { mcp.setEnabled(name, $0) }))
                    .labelsHidden().toggleStyle(.switch).controlSize(.small)
                Menu {
                    Button("重新连接") { mcp.start(name) }
                    if !tools.isEmpty { Button(showTools ? "隐藏工具列表" : "显示工具列表") { showTools.toggle() } }
                    Divider()
                    Button("删除", role: .destructive) { mcp.remove(name) }
                } label: { Image(systemName: "ellipsis.circle").accessibilityLabel(Text("更多")) }
                .menuStyle(.borderlessButton).tint(PelorusTheme.ink).fixedSize()
            }
            Text(verbatim: cfg?.summary ?? "").font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            if case .failed(let m) = st { Text(verbatim: m).font(.caption).foregroundStyle(PelorusTheme.danger).lineLimit(3).textSelection(.enabled) }
            if showTools {
                ForEach(tools) { t in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: t.readOnly ? "eye" : "pencil").font(.caption2).foregroundStyle(.secondary)
                        Text(verbatim: t.title).font(.caption.weight(.medium))
                        Text(verbatim: t.description).font(.callout).foregroundStyle(PelorusTheme.subtle).lineLimit(1)
                    }
                }
            }
        }
        .padding(.vertical, 2)
    }

    func color(_ s: MCPManager.Status) -> Color {
        switch s {
        case .ready: return PelorusTheme.live
        case .starting: return PelorusTheme.amber
        case .off: return .gray
        case .failed: return PelorusTheme.danger
        }
    }
}
