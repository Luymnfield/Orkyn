import SwiftUI
import ToolulaCore

struct RemoteView: View {
    @ObservedObject var workbench = WorkbenchState.shared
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
    }
}

/// A terminal on another computer, through the SSH that macOS brings along.
private struct ServerPage: FormPage {
    @ObservedObject var workbench: WorkbenchState
    @EnvironmentObject var app: AppState
    @State private var host = ""
    @State private var port = ""
    @State private var path = ""
    @State private var known: [String] = []
    @State private var error: String?

    var body: some View {
        ScrollView {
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
                if let error { Text(verbatim: error).foregroundStyle(PelorusTheme.danger) }
                HStack(alignment: .bottom) {
                    hint("登录由系统自带的 SSH 处理，密码和密钥不经过 Orkyn。文件列表和 Git 仍然显示这台电脑上的内容。")
                    Spacer(minLength: 16)
                    Button("打开终端", action: open).buttonStyle(.pelorusPrimary).disabled(host.isEmpty || workbench.selectedWorktree == nil)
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
            error = nil
        }
    }

    private func open() {
        guard !host.isEmpty, workbench.selectedWorktree != nil else { return }
        guard let profile = try? SSHWorkspace(destination: host.trimmingCharacters(in: .whitespaces), port: port.isEmpty ? nil : (Int(port) ?? 0), directory: path) else {
            error = String(localized: "请检查服务器、端口和文件夹。文件夹要以 / 开头。")
            return
        }
        do {
            try workbench.openSSH(profile)
            if let id = workbench.selectedWorktreeId {
                UserDefaults.standard.set(try JSONEncoder().encode(profile), forKey: "sshWorkspace." + id)
            }
            app.section = .workspace
            error = nil
            WindowOpener.showMain()
        } catch { self.error = error.localizedDescription }
    }
}
