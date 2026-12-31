import SwiftUI
import ToolulaCore
import UniformTypeIdentifiers

/// Simulated phones: what runs, with its picture, and what can be started.
struct SimulatorPanel: FormPage {
    @ObservedObject var workbench: WorkbenchState
    @ObservedObject var model = Simulators.shared
    @State private var all = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let notice = model.notice { note(notice) }
                if model.loaded {
                    ForEach(model.awake) { AwakeDevice(model: model, workbench: workbench, device: $0) }
                    if !model.asleep.isEmpty { asleep }
                    if model.tools.xcode == nil { needsXcode } else if !model.hasIOS { needsIOS }
                    if !model.hasAndroid { android }
                } else {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity).padding(.top, 80).accessibilityLabel(Text("正在查找模拟器"))
                }
            }.padding(.bottom, 20)
        }
        .task { await model.watch() }
    }

    private func note(_ notice: Simulators.Notice) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            Image(systemName: notice.problem ? "exclamationmark.triangle" : "checkmark.circle").accessibilityHidden(true)
                .foregroundStyle(notice.problem ? PelorusTheme.danger : PelorusTheme.live)
            Text(verbatim: notice.text).lineLimit(4).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            Button { model.notice = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain).foregroundStyle(PelorusTheme.tertiary).accessibilityLabel(Text("关闭"))
        }
        .padding(.horizontal, 14).padding(.vertical, 11).background(PelorusTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: Radius.card))
    }

    // MARK: Devices that are off

    private var asleep: some View {
        let shown = all ? model.asleep : Array(model.asleep.prefix(5)), first = model.awake.isEmpty ? shown.first?.id : nil
        return SettingsPanel {
            title(model.awake.isEmpty ? "启动一台模拟器" : "再启动一台", "iphone")
            VStack(spacing: 0) {
                ForEach(shown) { device in
                    if device.id != shown.first?.id { FineRule() }
                    HStack(spacing: 12) {
                        DeviceIcon(device: device)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: device.name).fontWeight(.medium).lineLimit(1)
                            HStack(spacing: 0) {
                                Text(verbatim: device.system)
                                if !device.lastUsed.isEmpty, device.id == first { Text(verbatim: " · ") + Text("上次用的") }
                            }.font(.callout).foregroundStyle(PelorusTheme.subtle)
                        }
                        Spacer(minLength: 12)
                        if model.isStarting(device) {
                            ProgressView().controlSize(.small)
                            Text("正在启动…").font(.callout).foregroundStyle(PelorusTheme.subtle)
                        } else if device.id == first {
                            Button("启动") { Task { await model.start(device) } }.buttonStyle(.pelorusPrimary)
                        } else {
                            Button("启动") { Task { await model.start(device) } }.buttonStyle(.studioSoft)
                        }
                    }.padding(.vertical, 10).accessibilityElement(children: .contain)
                }
            }
            if !model.starting.isEmpty { hint("第一次启动可能要一两分钟。") }
            if model.asleep.count > 5 {
                Button(all ? "收起" : "显示全部") { withAnimation(.easeOut(duration: 0.15)) { all.toggle() } }.buttonStyle(.plain).foregroundStyle(PelorusTheme.accentText)
            }
        }
    }

    // MARK: What is missing

    private var needsXcode: some View {
        SettingsPanel {
            title("iPhone 模拟器需要 Xcode", "hammer")
            hint("Xcode 是 Apple 的免费开发工具。装好并打开一次之后，这里会自动显示你的模拟器。")
            Link("在 App Store 里打开 Xcode", destination: URL(string: "macappstore://apps.apple.com/app/id497799835")!).buttonStyle(.pelorusPrimary)
        }
    }

    private var needsIOS: some View {
        SettingsPanel {
            title("还差一步：下载 iOS 模拟器", "arrow.down.circle")
            switch model.download {
            case .none:
                hint("Xcode 已经装好，但还没有 iOS 系统。它由 Apple 提供，大约需要 10 GB 空间。")
                Button("下载 iOS 模拟器") { model.downloadIOS() }.buttonStyle(.pelorusPrimary)
            case .running(let level):
                HStack(spacing: 14) {
                    ZStack {
                        Circle().fill(PelorusTheme.surfaceMuted)
                        Water(level: level ?? 0.05, wave: 22, height: 2).fill(PelorusTheme.accent.opacity(0.75)).clipShape(Circle())
                        Circle().strokeBorder(PelorusTheme.border)
                    }.frame(width: 44, height: 44).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        if let level { Text("正在下载 \("\(Int(level * 100))%")").fontWeight(.medium).monospacedDigit() } else { Text("正在准备下载…").fontWeight(.medium) }
                        hint("可以关掉这个窗口，下载会继续。请先不要退出 Orkyn。")
                    }
                    Spacer(minLength: 8)
                    Button("取消") { model.cancelDownload() }.buttonStyle(.studioSoft)
                }
            case .failed(let reason):
                Text("下载没有完成。").foregroundStyle(PelorusTheme.danger)
                if !reason.isEmpty { Text(verbatim: reason).font(.callout).foregroundStyle(PelorusTheme.subtle).textSelection(.enabled).lineLimit(4) }
                Button("再试一次") { model.downloadIOS() }.buttonStyle(.pelorusPrimary)
            }
        }
    }

    private var android: some View {
        HStack(spacing: 12) {
            hint("也想用 Android？在 Android Studio 里创建一台设备，它会自动出现在这里。")
            Spacer(minLength: 8)
            Link("获取 Android Studio", destination: URL(string: "https://developer.android.com/studio")!).buttonStyle(.studioSoft).fixedSize()
        }.padding(.horizontal, 18)
    }
}

