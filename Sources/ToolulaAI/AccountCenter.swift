import SwiftUI
import ToolulaCore

/// A wrapping caption that does not widen the form's ideal size.
private struct Caption: View {
    let text: LocalizedStringKey
    init(_ text: LocalizedStringKey) { self.text = text }
    var body: some View {
        Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            .frame(minWidth: 0, idealWidth: 420, maxWidth: .infinity, alignment: .leading)
    }
}

struct GeminiSettings: View {
    @Binding var expanded: SettingsPage?
    @State private var adding = false
    @State private var active = "default"
    @State private var names: [String] = []
    @State private var name = ""
    @State private var issue: String?
    private let profiles = GeminiProfiles(layout: CoreBridge.shared.layout)

    var body: some View {
        AccountPanel(page: .gemini, expanded: $expanded, count: names.count, current: active) {
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    Text("使用账号")
                    Spacer()
                    Picker("使用账号", selection: Binding(get: { active }, set: select)) {
                        Text("系统默认").tag("default")
                        ForEach(names, id: \.self) { Text(verbatim: $0).tag($0) }
                    }.labelsHidden().fixedSize()
                }
                ForEach(names, id: \.self) { item in
                    HStack {
                        Text(verbatim: item)
                        Spacer()
                        Button("登录") { signIn(item) }
                        Button("移除", role: .destructive) { perform { try profiles.remove(item) } }.disabled(item == active)
                    }
                }
                Caption("原生会话、终端和 Gemini Bot 都使用这里选定的账号。额度用完时，下一轮或当前这一轮会换到下一个账号，用本地生成的交接说明继续。")
            }
            PelorusTheme.border.frame(height: 1)
            Button {
                adding.toggle()
            } label: {
                Label(adding ? "收起" : "添加账号", systemImage: adding ? "chevron.up" : "plus")
                    .font(.body.weight(.medium)).foregroundStyle(PelorusTheme.accentText)
            }.buttonStyle(.plain)
            if adding {
                VStack(alignment: .leading, spacing: 10) {
                    TextField("名称，例如 work", text: $name)
                    Button("添加并在终端登录") {
                        let chosen = name
                        perform { try profiles.register(chosen) }
                        if issue == nil { signIn(chosen); name = "" }
                    }.disabled(name.isEmpty)
                    Caption("每个账号使用独立的 GEMINI_CLI_HOME，登录信息和会话记录互不影响。需要 Gemini CLI 0.68 或更高版本。在打开的终端里选择 Google 登录，完成后关闭终端即可。")
                }.padding(.top, 8)
            }
            if let issue { Text(verbatim: issue).foregroundStyle(PelorusTheme.danger).textSelection(.enabled) }
        }.onAppear { load() }
    }

    private func signIn(_ item: String) {
        guard let cli = NativeAgent.gemini.executable else { issue = String(localized: "请先安装 Gemini CLI。"); return }
        do { NSWorkspace.shared.open(try profiles.signInScript(item, executable: cli)) } catch { issue = error.localizedDescription }
    }

    private func select(_ value: String) { perform { try profiles.select(value) } }

    private func perform(_ action: () throws -> Void) {
        do { try action(); issue = nil } catch { issue = error.localizedDescription }
        load()
    }

    private func load() {
        names = profiles.names()
        active = profiles.active()
    }
}

struct RelaySettings: View {
    @State private var relay = AgentRelay()
    @State private var issue: String?
    private let layout = CoreBridge.shared.layout

    var body: some View {
        PreferenceList {
            PreferenceGroup("跨助手自动接力", "arrow.triangle.swap") {
                Toggle(
                    "所有账号额度用完时交给下一个助手",
                    isOn: Binding(
                        get: { relay.enabled },
                        set: {
                            relay.enabled = $0; save()
                        }))
                Caption("某个助手的所有账号都没有额度时，Orkyn 在本地整理交接说明（不调用模型），按下面的顺序交给下一个已安装的助手，开一个新会话继续。原会话会留下记录，可以点开接力会话。Fleet 任务在分配台单独设置备用助手。")
            }
            PreferenceGroup("接力顺序", "list.number") {
                ForEach(Array(relay.order.enumerated()), id: \.element) { index, agent in
                    HStack {
                        ProviderMark(name: agent.name)
                        Text(verbatim: "\(index + 1). " + agent.name)
                        if agent.executable == nil { Text("未安装").font(.caption).foregroundStyle(.secondary) }
                        Spacer()
                        Button {
                            move(index, by: -1)
                        } label: {
                            Image(systemName: "chevron.up")
                        }
                        .buttonStyle(.borderless).disabled(index == 0).accessibilityLabel(Text("上移"))
                        Button {
                            move(index, by: 1)
                        } label: {
                            Image(systemName: "chevron.down")
                        }
                        .buttonStyle(.borderless).disabled(index == relay.order.count - 1).accessibilityLabel(Text("下移"))
                    }
                }
                Caption("接力的助手使用它自己的登录。交接说明只包含需求、改过的文件、工作区状态和最近进展，不包含原会话的完整记录。")
            }
            if let issue { Text(verbatim: issue).foregroundStyle(PelorusTheme.danger).textSelection(.enabled) }
        }.onAppear { relay = AgentRelay.load(layout) }
    }

