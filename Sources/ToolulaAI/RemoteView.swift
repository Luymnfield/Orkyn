import SwiftUI
import ToolulaCore

struct RemoteView: View {
    @ObservedObject var workbench = WorkbenchState.shared
    @ObservedObject private var phone = PhoneShare.shared
    @State private var page: Int

    private let simulators: Simulators

    init(initialPage: Int = 1, simulators: Simulators = .shared) {
        _page = State(initialValue: initialPage)
        self.simulators = simulators
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label("远程与设备", systemImage: "network").font(TypeScale.title)
                Spacer()
                Label { workbench.selectedWorktree.map { Text(verbatim: $0.displayName ?? $0.name) } ?? Text("请选择工作区") } icon: { Image(systemName: "folder") }
                    .foregroundStyle(PelorusTheme.subtle).lineLimit(1)
            }
            Picker("连接方式", selection: $page) {
                Text("手机").tag(1)
                Text("服务器").tag(0)
                Text("模拟器").tag(2)
            }.pickerStyle(.segmented).labelsHidden()
            Group {
                switch page {
                case 0: ServerPage(workbench: workbench)
                case 2: SimulatorPanel(workbench: workbench, model: simulators)
                default: PhonePage(workbench: workbench)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .padding(.horizontal, 24).padding(.top, 24).background(PelorusTheme.canvas).tint(PelorusTheme.accent)
        .frame(minWidth: 570, minHeight: 535)
        .onChange(of: phone.scope) { _, scope in if scope != nil { page = 1 } }
    }
}

/// Unified remote server workspace: SSH terminal, multi-port loopback forwards, remote file editor, and remote Git.
private struct ServerPage: FormPage {
    @ObservedObject var workbench: WorkbenchState
    @EnvironmentObject var app: AppState
    @State private var host = ""
    @State private var port = ""
    @State private var path = ""
    @State private var forwarding = false
    @State private var forwardsSpec = "3000:3000"
    @State private var known: [String] = []
    @State private var connectedProfile: SSHWorkspace?
    @State private var error: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                SettingsPanel {
                    title("在服务器上工作", "server.rack")
                    field("服务器") {
                        HStack(spacing: 8) {
                            TextField("服务器", text: $host, prompt: Text(verbatim: "user@example.com")).studioField().onSubmit(open)
                            if !known.isEmpty {
                                Menu("已保存的") { ForEach(known, id: \.self) { name in Button { host = name; port = "" } label: { Text(verbatim: name) } } }.fixedSize()
                            }
                        }
                    }
                    HStack(spacing: 14) {
                        field("打开哪个文件夹（可以不填）") { TextField("打开哪个文件夹（可以不填）", text: $path, prompt: Text(verbatim: "/home/me/project")).studioField().onSubmit(open) }
                        field("端口") { TextField("端口", text: $port, prompt: Text(verbatim: "22")).studioField().onSubmit(open) }.frame(width: 90)
                    }
                    Toggle("转发远端端口到本机", isOn: $forwarding).toggleStyle(.switch).controlSize(.small)
                    if forwarding {
                        field("端口映射（本机:远端，逗号分隔）") {
                            TextField("端口映射", text: $forwardsSpec, prompt: Text(verbatim: "3000:3000, 5173:5173")).studioField()
                        }
                        hint("连接后在本机访问 127.0.0.1 对应端口；支持多端口，关闭 SSH 会话后停止转发。")
                    }
                    if let error { Text(verbatim: error).foregroundStyle(PelorusTheme.danger) }
                    HStack(alignment: .bottom) {
                        hint("登录由系统自带的 SSH 处理，密码和密钥不经过 Orkyn。填入远端绝对路径后可直接管理远端文件与 Git。")
                        Spacer(minLength: 16)
                        Button("连接文件与 Git") { connectWorkspace() }.buttonStyle(.studioSoft).disabled(host.isEmpty || path.isEmpty)
                        Button("打开终端", action: open).buttonStyle(.pelorusPrimary).disabled(host.isEmpty || workbench.selectedWorktree == nil)
                    }
                }
                if let connectedProfile {
                    RemoteWorkspaceView(
                        workspace: connectedProfile,
                        forwards: forwarding ? ((try? SSHWorkspace.parseForwards(forwardsSpec)) ?? []) : [],
                        onOpenTerminal: open
                    )
                }
            }.padding(.bottom, 20)
        }
        .task { known = await Task.detached { SSHWorkspace.savedHosts() }.value }
        .onChange(of: workbench.selectedWorktreeId, initial: true) { _, id in
            let data = id.flatMap { UserDefaults.standard.data(forKey: "sshWorkspace." + $0) }
            let saved = data.flatMap { try? JSONDecoder().decode(SSHWorkspace.self, from: $0) }
            host = saved?.destination ?? ""
            port = saved?.port.map(String.init) ?? ""
            path = saved?.directory ?? ""
            forwarding = false
            connectedProfile = nil
            error = nil
        }
    }

    private func validatedProfile() -> SSHWorkspace? {
        guard let profile = try? SSHWorkspace(destination: host.trimmingCharacters(in: .whitespaces), port: port.isEmpty ? nil : (Int(port) ?? 0), directory: path) else {
            error = String(localized: "请检查服务器、端口和文件夹。文件夹要以 / 开头。")
            return nil
        }
        return profile
    }

    private func connectWorkspace() {
        guard let profile = validatedProfile(), !profile.directory.isEmpty else {
            error = String(localized: "请先填写以 / 开头的远端文件夹。")
            return
        }
        error = nil
        connectedProfile = profile
        if let id = workbench.selectedWorktreeId, let encoded = try? JSONEncoder().encode(profile) {
            UserDefaults.standard.set(encoded, forKey: "sshWorkspace." + id)
        }
    }

    private func open() {
        guard !host.isEmpty, workbench.selectedWorktree != nil, let profile = validatedProfile() else { return }
        do {
            let tunnels = forwarding ? try SSHWorkspace.parseForwards(forwardsSpec) : []
            try workbench.openSSH(profile, forwards: tunnels)
            if let id = workbench.selectedWorktreeId {
                UserDefaults.standard.set(try JSONEncoder().encode(profile), forKey: "sshWorkspace." + id)
            }
            app.section = .workspace
            error = nil
            WindowOpener.showMain()
        } catch { self.error = error.localizedDescription }
    }
}