private struct DeviceIcon: View {
    let device: SimulatorDevice
    var body: some View {
        Image(systemName: device.tablet ? "ipad" : device.platform == .ios ? "iphone" : "smartphone").font(.system(size: 16)).foregroundStyle(PelorusTheme.subtle)
            .frame(width: 34, height: 34).background(PelorusTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: 10)).accessibilityHidden(true)
    }
}

/// A running device: its screen, and what to do with it.
private struct AwakeDevice: View {
    @ObservedObject var model: Simulators
    @ObservedObject var workbench: WorkbenchState
    @EnvironmentObject var app: AppState
    let device: SimulatorDevice
    @State private var address = ""
    @State private var dropping = false
    @State private var stopping = false
    @State private var interactive = false

    private var busy: Bool { model.busy[device.id] != nil }

    var body: some View {
        HStack(alignment: .top, spacing: 20) {
            screen
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: device.name).font(TypeScale.section).lineLimit(2)
                        HStack(spacing: 6) {
                            StatusDot(color: PelorusTheme.live, size: 7)
                            if let what = model.busy[device.id] { Text(what) } else { Text(verbatim: device.system + " · ") + Text("正在运行") }
                        }.font(.callout).foregroundStyle(PelorusTheme.subtle)
                    }
                    Spacer(minLength: 8)
                    Menu {
                        Button("复制截图") { Task { await copy() } }
                        Button("切换浅色和深色") { Task { await model.switchAppearance(device) } }
                        Divider()
                        Button("关机…") { stopping = true }
                    } label: { Image(systemName: "ellipsis.circle").accessibilityLabel(Text("更多操作")).foregroundStyle(PelorusTheme.subtle) }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).tint(PelorusTheme.ink).fixedSize()
                }
                HStack(spacing: 8) {
                    Button { Task { await showAgent() } } label: { Label("给 AI 看", systemImage: "sparkles") }.buttonStyle(.pelorusPrimary)
                        .disabled(workbench.selectedWorktree == nil)
                        .help(Text(workbench.selectedWorktree == nil ? "请先选择工作区" : "把现在的画面放进对话，你再写要改什么"))
                    Button("存截图") { Task { await save() } }.buttonStyle(.studioSoft)
                    if device.platform == .ios { Button("打开窗口") { Task { await model.show(device) } }.buttonStyle(.studioSoft) }
                }.lineLimit(1).fixedSize()
                if device.platform == .android {
                    HStack(spacing: 8) {
                        Toggle("触控预览", isOn: $interactive).toggleStyle(.switch).controlSize(.small)
                        Spacer()
                        Button("返回") { Task { await model.input(.back, on: device) } }
                        Button("主屏幕") { Task { await model.input(.home, on: device) } }
                        Button("最近任务") { Task { await model.input(.recent, on: device) } }
                    }.controlSize(.small)
                    if interactive { Text("在画面上点按或拖动。").font(.caption).foregroundStyle(PelorusTheme.subtle) }
                }
                HStack(spacing: 8) {
                    TextField("打开网址", text: $address, prompt: Text("打开网址，例如 localhost:3000")).studioField().onSubmit(visit)
                    Button("打开", action: visit).buttonStyle(.studioSoft).disabled(address.isEmpty)
                }
                Button(action: choose) {
                    HStack(spacing: 10) {
                        Image(systemName: "square.and.arrow.down").foregroundStyle(PelorusTheme.accentText).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("安装 App")
                            Text(device.platform == .ios ? "把 .app 拖到这里，或点击选择" : "把 .apk 拖到这里，或点击选择").font(.callout).foregroundStyle(PelorusTheme.subtle)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(12).frame(maxWidth: .infinity).contentShape(Rectangle())
                    .overlay(RoundedRectangle(cornerRadius: Radius.card).strokeBorder(dropping ? PelorusTheme.accent : PelorusTheme.borderStrong, style: StrokeStyle(lineWidth: 1, dash: [5, 4])))
                }.buttonStyle(.plain)
            }.disabled(busy)
        }
        .padding(18).pelorusCard()
        .onDrop(of: [.fileURL], isTargeted: $dropping) { providers in
            guard let provider = providers.first, !busy else { return false }
            Task {
                if let data = await provider.data(.fileURL), let file = URL(dataRepresentation: data, relativeTo: nil) { await model.install(file, on: device) }
            }
            return true
        }
        .alert("关闭 \(device.name)？", isPresented: $stopping) {
            Button("取消", role: .cancel) {}
            Button("关机") { Task { await model.stop(device) } }
        } message: { Text("里面的 App 和数据会保留。") }
    }

    private var size: CGSize {
        let ratio = model.pictures[device.id].map { CGFloat($0.width) / CGFloat($0.height) } ?? (device.tablet ? 0.75 : 0.46)
        return ratio > 210 / 320 ? CGSize(width: 210, height: 210 / ratio) : CGSize(width: 320 * ratio, height: 320)
    }

    @ViewBuilder private var screen: some View {
        if device.platform == .android, interactive, let picture = model.pictures[device.id] {
            let preview = size
            Image(decorative: picture, scale: 1).resizable().scaledToFit()
                .frame(width: preview.width, height: preview.height)
                .clipShape(RoundedRectangle(cornerRadius: 18))
                .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(PelorusTheme.accent, lineWidth: 2))
                .contentShape(RoundedRectangle(cornerRadius: 18))
                .gesture(DragGesture(minimumDistance: 0).onEnded { value in
                    guard !busy else { return }
                    let action = SimulatorTools.AndroidInput.touch(from: value.startLocation, to: value.location, preview: preview)
                    Task { await model.input(action, on: device) }
                })
                .accessibilityLabel(Text("触控预览"))
        } else { still }
    }

    private var still: some View {
        Button { Task { await model.show(device) } } label: {
            Group {
                if let picture = model.pictures[device.id] {
                    Image(decorative: picture, scale: 1).resizable().scaledToFit()
                } else {
                    PelorusTheme.surfaceMuted.aspectRatio(device.tablet ? 0.75 : 0.46, contentMode: .fit).overlay { ProgressView().controlSize(.small) }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 18)).overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(PelorusTheme.borderStrong))
            .frame(width: size.width, height: size.height)
        }
        .buttonStyle(.plain).disabled(device.platform != .ios || busy)
        .help(Text(device.platform == .ios ? "点击打开模拟器窗口" : "当前画面")).accessibilityLabel(Text("当前画面"))
    }

    private func visit() { Task { await model.visit(address, on: device) } }

    private func choose() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = device.platform == .ios ? [.applicationBundle] : [UTType(filenameExtension: "apk")].compactMap { $0 }
        guard panel.runModal() == .OK, let file = panel.url else { return }
        Task { await model.install(file, on: device) }
    }

    private func copy() async {
        guard let data = await model.picture(device) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setData(data, forType: .png)
        model.notice = .init(text: String(localized: "已复制"))
    }

    private func save() async {
        guard let data = await model.picture(device) else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = device.name + ".png"
        guard panel.runModal() == .OK, let file = panel.url else { return }
        do { try data.write(to: file); model.notice = .init(text: String(localized: "已保存")) } catch { model.notice = .init(text: error.localizedDescription, problem: true) }
    }

    private func showAgent() async {
        guard let data = await model.picture(device), workbench.showAgent(data, name: device.name + ".png") else { return }
        app.section = .workspace
        WindowOpener.showMain()
    }
}

extension WorkbenchState {
    /// Puts a picture into the conversation in front, or into a new one. Nothing is sent.
    func showAgent(_ picture: Data, name: String) -> Bool {
        func front() -> UUID? {
            let leaf = focusedLeaf
            if case .agent(let id)? = leaf.tabs.first(where: { $0.id == leaf.activeTabId })?.kind { return id }
            return nil
        }
        if front() == nil { openAgent(AgentPreferences.offered.first ?? .claude) }
        guard let tree = selectedWorktree, let id = front(), let agent = try? AgentWorkspace.shared.controller(id: id, worktree: tree) else { return false }
        showTaskBoard = false
        showFleetBoard = false
        showBotsBoard = false
        agent.add(picture, name: name)
        return true
    }
}