    private func move(_ index: Int, by offset: Int) {
        relay.order.swapAt(index, index + offset)
        save()
    }

    private func save() {
        do { try relay.save(layout); issue = nil } catch { issue = error.localizedDescription }
    }
}

struct CodexBotSettings: View {
    @Binding var expanded: SettingsPage?
    @State private var adding = false
    @State private var active = "default"
    @State private var names: [String] = []
    @State private var issue: String?
    @State private var name = ""
    @State private var explaining = false
    @State private var pending = false
    @State private var switching = CodexSwitching()
    private let profiles = BotProfiles(layout: CoreBridge.shared.layout)

    var body: some View {
        AccountPanel(page: .codex, expanded: $expanded, count: names.count, current: active) {
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    Text("执行账号")
                    Spacer()
                    Picker("执行账号", selection: Binding(get: { active }, set: select)) {
                        Text("系统默认").tag("default")
                        ForEach(names, id: \.self) { Text(verbatim: $0).tag($0) }
                    }.labelsHidden().fixedSize()
                }
                Text("影响接下来启动的 Codex Bot 任务，包括排队中的任务。未开启自动换号时，原生对话和终端继续使用系统登录。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    .frame(minWidth: 0, idealWidth: 420, maxWidth: .infinity, alignment: .leading)
            }
            PelorusTheme.border.frame(height: 1)
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    Text("自动换号并继续任务")
                    Button {
                        explaining = true
                    } label: {
                        Image(systemName: "info.circle")
                    }
                    .buttonStyle(.plain).foregroundStyle(PelorusTheme.subtle)
                    .accessibilityLabel(Text("额度用完时自动换号"))
                    .popover(isPresented: $explaining) {
                        Text("用量快到上限时，下一轮改用还有余量的账号；任务中途用完时，把同一个线程复制到下一个账号接着做。复制使用写时复制，不额外占空间。很大的线程改为在本地生成交接说明，不调用模型，可以少用很多 token。")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            .frame(width: 310).padding(16)
                    }
                    Spacer()
                    Toggle(
                        "自动换号并继续任务",
                        isOn: Binding(
                            get: { switching.enabled },
                            set: {
                                switching.enabled = $0; saveSwitching()
                            })
                    )
                    .labelsHidden()
                }
                if switching.enabled {
                    Stepper(
                        value: Binding(
                            get: { switching.sessionLimit },
                            set: {
                                switching.sessionLimit = $0; saveSwitching()
                            }),
                        in: 50...100, step: 5
                    ) {
                        Text(String(format: String(localized: "5 小时用量达到 %lld%% 时，下一轮换号"), Int(switching.sessionLimit)))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Stepper(
                        value: Binding(
                            get: { Double(switching.resumeLimit) },
                            set: {
                                switching.resumeLimit = Int($0); saveSwitching()
                            }),
                        in: 10_000...200_000, step: 10_000
                    ) {
                        Text(String(format: String(localized: "上下文不超过 %lldK 时完整续接，更大时改用交接说明"), switching.resumeLimit / 1000))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            PelorusTheme.border.frame(height: 1)
            Button {
                adding.toggle()
            } label: {
                Label(adding ? "收起" : "添加账号", systemImage: adding ? "chevron.up" : "plus")
                    .font(.body.weight(.medium)).foregroundStyle(PelorusTheme.accentText)
            }.buttonStyle(.plain)
            if adding {
                VStack(alignment: .leading, spacing: 10) {
                    TextField("名称，例如 studio", text: $name)
                    HStack {
                        Button("通过 Codex 登录") {
                            let chosen = name
                            let store = profiles
                            pending = true
                            Task {
                                defer { pending = false }
                                do {
                                    try await Task.detached { try store.signIn(chosen) }.value
                                    name = ""
                                    load()
                                } catch { issue = error.localizedDescription }
                            }
                        }.disabled(name.isEmpty || pending)
                        Button("刷新") { load() }
                        if pending { ProgressView().controlSize(.small) }
                    }
                    Text("用小写字母开头，可包含数字和短横线。登录由本机 Codex CLI 完成，完成后请手动选择执行账号。")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }.padding(.top, 8)
            }
            if let issue { Text(verbatim: issue).foregroundStyle(PelorusTheme.danger).textSelection(.enabled) }
        }.onAppear { load() }
    }

    private func select(_ name: String) {
        do {
            try profiles.select(name)
            load()
            ModelUsageBridge.shared.refresh(force: true)
        } catch { issue = error.localizedDescription }
    }

    private func saveSwitching() {
        do { try profiles.saveSwitching(switching) } catch { issue = error.localizedDescription }
    }

    private func load() {
        switching = profiles.switching()
        names = profiles.names()
        do { active = try profiles.active(); issue = nil } catch { issue = error.localizedDescription }
    }
}

struct AccountCenter: View {
    @EnvironmentObject private var app: AppState
    @State var expanded: SettingsPage?
    @ObservedObject private var usage = ModelUsageBridge.shared

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                HStack {
                    Label("本机用量", systemImage: "chart.bar")
                        .foregroundStyle(PelorusTheme.subtle)
                    Spacer()
                    Button {
                        usage.refresh(force: true)
                    } label: {
                        Label("刷新用量", systemImage: "arrow.clockwise")
                    }.buttonStyle(.plain).disabled(usage.isScanning)
                }.font(.callout).padding(.horizontal, 4)
                CodexBotSettings(expanded: $expanded)
                ClaudeAccountsView(expanded: $expanded)
                GeminiSettings(expanded: $expanded)
                Button { app.openSettings(.cloud) } label: {
                    HStack(spacing: 10) {
                        Label("添加其他模型服务商", systemImage: "plus.circle")
                            .fontWeight(.medium).foregroundStyle(PelorusTheme.accentText)
                        Spacer()
                        Text("云端 API").foregroundStyle(PelorusTheme.subtle)
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(PelorusTheme.subtle)
                    }
                    .padding(14).background(PelorusTheme.navSelected, in: RoundedRectangle(cornerRadius: 12))
                    .contentShape(Rectangle())
                }.buttonStyle(.plain)
                if let tool = StatusBar.tools(for: usage).first(where: { $0.id == .antigravity }) {
                    SettingsPanel {
                        HStack {
                            ProviderMark(name: tool.name, size: 22)
                            Text(verbatim: tool.name).font(TypeScale.section)
                            Spacer()
                            Text("仅用量").foregroundStyle(PelorusTheme.subtle)
                            AccountUsage(tool: tool)
                        }
                    }
                }
            }.padding(24)
        }
        .onAppear { if usage.snapshot == nil { usage.refresh() } }
    }
}

