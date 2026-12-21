import SwiftUI
import ToolulaCore

struct RemoteView: View {
    @ObservedObject var workbench = WorkbenchState.shared
    @State private var page: Int

    init(initialPage: Int = 0) { _page = State(initialValue: initialPage) }

    var body: some View {
        VStack(spacing: 16) {
            HStack {
                Label("远程与设备", systemImage: "network").font(TypeScale.title)
                Spacer()
                Text(workbench.selectedWorktree?.name ?? String(localized: "请选择工作区")).foregroundStyle(.secondary)
            }
            Picker("连接方式", selection: $page) {
                Text("SSH").tag(0)
                Text("手机配对").tag(1)
                Text("模拟器").tag(2)
            }.pickerStyle(.segmented).labelsHidden()
            // Grouped forms report their unwrapped footer width as the ideal window width.
            // Size the pages from the window and keep the live sharing page mounted across tabs.
            GeometryReader { bounds in
                ZStack {
                    SSHForm(workbench: workbench)
                        .opacity(page == 0 ? 1 : 0).allowsHitTesting(page == 0)
                        .disabled(page != 0).accessibilityHidden(page != 0)
                    MobileSharing(workbench: workbench, visible: page == 1)
                        .opacity(page == 1 ? 1 : 0).allowsHitTesting(page == 1)
                        .disabled(page != 1).accessibilityHidden(page != 1)
                    if page == 2 { SimulatorPanel() }
                }
                .frame(width: bounds.size.width, height: bounds.size.height)
            }
        }
        .padding(24).background(PelorusTheme.canvas).tint(PelorusTheme.accent)
        .frame(minWidth: 570, minHeight: 535)
    }
}

private struct SSHForm: View {
    @ObservedObject var workbench: WorkbenchState
    @EnvironmentObject var app: AppState
    @State private var host = ""
    @State private var port = ""
    @State private var path = ""
    @State private var error: String?

    var body: some View {
        Form {
            Section {
                TextField("主机或 SSH 别名", text: $host, prompt: Text(verbatim: "user@host"))
                TextField("端口", text: $port, prompt: Text(verbatim: "22"))
                TextField("远程目录", text: $path, prompt: Text(verbatim: "/home/user/project"))
            } footer: {
                Text("登录和主机验证由系统 SSH 处理。目录留空时使用默认目录。文件树与 Git 仍指向本地工作区。")
            }
            Button("打开 SSH 终端") {
                do {
                    let profile = try SSHWorkspace(destination: host, port: port.isEmpty ? nil : (Int(port) ?? 0), directory: path)
                    try workbench.openSSH(profile)
                    if let id = workbench.selectedWorktreeId {
                        UserDefaults.standard.set(try JSONEncoder().encode(profile), forKey: "sshWorkspace." + id)
                    }
                    app.section = .workspace
                    error = nil
                    WindowOpener.showMain()
                } catch { self.error = error.localizedDescription }
            }.disabled(host.isEmpty || workbench.selectedWorktree == nil)
            if let error { Text(error).foregroundStyle(PelorusTheme.danger) }
        }.formStyle(.grouped).scrollContentBackground(.hidden)
        .frame(minWidth: 0, maxWidth: .infinity)
        .onChange(of: workbench.selectedWorktreeId, initial: true) { _, id in
            let data = id.flatMap { UserDefaults.standard.data(forKey: "sshWorkspace." + $0) }
            let saved = data.flatMap { try? JSONDecoder().decode(SSHWorkspace.self, from: $0) }
            host = saved?.destination ?? ""
            port = saved?.port.map(String.init) ?? ""
            path = saved?.directory ?? ""
            error = nil
        }
    }
}

private struct MobileSharing: View {
    @ObservedObject var workbench: WorkbenchState
    let visible: Bool
    @State private var sessions = [AgentHistoryItem]()
    @State private var session: UUID?
    @State private var handle: String?
    @State private var writable = false
    @State private var server: PelorusDaemonServer?
    @State private var share: RemoteWorkspace?
    @State private var error: String?
    @State private var sharedName = ""

