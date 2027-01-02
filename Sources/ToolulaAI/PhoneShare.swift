import CoreImage.CIFilterBuiltins
import SwiftUI
import ToolulaCore

/// What the phone may see right now. It goes on when the window closes and ends with Orkyn.
@MainActor
final class PhoneShare: ObservableObject {
    static let shared = PhoneShare()

    @Published private(set) var network: Tailscale.State?
    @Published private(set) var share: RemoteWorkspace?
    /// The address the phone opens. Nil until the way to the phone is open.
    @Published private(set) var address: URL?
    /// Tailscale asks its owner once, on its own website.
    @Published private(set) var permission: URL?
    @Published private(set) var name = ""
    @Published private(set) var writable = false
    @Published private(set) var port: UInt16?
    @Published var error: String?
    /// Set while notices go to the phone.
    @Published private(set) var push: WorkflowPush?
    /// Which workflows will be shared. Other places may choose it before they open the window.
    @Published var scope: WorkflowScope?
    /// Tests put a stand-in here.
    var executable: String? = Tailscale.find()

    private var notifications: Task<Void, Never>?
    private var server: PelorusDaemonServer?
    private var serve: TailscaleServe?

    func refresh() async {
        let path = executable
        network = await Task.detached { Tailscale.state(path) }.value
    }

    /// `direct` uses Tailscale. Otherwise the owner brings an SSH tunnel.
    func start(tree: WorktreeRecord?, session: AgentHistoryItem?, handle: String?, writable: Bool,
               allowFiles: Bool = false, allowGit: Bool = false, allowWorkspace: Bool = false, direct: Bool, workflows: WorkflowScope? = nil, push: WorkflowPush? = nil) {
        stop()
        guard let db = CoreBridge.shared.database else { return }
        do {
            let workflow: TeamWorkflow? = if case .one(let id) = workflows { WorkflowCenter.shared.runs.first { $0.id == id } } else { nil }
            if case .one = workflows, workflow == nil { throw AgentRunError.wrongSession }
            guard tree != nil || workflows != nil else { throw AgentRunError.wrongSession }
            let terminal = handle.flatMap { TerminalManager.shared.session(handle: $0) }
            guard terminal?.handle == handle else { throw AgentRunError.wrongSession }
            let scope = try RemoteWorkspace(db: db, worktree: tree?.id ?? "", session: session?.id, terminal: terminal,
                                            writable: writable, allowFiles: allowFiles, allowGit: allowGit, allowWorkspace: allowWorkspace, workflow: workflow?.id,
                                            allWorkflows: workflows == .all, notices: push?.endpoint)
            let listener = PelorusDaemonServer(db: db, layout: CoreBridge.shared.layout, port: 0, remote: scope)
            _ = try listener.start()
            server = listener
            share = scope
            port = listener.boundPort
            name = [tree.map { $0.displayName ?? $0.name }, session?.title, terminal?.info.title].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
            if let workflow {
                name = workflow.goal
            } else if workflows != nil { name = String(localized: "全部工作流") }
            if workflows != nil, let push {
                self.push = push
                notifications = Task { [weak self] in await self?.notify(push, scope) }
            }
            self.writable = writable
            if direct, let executable, case .ready(let host) = network {
                let way = TailscaleServe()
                serve = way
                let port = listener.boundPort
                try way.start(executable, host: host, port: port) { [weak self, weak way] event in
                    Task { @MainActor in
                        guard let self, let way, self.serve === way else { return }
                        self.receive(event, host: host, port: port)
                    }
                }
            } else if direct { throw CocoaError(.executableNotLoadable) } else {
                address = URL(string: "http://127.0.0.1:\(listener.boundPort)/")
                _ = scope.invite()
            }
        } catch {
            stop()
            self.error = error.localizedDescription
        }
    }

