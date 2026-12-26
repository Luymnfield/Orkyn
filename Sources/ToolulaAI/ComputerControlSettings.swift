import SwiftUI
import ToolulaCore

/// Computer control in Settings: what is ready, what macOS still has to grant, and which agents may use it.
struct ComputerControlSettings: View {
    @ObservedObject private var control = ComputerControl.shared
    @ObservedObject private var tools = AgentToolHost.shared
    @State private var coverage: [(NativeAgent, AgentCoverage)] = []
    @AppStorage(AgentBrowser.key) private var browser = AgentBrowser.builtIn
    @State private var egoApp: URL?
    @State private var confirmReset = false
    @State private var issue: String?

    private var state: (text: String, detail: LocalizedStringKey, color: Color) {
        if !control.enabled { return (String(localized: "已关闭"), "打开下面的开关后，助手和智能体可以在你要求时操作程序。", PelorusTheme.subtle) }
        if !control.axTrusted { return (String(localized: "需要授权"), "还缺少“辅助功能”权限，现在不能点击和输入。", PelorusTheme.amber) }
        if !control.screenAllowed { return (String(localized: "部分可用"), "可以读取窗口、点击和输入。允许屏幕录制后才能截图。", PelorusTheme.amber) }
        return (String(localized: "就绪"), "当你要求时，智能体可以查看并操作程序窗口。", PelorusTheme.live)
    }