    var body: some View {
        Form {
            if let share, let server {
                Section {
                    Text(sharedName).font(.headline)
                    Text(writable ? "允许发送消息、审批和操作所选终端" : "只读共享")
                    Text("在手机 SSH 客户端将本地端口转发到 Mac 的同一回环端口，保持隧道连接，再用手机浏览器打开以下地址。")
                    Text(verbatim: "127.0.0.1:\(server.boundPort) → 127.0.0.1:\(server.boundPort)")
                        .font(.body.monospaced())
                    Text(verbatim: "http://127.0.0.1:\(server.boundPort)/")
                        .textSelection(.enabled)
                }
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    VStack(alignment: .leading, spacing: 10) {
                        if let code = share.currentCode {
                            Text(verbatim: code).font(.title.monospacedDigit()).textSelection(.enabled)
                            Text("配对码两分钟内有效，仅可使用一次。").font(.caption)
                        }
                        Button("生成配对码") { _ = share.invite() }
                        ForEach(share.devices) { device in
                            HStack {
                                Text(device.name)
                                Text(device.id.uuidString.prefix(8)).foregroundStyle(.secondary)
                                Spacer()
                                Button("撤销", role: .destructive) { share.revoke(device.id) }
                            }
                        }
                    }
                }
                Button("停止共享并撤销所有配对", role: .destructive) { stop() }
            } else {
                Section {
                    Picker("Agent 会话", selection: $session) {
                        Text("不共享").tag(nil as UUID?)
                        ForEach(sessions) { s in Text(s.provider.name + " · " + s.title).tag(Optional(s.id)) }
                    }
                    Picker("终端", selection: $handle) {
                        Text("不共享").tag(nil as String?)
                        ForEach(workbench.terminals.filter(\.running)) { t in
                            Text(t.title + " · " + t.handle).tag(Optional(t.handle))
                        }
                    }
                    Toggle("允许手机操作和审批", isOn: $writable)
                } footer: {
                    Text("配对设备能读取所选会话和终端的近期内容。允许操作后，设备可以发送请求、批准工具调用，并在所选终端运行命令。关闭此窗口即停止共享。")
                }
                Button("开始共享") { start() }
                    .disabled(session == nil && handle == nil || workbench.selectedWorktree == nil)
            }
            if let error { Text(error).foregroundStyle(PelorusTheme.danger) }
        }.formStyle(.grouped).scrollContentBackground(.hidden)
        .frame(minWidth: 0, maxWidth: .infinity)
        .onChange(of: workbench.selectedWorktreeId, initial: true) { _, _ in stop() }
        .onChange(of: visible) { _, shown in
            if shown && server == nil { stop() }
        }
        .onDisappear { stop() }
    }

    private func start() {
        guard let db = CoreBridge.shared.database, let tree = workbench.selectedWorktree else { return }
        do {
            let terminal = handle.flatMap { TerminalManager.shared.session(handle: $0) }
            guard terminal?.handle == handle else { throw AgentRunError.wrongSession }
            let scope = try RemoteWorkspace(db: db, worktree: tree.id, session: session, terminal: terminal, writable: writable)
            let listener = PelorusDaemonServer(db: db, layout: CoreBridge.shared.layout, port: 0, remote: scope)
            _ = try listener.start()
            sharedName = [tree.name, sessions.first { $0.id == session }?.title, handle].compactMap { $0 }.joined(separator: " · ")
            share = scope
            server = listener
            _ = scope.invite()
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    private func stop() {
        server?.stop()
        server = nil
        share = nil
        session = nil
        handle = nil
        writable = false
        sessions = (try? CoreBridge.shared.database?.agentHistory(worktreeId: workbench.selectedWorktreeId ?? "")) ?? []
    }
}