    private func notify(_ push: WorkflowPush, _ scope: RemoteWorkspace) async {
        var push = push, unsent: URLRequest?
        while !Task.isCancelled {
            if !scope.devices.isEmpty, let request = push.next(WorkflowCenter.shared.runs.filter { scope.shares($0.id) }) ?? unsent {
                do {
                    try await WorkflowPush.send(request)
                    if unsent != nil { error = nil }
                    unsent = nil
                } catch {
                    guard !Task.isCancelled else { return }
                    unsent = request
                    self.error = String(localized: "提醒没有送到，会自动再试。")
                    try? await Task.sleep(for: .seconds(25))
                }
            }
            try? await Task.sleep(for: .seconds(5))
        }
    }

    /// For the owner to see that notices arrive.
    func testNotice() async {
        guard let push else { return }
        do { try await WorkflowPush.send(push.request(String(localized: "测试提醒：手机已经能收到。"))); error = nil }
        catch { self.error = String(localized: "提醒没有送到。请检查网络。") }
    }

    private func receive(_ event: TailscaleServe.Event, host: String, port: UInt16) {
        switch event {
        case .ready(let url):
            server?.allow(authority: "\(host):\(port)")
            address = url
            permission = nil
            _ = share?.invite()
        case .permission(let url): permission = url
        case .ended(let text):
            stop()
            error = String(localized: "Tailscale 停止了共享。\(String(text.suffix(200)))")
        }
    }

    func stop() {
        notifications?.cancel()
        notifications = nil
        push = nil
        serve?.stop()
        serve = nil
        server?.stop()
        server = nil
        share = nil
        address = nil
        permission = nil
        port = nil
        error = nil
    }

    static func code(_ text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let image = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)),
              let picture = CIContext().createCGImage(image, from: image.extent) else { return nil }
        return NSImage(cgImage: picture, size: image.extent.size)
    }
}

/// In the status bar while something is shared, so that it is never forgotten.
struct PhoneShareNotice: View {
    @ObservedObject private var phone = PhoneShare.shared

    var body: some View {
        if phone.share != nil {
            Button { WindowOpener.open?(id: "remote") } label: {
                Label("手机共享中", systemImage: "iphone.radiowaves.left.and.right").foregroundStyle(PelorusTheme.accentText)
            }
            .buttonStyle(.plain).focusEffectDisabled().help(Text("查看或停止手机共享"))
        }
    }
}

enum WorkflowScope: Hashable { case all, one(UUID) }