    var body: some View {
        PreferenceList {
            SettingsPanel {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "checkmark.shield").foregroundStyle(PelorusTheme.accentText).frame(width: 20)
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 9) { Text("操作电脑").font(TypeScale.section); StatusBadge(text: state.text, color: state.color) }
                        Text(state.detail).font(.callout).foregroundStyle(PelorusTheme.subtle).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    Button { check() } label: { Label("刷新", systemImage: "arrow.clockwise") }
                }
                PreferenceSwitch("允许 AI 操作电脑上的程序", detail: "可以运行快捷指令和 AppleScript，读取窗口，点击、输入和截图。每个程序第一次使用前都会问你。", isOn: $control.enabled)
                FineRule()
                permission("accessibility", "辅助功能", "读取窗口里的按钮、点击和输入", control.axTrusted) {
                    if !control.axTrusted { control.requestAccessibility() }
                    ComputerControl.openSettings("Privacy_Accessibility")
                }
                FineRule()
                permission("camera.viewfinder", "屏幕录制", "截取程序窗口，让智能体看到画面", control.screenAllowed) {
                    if !control.screenAllowed { control.requestScreen() }
                    ComputerControl.openSettings("Privacy_ScreenCapture")
                }
                HStack {
                    Text("授权后如果状态没有变化，请重新打开 Orkyn。").font(.caption).foregroundStyle(PelorusTheme.subtle)
                    Spacer()
                    Button { confirmReset = true } label: { Text("重置访问权限").underline() }.buttonStyle(.plain).font(.callout).foregroundStyle(PelorusTheme.subtle)
                }
                if let issue { Text(verbatim: issue).font(.callout).foregroundStyle(PelorusTheme.danger).textSelection(.enabled) }
            }
            PreferenceGroup("AI 浏览器", "globe") {
                Picker("对话中的网页操作", selection: $browser) {
                    Text("内置浏览器").tag(AgentBrowser.builtIn)
                    Text(verbatim: "Chrome").tag(AgentBrowser.chrome)
                    Text(verbatim: "Ego Lite").tag(AgentBrowser.ego)
                }
                .pickerStyle(.segmented).labelsHidden()
                switch browser {
                case .builtIn:
                    Text("在 Orkyn 窗口中查看 AI 打开的网页。你也可以在这里登录。")
                        .font(.callout).foregroundStyle(PelorusTheme.subtle)
                case .chrome:
                    Text("使用 Chrome 当前的登录状态。请开启操作电脑，并在 Chrome 的开发者菜单中允许 Apple 事件中的 JavaScript。")
                        .font(.callout).foregroundStyle(PelorusTheme.subtle)
                    if !ChromeControl.installed { Text("这台 Mac 没有安装 Google Chrome。").foregroundStyle(PelorusTheme.amber) }
                case .ego:
                    HStack {
                        StatusBadge(text: egoApp == nil ? String(localized: "未安装") : String(localized: "已安装"),
                                    color: egoApp == nil ? PelorusTheme.amber : PelorusTheme.live)
                        Spacer()
                        if let egoApp {
                            Button { NSWorkspace.shared.open(egoApp) } label: { Label("打开 Ego Lite", systemImage: "arrow.up.forward.app") }
                        } else {
                            Link(destination: URL(string: "https://www.egolite.ai/")!) {
                                Label("下载 Ego Lite", systemImage: "arrow.up.right.square")
                            }
                        }
                    }
                    Text("首次使用前请打开 Ego Lite 完成设置。每个对话有独立的标签页，但会共享登录状态。遇到验证时，请在浏览器中完成后回到对话点「允许」。")
                        .font(.callout).foregroundStyle(PelorusTheme.subtle).fixedSize(horizontal: false, vertical: true)
                }
                Text("更改后请开始新一轮对话。不会改变默认浏览器或自动化任务。")
                    .font(.caption).foregroundStyle(PelorusTheme.subtle)
            }
            .onChange(of: browser) { EgoBrowser.shared.reset() }
            PreferenceGroup("智能体的 Orkyn 工具", "wrench.and.screwdriver") {
                PreferenceSwitch("让对话里的 Agent 使用 Orkyn 工具", detail: "Claude Code、Codex 等 Agent 可以直接画图、生成视频和音乐、修照片、操作电脑。操作每个程序前会在对话里问你一次。改动从下一条消息起生效。", isOn: $tools.enabled)
                FineRule()
                ForEach(coverage, id: \.0) { agent, state in
                    HStack(spacing: 10) {
                        ProviderMark(name: agent.name)
                        Text(verbatim: agent.name).font(.body.weight(.medium))
                        Spacer()
                        Text(verbatim: state.title).font(.callout).foregroundStyle(state.color)
                    }
                }
                Text("不需要另外安装技能。Orkyn 启动智能体时会自动带上这些工具。").font(.caption).foregroundStyle(PelorusTheme.subtle)
            }
            PreferenceGroup("安全规则", "hand.raised") {
                Text("不操作密码管理器、钥匙串和系统设置，也不往密码框里输入。操作时屏幕顶部会显示提示条，按 Esc 立即停止。")
                    .font(.callout).foregroundStyle(PelorusTheme.subtle).fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear(perform: check)
        .onChange(of: tools.enabled) { check() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in check() }
        .confirmationDialog("重置访问权限？", isPresented: $confirmReset) {
            Button("重置", role: .destructive) { reset() }
        } message: { Text("macOS 会撤销 Orkyn 的辅助功能和屏幕录制权限，各对话里已允许的程序也会重新询问。之后需要再次授权。") }
    }

    private func check() {
        egoApp = EgoCLI.application
        control.refreshPermissions()
        coverage = NativeAgent.allCases.map { ($0, AgentCoverage.of($0)) }
    }

    private func reset() {
        issue = nil
        tools.forgetApprovals()
        guard let id = Bundle.main.bundleIdentifier else { return }
        for service in ["Accessibility", "ScreenCapture"] {
            let (code, output) = Exporter.shell("/usr/bin/tccutil", ["reset", service, id])
            if code != 0 { issue = output }
        }
        check()
    }

    private func permission(_ icon: String, _ title: LocalizedStringKey, _ detail: LocalizedStringKey, _ granted: Bool, open: @escaping () -> Void) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon).foregroundStyle(PelorusTheme.subtle).frame(width: 20)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 9) {
                    Text(title).font(.body.weight(.medium))
                    StatusBadge(text: granted ? String(localized: "已授予") : String(localized: "未授予"), color: granted ? PelorusTheme.live : PelorusTheme.amber)
                }
                Text(detail).font(.callout).foregroundStyle(PelorusTheme.subtle)
            }
            Spacer()
            Button(action: open) { Label("打开", systemImage: "arrow.up.forward.square") }.accessibilityLabel(Text(title))
        }
    }
}