private struct AccountUsage: View {
    let tool: StatusBar.Tool?
    var body: some View {
        if let tool {
            VStack(spacing: 4) {
                if let reading = tool.session { meter("5 小时", reading) }
                if let reading = tool.weekly { meter("每周", reading) }
                if tool.weekly == nil && tool.session == nil {
                    HStack {
                        Text("今日 Token")
                        Text(verbatim: ModelUsageBridge.formatCompact(tool.tokensToday))
                    }
                }
            }.font(.caption).foregroundStyle(PelorusTheme.subtle)
        }
    }

    private func meter(_ title: LocalizedStringKey, _ reading: QuotaReading) -> some View {
        HStack {
            Text(title)
            ProgressView(value: min(1, max(0, reading.usedPercent / 100)))
                .tint(reading.usedPercent >= 90 ? PelorusTheme.danger : PelorusTheme.live)
                .frame(width: 64)
            Text(verbatim: "\(Int(reading.usedPercent.rounded()))%").monospacedDigit()
                .frame(width: 34, alignment: .trailing)
        }.help(Text("已用"))
    }
}

struct AccountPanel<Content: View>: View {
    let page: SettingsPage
    @Binding var expanded: SettingsPage?
    let count: Int
    let current: String
    @ViewBuilder var content: Content
    @ObservedObject private var usage = ModelUsageBridge.shared

    var body: some View {
        SettingsPanel {
            Button {
                expanded = expanded == page ? nil : page
            } label: {
                HStack(spacing: 12) {
                    ProviderMark(name: page.title, size: 23)
                    Text(verbatim: page.title).font(TypeScale.section)
                    Label(String(count), systemImage: "person.2").font(.caption).foregroundStyle(PelorusTheme.subtle)
                    Spacer(minLength: 4)
                    Text(verbatim: current == "default" ? String(localized: "系统默认") : current)
                        .font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                        .padding(.horizontal, 9).padding(.vertical, 4)
                        .background(PelorusTheme.surfaceMuted, in: Capsule())
                    AccountUsage(tool: StatusBar.tools(for: usage).first { $0.id.rawValue == page.rawValue })
                    Image(systemName: expanded == page ? "chevron.up" : "chevron.down")
                        .font(.caption.weight(.medium)).foregroundStyle(PelorusTheme.subtle)
                }.contentShape(Rectangle()).frame(minHeight: 34)
            }.buttonStyle(.plain)
            if expanded == page {
                PelorusTheme.border.frame(height: 1)
                content
            }
        }
        .toggleStyle(.switch).controlSize(.small)
    }
}