struct PhonePage: FormPage {
    @ObservedObject var workbench: WorkbenchState
    @ObservedObject private var phone = PhoneShare.shared
    @State private var sessions: [AgentHistoryItem] = []
    @State private var session: UUID?
    @State private var handle: String?
    @ObservedObject private var center = WorkflowCenter.shared
    @State private var notices = false
    @State private var ownServer = false
    @State private var endpoint = ""
    @State private var tested = false
    @State private var writable = false
    @State private var allowFiles = false
    @State private var allowGit = false
    @State private var allowWorkspace = false
    @State private var other = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let error = phone.error {
                    Label { Text(verbatim: error).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: "exclamationmark.triangle") }
                        .foregroundStyle(PelorusTheme.danger)
                }
                if let share = phone.share { sharing(share) } else { choice; way; tunnel }
            }.padding(.bottom, 20)
        }
        .toggleStyle(.switch)
        .task { await watch() }
        .onChange(of: workbench.selectedWorktreeId, initial: true) { _, _ in reload() }
        // Deciding is what sharing workflows is for. The switch stays in sight.
        .onChange(of: phone.scope, initial: true) { _, scope in writable = scope != nil }
    }

    /// Signing in happens in another app, so the state is read again while this page is open.
    private func watch() async {
        while !Task.isCancelled {
            if phone.share == nil { await phone.refresh() }
            try? await Task.sleep(for: .seconds(5))
        }
    }

    private func reload() {
        allowWorkspace = false
        sessions = (try? CoreBridge.shared.database?.agentHistory(worktreeId: workbench.selectedWorktreeId ?? "")) ?? []
        session = sessions.first?.id
        handle = nil
    }

    private var workflow: WorkflowScope? { phone.scope }

    private var push: WorkflowPush? {
        guard workflow != nil, notices else { return nil }
        return ownServer ? WorkflowPush(endpoint) : .own()
    }

    // MARK: Before

    private var ready: Bool { if case .ready = phone.network { true } else { false } }
    private var nothing: Bool {
        if let workflow {
            if notices, ownServer, WorkflowPush(endpoint) == nil { return true }
            guard case .one(let id) = workflow else { return false }
            return !center.runs.contains { $0.id == id && !$0.state.terminal }
        }
        guard workbench.selectedWorktree != nil else { return true }
        return session == nil && handle == nil && !allowFiles && !allowGit
    }
    private var terminals: [TerminalInfo] { workbench.terminals.filter(\.running) }

    private var choice: some View {
        SettingsPanel {
            title("在手机上看什么", "iphone")
            row("工作流") {
                Picker("工作流", selection: $phone.scope) {
                    Text("不共享").tag(WorkflowScope?.none)
                    Text("全部工作流").tag(Optional(WorkflowScope.all))
                    ForEach(center.runs.filter { !$0.state.terminal || workflow == .one($0.id) }) { run in
                        Text(verbatim: run.goal + " · " + run.id.uuidString.prefix(6)).tag(Optional(WorkflowScope.one(run.id)))
                    }
                }.labelsHidden().frame(maxWidth: 300, alignment: .trailing)
            }
            if workflow != nil {
                Toggle("允许手机批准、验收和退回", isOn: $writable).controlSize(.small)
                hint("手机上能看到等你决定的步骤，包括要求、成果和文件。不会共享会话或终端。")
                Toggle("有事时推送到手机", isOn: $notices).controlSize(.small)
                if notices {
                    hint("经 ntfy 发送，只说有事等你，不含任何内容。手机要装免费的 ntfy 应用，连上后手机页面会带你设好。服务商能看到发送时间和网络地址。")
                    Toggle("用自己的 ntfy 服务器", isOn: $ownServer).controlSize(.small)
                    if ownServer {
                        SecureField("ntfy HTTPS 主题地址", text: $endpoint).studioField()
                        if !endpoint.isEmpty && WorkflowPush(endpoint) == nil { Text("请输入有效的 HTTPS 主题地址。") }
                    }
                }
            } else { workspaceChoice }
        }
    }

    @ViewBuilder private var workspaceChoice: some View {
            if sessions.isEmpty && terminals.isEmpty {
                hint("这个工作区还没有对话或终端，可仅开启文件或 Git 差异访问。")
            } else {
                row("对话") {
                    Picker("对话", selection: $session) {
                        Text("不共享").tag(nil as UUID?)
                        ForEach(sessions) { Text(verbatim: $0.title.isEmpty ? $0.provider.name : $0.title).tag(Optional($0.id)) }
                    }.labelsHidden().frame(maxWidth: 300, alignment: .trailing)
                }
                if !terminals.isEmpty {
                    row("终端") {
                        Picker("终端", selection: $handle) {
                            Text("不共享").tag(nil as String?)
                            ForEach(terminals) { Text(verbatim: $0.title).tag(Optional($0.handle)) }
                        }.labelsHidden().frame(maxWidth: 300, alignment: .trailing)
                    }
                }
            }
            Picker("手机可以做什么", selection: $writable) {
                Text("只能查看").tag(false)
                Text("可以发消息和批准").tag(true)
            }.pickerStyle(.segmented).labelsHidden()
            Toggle("允许手机访问文件", isOn: $allowFiles).controlSize(.small)
            Toggle("允许手机使用 Git", isOn: $allowGit).controlSize(.small)
            if workspaceEligible {
                Toggle("允许每台设备创建一个隔离工作区", isOn: $allowWorkspace).controlSize(.small)
                if allowWorkspace { hint("只使用当前提交。新任务需在 Mac 上批准。") }
            }
            if !writable {
                hint("手机上只能看，不能发送或修改任何东西。")
            } else {
                if allowFiles || allowGit { hint("手机可在授权范围内编辑文件或提交暂存改动（不直接推送到远端）。只给自己的手机打开。") }
                else if session != nil { hint("手机可以继续这段对话，也可以批准或拒绝它的请求。") }
                // A shared terminal always carries its own warning.
                if handle != nil { hint("手机还可以在这个终端里执行任何命令。只给自己的手机打开。") }
            }
    }

    private var way: some View {
        SettingsPanel {
            HStack {
                title("手机怎么连过来", "point.3.connected.trianglepath.dotted")
                Spacer()
                if ready { Label("已就绪", systemImage: "checkmark.circle.fill").foregroundStyle(PelorusTheme.live).font(.callout) }
            }
            switch phone.network {
            case nil: ProgressView().controlSize(.small)
            case .missing:
                hint("用 Tailscale 连接。它让你自己的设备之间直接加密通信，在外面也能用。电脑和手机各装一个，登录同一个账号。")
                Link(destination: URL(string: "https://tailscale.com/download")!) { Text("下载 Tailscale") }.buttonStyle(.pelorusPrimary)
            case .signedOut:
                hint("这台电脑已经装了 Tailscale，还没登录。登录后，手机也用同一个账号登录。")
                Button("打开 Tailscale") { openTailscale() }.buttonStyle(.pelorusPrimary)
            case .off:
                hint("Tailscale 没有打开。打开后会自动继续。")
                Button("打开 Tailscale") { openTailscale() }.buttonStyle(.pelorusPrimary)
            case .ready:
                hint("通过你自己的 Tailscale 网络加密连接。手机上也要打开 Tailscale，并登录同一个账号。")
                Button("显示二维码") { start(direct: true) }.buttonStyle(.pelorusPrimary).disabled(nothing)
            }
        }
    }

    private var tunnel: some View {
        SettingsPanel {
            fold("不用 Tailscale", "terminal", $other)
            if other {
                hint("适合会用 SSH 的人：在手机的 SSH 应用里把一个端口转发到这台 Mac，再用手机浏览器打开。")
                Button("用 SSH 隧道开始") { start(direct: false) }.buttonStyle(.studioSoft).disabled(nothing)
            }
        }
    }

    private var workspaceEligible: Bool {
        guard writable, session != nil, let tree = workbench.selectedWorktree else { return false }
        return workbench.projects.contains { $0.id == tree.projectId && $0.kind == .git }
    }

    private func start(direct: Bool) {
        if let workflow {
            guard !nothing else { return }
            phone.start(tree: nil, session: nil, handle: nil, writable: writable, direct: direct, workflows: workflow, push: push)
            return
        }
        guard let tree = workbench.selectedWorktree else { return }
        phone.start(tree: tree, session: sessions.first { $0.id == session }, handle: handle,
                    writable: writable, allowFiles: allowFiles, allowGit: allowGit, allowWorkspace: workspaceEligible && allowWorkspace, direct: direct)
    }

    private func openTailscale() {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "io.tailscale.ipn.macsys")
                ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: "io.tailscale.ipn.macos") else {
            NSWorkspace.shared.open(URL(string: "https://tailscale.com/download")!)
            return
        }
        NSWorkspace.shared.openApplication(at: app, configuration: .init())
    }

    // MARK: While sharing

    @ViewBuilder private func sharing(_ share: RemoteWorkspace) -> some View {
        SettingsPanel {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    title("正在共享", "iphone.radiowaves.left.and.right")
                    Text(verbatim: phone.name).foregroundStyle(PelorusTheme.subtle).lineLimit(2)
                    Text(phone.writable ? "可操作" : "只能查看").font(.callout).foregroundStyle(PelorusTheme.subtle)
                }
                Spacer()
                Button("停止共享", role: .destructive) { phone.stop() }.buttonStyle(.studioSoft)
            }
            hint("关掉这个窗口也会继续，退出 Orkyn 时停止。电脑睡眠时手机连不上。")
            if let push = phone.push {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("在手机的 ntfy 应用里订阅").font(.callout).foregroundStyle(PelorusTheme.subtle)
                        Text(verbatim: push.topic).font(.callout.monospaced()).textSelection(.enabled)
                    }
                    Spacer()
                    Button(tested ? "已发出" : "发一条测试提醒") { Task { await phone.testNotice(); tested = phone.error == nil } }.buttonStyle(.studioSoft)
                }
            }
        }
        if let url = phone.address {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                VStack(alignment: .leading, spacing: 14) {
                    connect(share, url)
                    if !share.devices.isEmpty { devices(share) }
                }
            }
        } else if let url = phone.permission {
            SettingsPanel {
                title("还要在 Tailscale 上允许一次", "hand.raised")
                hint("Tailscale 需要你同意给这台电脑开一个加密网址。在打开的网页上点同意，这里会自动继续。这台电脑在 Tailscale 里的名字会因此出现在公开的证书记录里，内容不会公开。")
                Link(destination: url) { Text("去允许") }.buttonStyle(.pelorusPrimary)
            }
        } else {
            HStack(spacing: 10) { ProgressView().controlSize(.small); Text("正在准备二维码…").foregroundStyle(PelorusTheme.subtle) }.padding(18)
        }
    }

    private func connect(_ share: RemoteWorkspace, _ url: URL) -> some View {
        let direct = url.scheme == "https"
        return SettingsPanel {
            if let invitation = share.pendingInvitation {
                let code = invitation.code
                HStack(alignment: .top, spacing: 20) {
                    if direct, let image = PhoneShare.code(url.absoluteString + "#" + code) {
                        Image(nsImage: image).interpolation(.none).resizable().frame(width: 176, height: 176)
                            .padding(8).background(.white, in: RoundedRectangle(cornerRadius: 12)).accessibilityLabel(Text("连接手机的二维码"))
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        if direct {
                            title("用手机相机扫一扫", "qrcode.viewfinder")
                            hint("扫开就连上了，不用输入。手机上要先打开 Tailscale。")
                            Text("也可以打开网址，再输入配对码：").font(.callout).foregroundStyle(PelorusTheme.subtle)
                        } else {
                            title("用 SSH 隧道连接", "terminal")
                            hint("把手机的本地端口转发到这台 Mac 的同一端口，保持连接，再打开网址并输入配对码。")
                            Text(verbatim: "127.0.0.1:\(String(phone.port ?? 0)) → 127.0.0.1:\(String(phone.port ?? 0))").font(.callout.monospaced()).textSelection(.enabled)
                        }
                        Text(verbatim: url.absoluteString).font(.callout.monospaced()).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        HStack {
                            Text(verbatim: code).font(.title2.monospacedDigit().weight(.semibold)).textSelection(.enabled)
                            Text(invitation.writable ? "可操作" : "只能查看").font(.caption)
                        }
                        if invitation.writable {
                            Button("换成只读配对码") { _ = share.invite(readOnly: true) }.buttonStyle(.studioSoft)
                        }
                        Text("两分钟内有效，只能用一次。").font(.caption).foregroundStyle(PelorusTheme.tertiary)
                    }
                }
            } else {
                HStack {
                    Text(share.devices.isEmpty ? "二维码已过期。" : "已连上。").foregroundStyle(PelorusTheme.subtle)
                    Spacer()
                    if phone.writable {
                        Button("只读配对码") { _ = share.invite(readOnly: true) }.buttonStyle(.studioSoft)
                    }
                    if share.devices.isEmpty { Button("换一个新的") { _ = share.invite() }.buttonStyle(.pelorusPrimary) }
                    else { Button("再连一台") { _ = share.invite() }.buttonStyle(.studioSoft) }
                }
            }
        }
    }

    private func devices(_ share: RemoteWorkspace) -> some View {
        SettingsPanel {
            title("已连接的手机", "checkmark.shield")
            ForEach(share.devices) { device in
                HStack {
                    Text(verbatim: device.name)
                    Text(verbatim: String(device.id.uuidString.prefix(4))).font(.caption.monospaced()).foregroundStyle(PelorusTheme.tertiary)
                    Spacer()
                    Text(device.online ? "在线" : "离线").font(.caption).foregroundStyle(PelorusTheme.subtle)
                    if phone.writable {
                        Toggle("可操作", isOn: Binding(get: { device.writable },
                            set: { share.setWritable($0, for: device.id) }))
                            .toggleStyle(.switch).controlSize(.small).fixedSize()
                    }
                    Button("断开", role: .destructive) { share.revoke(device.id) }.buttonStyle(.studioSoft)
                }
            }
        }
    }
}
