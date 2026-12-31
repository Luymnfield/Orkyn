import AppKit
import SwiftUI
import ToolulaCore

/// Unified SSH remote workspace panel: files (create & conflict-safe save), Git (diff/stage/commit),
/// port-forward health probes, and explicit remote command execution.
/// Unsaved file drafts survive connection drops and reconnects to the same workspace.
struct RemoteWorkspaceView: View {
    let workspace: SSHWorkspace
    let forwards: [SSHWorkspace.Forward]
    let sshBinary: String
    let onOpenTerminal: () -> Void

    @State private var tab: Int

    init(workspace: SSHWorkspace, forwards: [SSHWorkspace.Forward] = [],
         sshBinary: String = "/usr/bin/ssh", initialTab: Int = 0,
         onOpenTerminal: @escaping () -> Void) {
        self.workspace = workspace
        self.forwards = forwards
        self.sshBinary = sshBinary
        self.onOpenTerminal = onOpenTerminal
        _tab = State(initialValue: initialTab)
    }
    @State private var loadedWorkspace: SSHWorkspace?
    @State private var hostInfo: RemoteHostInfo?
    @State private var portStatuses: [SSHPortStatus] = []
    @State private var files: [String] = []
    @State private var fileFilter = ""
    @State private var newFilePath = ""
    @State private var selectedFile: String?
    @State private var editorText = ""
    @State private var originalText = ""
    @State private var expectedSHA: String?
    @State private var conflictingFile: RemoteFile?
    @State private var gitStatus: RemoteGitStatus?
    @State private var selectedDiff = ""
    @State private var commitMessage = ""
    @State private var commandText = ""
    @State private var commandTimeout: TimeInterval = 30
    @State private var commandHistory: [String] = []
    @State private var commandResult: RemoteCommandResult?
    @State private var job: LinuxWorkspaceJob?
    @State private var busy = false
    @State private var disconnected = false
    @State private var error: String?
    @State private var notice: String?

    private var client: SSHRemoteClient { SSHRemoteClient(workspace: workspace, sshBinary: sshBinary) }
    private var dirty: Bool { selectedFile != nil && editorText != originalText }
    private var filteredFiles: [String] {
        let q = fileFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        return q.isEmpty ? files : files.filter { $0.localizedCaseInsensitiveContains(q) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Circle().fill(disconnected ? PelorusTheme.danger : hostInfo != nil ? PelorusTheme.live : PelorusTheme.disabledText)
                    .frame(width: 7, height: 7)
                Text(verbatim: "\(workspace.destination):\(workspace.directory)")
                    .font(.caption.monospaced()).lineLimit(1).truncationMode(.middle)
                if let hostInfo {
                    Text(verbatim: hostInfo.system).font(.caption).foregroundStyle(PelorusTheme.subtle).lineLimit(1)
                }
                Spacer()
                if busy { ProgressView().controlSize(.mini) }
                Button("重新连接") { Task { await connect() } }.controlSize(.small).buttonStyle(.studioSoft).disabled(busy)
                Button("打开终端", action: onOpenTerminal).controlSize(.small).buttonStyle(.studioSoft)
            }
            if !forwards.isEmpty {
                portHealthStrip
            }
            if let error {
                Text(verbatim: error).font(.caption).foregroundStyle(PelorusTheme.danger).textSelection(.enabled)
            }
            if let notice {
                Text(verbatim: notice).font(.caption).foregroundStyle(PelorusTheme.live)
            }
            Picker("远端视图", selection: $tab) {
                Text("远端文件").tag(0)
                Text("远端 Git").tag(1)
                Text("命令").tag(2)
                if hostInfo?.system.hasPrefix("Linux ") == true {
                    Text("常驻助手").tag(3)
                }
            }.pickerStyle(.segmented).labelsHidden().frame(width: 370)

            switch tab {
            case 1: gitPane.frame(minHeight: 220, alignment: .top)
            case 3 where hostInfo?.system.hasPrefix("Linux ") == true:
                LinuxAgentPanel(agent: LinuxResidentAgent(client: client))
                    .id(workspace.destination + ":" + String(workspace.port ?? 22) + workspace.directory)
            case 2: commandPane.frame(minHeight: 220, alignment: .top)
            default: filesPane
            }
        }
        .padding(12)
        .pelorusCard()
        .task(id: workspace) { await connect() }
        .task(id: forwards.map { "\($0.local):\($0.remote)" }.joined(separator: ",")) {
            if loadedWorkspace == workspace {
                await refreshPorts()
            }
        }
    }

    private var portHealthStrip: some View {
        HStack(spacing: 8) {
            ForEach(portStatuses.isEmpty ? forwards.map { SSHPortStatus(local: $0.local, remote: $0.remote, listening: false) } : portStatuses) { status in
                HStack(spacing: 4) {
                    Circle().fill(status.listening ? PelorusTheme.live : PelorusTheme.amber)
                        .frame(width: 6, height: 6)
                    Text(verbatim: "127.0.0.1:\(status.local) → \(status.remote)")
                        .font(.caption2.monospaced())
                    Text(status.listening ? "监听中" : "未监听")
                        .font(.caption2)
                        .foregroundStyle(status.listening ? PelorusTheme.live : PelorusTheme.subtle)
                }
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(PelorusTheme.canvas, in: Capsule())
            }
            Spacer()
            Button("检测端口") { Task { await refreshPorts() } }
                .controlSize(.mini).buttonStyle(.studioSoft)
        }
    }

    private var filesPane: some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 6) {
                TextField("筛选远端文件", text: $fileFilter).studioField()
                HStack(spacing: 6) {
                    TextField("新建文件路径", text: $newFilePath).studioField().onSubmit { Task { await createFile() } }
                    Button("新建") { Task { await createFile() } }
                        .buttonStyle(.studioSoft)
                        .disabled(busy || newFilePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                List(filteredFiles, id: \.self) { path in
                    Button {
                        Task { await openFile(path) }
                    } label: {
                        Text(verbatim: path)
                            .font(.caption.monospaced())
                            .lineLimit(1).truncationMode(.head)
                            .foregroundStyle(selectedFile == path ? PelorusTheme.accentText : PelorusTheme.ink)
                    }
                    .buttonStyle(.plain)
                    .listRowBackground(Color.clear)
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .padding(4)
                .background(PelorusTheme.canvas, in: RoundedRectangle(cornerRadius: 6))
                .frame(minHeight: 190)
            }
            .frame(width: 210)

            VStack(alignment: .leading, spacing: 6) {
                if let selectedFile {
                    HStack {
                        Text(verbatim: selectedFile).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle)
                        if dirty { Text("未保存").font(.caption).foregroundStyle(PelorusTheme.amber) }
                        Spacer()
                        Button("重载") { Task { await openFile(selectedFile, discardDraft: true) } }
                            .controlSize(.small).buttonStyle(.studioSoft).disabled(busy)
                        Button("保存") { Task { await saveFile() } }
                            .controlSize(.small).buttonStyle(.pelorusPrimary).disabled(busy || !dirty || conflictingFile != nil)
                    }
                    if let remote = conflictingFile {
                        HStack {
                            Text("远端文件").font(.caption.bold())
                            Text(verbatim: String(remote.sha256.prefix(10))).font(.caption.monospaced())
                            Spacer()
                            Button("保留草稿，基于最新版本编辑") {
                                originalText = remote.content
                                expectedSHA = remote.sha256
                                conflictingFile = nil
                                error = nil
                            }.buttonStyle(.studioSoft).controlSize(.small).disabled(busy)
                        }
                        ScrollView([.vertical, .horizontal]) {
                            Text(verbatim: remote.content).font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled).padding(6)
                        }.frame(maxWidth: .infinity, minHeight: 80, maxHeight: 150, alignment: .topLeading)
                            .background(PelorusTheme.canvas, in: RoundedRectangle(cornerRadius: 6))
                    }
                    TextEditor(text: $editorText)
                        .disabled(busy)
                        .font(.system(.caption, design: .monospaced))
                        .frame(minHeight: 200)
                        .padding(4)
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(PelorusTheme.borderStrong))
                } else {
                    Text("选择左侧文件开始查看或编辑。保存前会校验远端 SHA-256，防止覆盖外部修改。")
                        .font(.caption).foregroundStyle(PelorusTheme.subtle)
                        .frame(maxWidth: .infinity, minHeight: 200, alignment: .center)
                }
            }
        }
    }

    private var gitPane: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if let gitStatus {
                    Text(verbatim: "\(gitStatus.branch ?? "HEAD") · \(gitStatus.head.map { String($0.prefix(8)) } ?? "—")")
                        .font(.caption.monospaced())
                    if let div = gitStatus.divergence {
                        Text(verbatim: div).font(.caption.monospaced()).foregroundStyle(PelorusTheme.subtle)
                    }
                }
                Spacer()
                Button("刷新") { Task { await refreshGit() } }.controlSize(.small).buttonStyle(.studioSoft).disabled(busy)
            }
            if let gitStatus, !gitStatus.entries.isEmpty {
                ScrollView {
                    VStack(spacing: 4) {
                        ForEach(gitStatus.entries) { entry in
                            HStack(spacing: 6) {
                                Text(verbatim: entry.conflict ? "U" : "\(entry.index)\(entry.working)")
                                    .font(.caption.monospaced()).foregroundStyle(entry.conflict ? PelorusTheme.danger : PelorusTheme.subtle)
                                Button {
                                    Task { await loadDiff(entry.path, staged: entry.staged && !entry.unstaged) }
                                } label: {
                                    Text(verbatim: entry.path).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle)
                                }.buttonStyle(.plain)
                                Spacer()
                                if entry.staged {
                                    Button("取消暂存") { Task { await unstage(entry.path) } }.controlSize(.mini).buttonStyle(.studioSoft).disabled(busy)
                                }
                                if entry.unstaged || entry.untracked {
                                    Button("暂存") { Task { await stage(entry.path) } }.controlSize(.mini).buttonStyle(.studioSoft).disabled(busy)
                                }
                            }
                            .padding(.vertical, 3).padding(.horizontal, 6)
                        }
                    }
                }
                .frame(height: min(max(CGFloat(gitStatus.entries.count) * 30 + 8, 38), 150))
                .background(PelorusTheme.canvas, in: RoundedRectangle(cornerRadius: 6))
            } else if hostInfo?.isGitRepo == true {
                Text("远端工作区干净。").font(.caption).foregroundStyle(PelorusTheme.subtle)
            } else {
                Text("此远端目录不是 Git 仓库。").font(.caption).foregroundStyle(PelorusTheme.subtle)
            }
            if !selectedDiff.isEmpty {
                ScrollView([.vertical, .horizontal]) {
                    Text(verbatim: selectedDiff).font(.caption.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 110)
                .padding(6)
                .background(PelorusTheme.canvas, in: RoundedRectangle(cornerRadius: 6))
            }
            if let gitStatus, !gitStatus.staged.isEmpty {
                HStack(spacing: 8) {
                    TextField("远端提交说明", text: $commitMessage).studioField()
                    Button("提交") { Task { await commit() } }
                        .controlSize(.small).buttonStyle(.pelorusPrimary)
                        .disabled(busy || commitMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .onAppear {
            if !busy, hostInfo?.isGitRepo == true {
                Task { await refreshGit() }
            }
        }
    }

    private var commandPane: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                TextField("输入要在远端目录执行的命令", text: $commandText)
                    .studioField()
                    .onSubmit { Task { await executeCommand() } }
                Picker("超时", selection: $commandTimeout) {
                    Text(verbatim: "15s").tag(TimeInterval(15))
                    Text(verbatim: "30s").tag(TimeInterval(30))
                    Text(verbatim: "60s").tag(TimeInterval(60))
                    Text(verbatim: "120s").tag(TimeInterval(120))
                }.labelsHidden().frame(width: 72)
                Button("运行") { Task { await executeCommand() } }
                    .controlSize(.small).buttonStyle(.pelorusPrimary)
                    .disabled(busy || commandText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            Text("命令通过系统 SSH 在远端目录以你的远端账号权限执行。")
                .font(.caption2).foregroundStyle(PelorusTheme.subtle)
            if hostInfo?.system.hasPrefix("Linux ") == true {
                linuxJobPane
            }
            if !commandHistory.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(commandHistory, id: \.self) { item in
                            Button { commandText = item } label: {
                                Text(verbatim: item).font(.caption2.monospaced()).lineLimit(1)
                            }.controlSize(.mini).buttonStyle(.studioSoft)
                        }
                    }
                }
            }
            if let result = commandResult {
                HStack(spacing: 8) {
                    Text(verbatim: "exit \(result.exitCode)")
                        .font(.caption.monospaced())
                        .foregroundStyle(result.exitCode == 0 ? PelorusTheme.live : PelorusTheme.danger)
                    if result.truncated {
                        Text("输出已截断（最多 1 MiB）").font(.caption2).foregroundStyle(PelorusTheme.amber)
                    }
                    Spacer()
                    Button("复制输出") {
                        let combined = [result.stdout, result.stderr].filter { !$0.isEmpty }.joined(separator: "\n")
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(combined, forType: .string)
                        notice = String(localized: "已复制命令输出")
                    }.controlSize(.mini).buttonStyle(.studioSoft)
                    Button("清空") { commandResult = nil }.controlSize(.mini).buttonStyle(.studioSoft)
                }
                ScrollView([.vertical, .horizontal]) {
                    VStack(alignment: .leading, spacing: 6) {
                        if !result.stdout.isEmpty {
                            Text(verbatim: String(result.stdout.prefix(65536)))
                                .font(.caption.monospaced()).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        if !result.stderr.isEmpty {
                            Text(verbatim: String(result.stderr.prefix(16384)))
                                .font(.caption.monospaced()).foregroundStyle(PelorusTheme.danger).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        if result.stdout.isEmpty && result.stderr.isEmpty {
                            Text("无输出").font(.caption).foregroundStyle(PelorusTheme.subtle)
                        }
                    }
                }
                .frame(minHeight: 130, maxHeight: 200)
                .padding(6)
                .background(PelorusTheme.canvas, in: RoundedRectangle(cornerRadius: 6))
            } else {
                Text("输入命令后点击“运行”查看远端退出码与输出。")
                    .font(.caption).foregroundStyle(PelorusTheme.subtle)
                    .frame(maxWidth: .infinity, minHeight: 130, alignment: .center)
            }
        }
    }

    private var linuxJobPane: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                if let job {
                    switch job.state {
                    case .running: Label("后台运行中", systemImage: "clock")
                    case .interrupted: Label("已中断", systemImage: "exclamationmark.triangle")
                    case .finished(let status):
                        Text(verbatim: "exit \(status)").foregroundStyle(status == 0 ? PelorusTheme.live : PelorusTheme.danger)
                    }
                    if job.truncated { Text(verbatim: "… 64 KiB") }
                    Spacer()
                    if job.state != .running {
                        Button("移除记录") { Task { await updateJob(.remove) } }
                    }
                } else {
                    Button("后台运行") { Task { await updateJob(.launch) } }
                        .disabled(commandText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Text("断开后继续运行，沿用上方超时。远端保留前 64 KiB 输出。")
                        .foregroundStyle(PelorusTheme.subtle)
                    Spacer()
                }
                Button("刷新运行状态") { Task { await updateJob(.refresh) } }
            }
            .font(.caption).buttonStyle(.studioSoft).controlSize(.small).disabled(busy)
            if let job, !job.output.isEmpty {
                ScrollView([.vertical, .horizontal]) {
                    Text(verbatim: job.output).font(.caption.monospaced()).textSelection(.enabled).padding(6)
                }
                .frame(maxWidth: .infinity, minHeight: 65, maxHeight: 150, alignment: .topLeading)
                .background(PelorusTheme.canvas, in: RoundedRectangle(cornerRadius: 6))
            }
        }
        .task(id: job?.state == .running && !disconnected) {
            while job?.state == .running && !disconnected {
                do { try await Task.sleep(for: .seconds(5)) } catch { break }
                if !busy { await updateJob(.refresh) }
            }
        }
    }

    private enum JobAction { case launch, refresh, remove }

    private func updateJob(_ action: JobAction) async {
        guard !busy, loadedWorkspace == workspace else { return }
        busy = true
        defer { if loadedWorkspace == workspace { busy = false } }
        if action != .refresh { error = nil; notice = nil }
        do {
            switch action {
            case .launch: try await client.launchLinuxJob(commandText, timeout: Int(commandTimeout))
            case .remove: try await client.clearLinuxJob()
            case .refresh: break
            }
            let latest = try await client.linuxJob()
            guard loadedWorkspace == workspace else { return }
            job = latest
            disconnected = false
        } catch {
            guard loadedWorkspace == workspace else { return }
            if isConnectionError(error) { disconnected = true }
            self.error = error.localizedDescription
        }
    }

    private func resetForNewWorkspace() {
        hostInfo = nil
        files = []
        fileFilter = ""
        newFilePath = ""
        selectedFile = nil
        editorText = ""
        originalText = ""
        expectedSHA = nil
        conflictingFile = nil
        gitStatus = nil
        selectedDiff = ""
        commitMessage = ""
        commandResult = nil
        job = nil
        commandText = ""
        commandHistory = []
    }

    private func connect() async {
        let switchedWorkspace = loadedWorkspace != workspace
        if switchedWorkspace {
            resetForNewWorkspace()
            loadedWorkspace = workspace
        }
        busy = true
        defer { busy = false }
        error = nil
        notice = nil
        do {
            let info = try await client.probe()
            hostInfo = info
            disconnected = false
            files = try await client.listFiles()
            if info.isGitRepo {
                gitStatus = try await client.gitStatus()
            } else {
                gitStatus = nil
            }
            await refreshPorts()
            if info.system.hasPrefix("Linux ") {
                let latest = try await client.linuxJob()
                guard loadedWorkspace == workspace else { return }
                job = latest
            }
            if let selectedFile {
                do {
                    let latest = try await client.readFile(path: selectedFile)
                    if dirty && latest.sha256 != expectedSHA && latest.content != editorText {
                        conflictingFile = latest
                        error = SSHRemoteError.conflict.localizedDescription
                    } else {
                        if !dirty { editorText = latest.content }
                        originalText = latest.content
                        expectedSHA = latest.sha256
                        conflictingFile = nil
                    }
                } catch {
                    disconnected = isConnectionError(error)
                    self.error = error.localizedDescription
                }
            }
        } catch {
            disconnected = true
            self.error = error.localizedDescription
        }
    }

    private func refreshPorts() async {
        guard !forwards.isEmpty else { portStatuses = []; return }
        portStatuses = await SSHPortHealth.probe(forwards: forwards)
    }

    private func isConnectionError(_ error: Error) -> Bool {
        if case SSHRemoteError.timeout = error { return true }
        if case SSHRemoteError.failed(let code, _) = error, code == 255 { return true }
        return false
    }

    private func openFile(_ path: String, discardDraft: Bool = false) async {
        if !discardDraft, dirty {
            if selectedFile == path { return }
            error = String(localized: "请先保存或重载当前远端文件的修改。")
            return
        }
        busy = true
        defer { busy = false }
        error = nil
        notice = nil
        do {
            let file = try await client.readFile(path: path)
            selectedFile = file.path
            editorText = file.content
            originalText = file.content
            conflictingFile = nil
            expectedSHA = file.sha256
            disconnected = false
        } catch {
            if isConnectionError(error) { disconnected = true }
            self.error = error.localizedDescription
        }
    }

    private func createFile() async {
        let raw = newFilePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return }
        if dirty {
            error = String(localized: "请先保存或重载当前远端文件的修改。")
            return
        }
        busy = true
        defer { busy = false }
        error = nil
        notice = nil
        do {
            let rel = try SSHRemoteClient.validateRelativePath(raw)
            let createdSHA = try await client.writeFile(path: rel, content: "", expectedSHA256: nil)
            newFilePath = ""
            selectedFile = rel
            editorText = ""
            originalText = ""
            conflictingFile = nil
            expectedSHA = createdSHA
            disconnected = false
            files = try await client.listFiles()
            if hostInfo?.isGitRepo == true { gitStatus = try? await client.gitStatus() }
            notice = String(localized: "已在远端创建文件")
        } catch {
            if isConnectionError(error) { disconnected = true }
            self.error = error.localizedDescription
        }
    }

    private func saveFile() async {
        guard let selectedFile, conflictingFile == nil else { return }
        busy = true
        defer { busy = false }
        error = nil
        notice = nil
        do {
            let newSHA = try await client.writeFile(path: selectedFile, content: editorText, expectedSHA256: expectedSHA)
            expectedSHA = newSHA
            originalText = editorText
            disconnected = false
            notice = String(localized: "已保存到远端（SHA-256 校验通过）")
            if hostInfo?.isGitRepo == true { gitStatus = try? await client.gitStatus() }
        } catch {
            if isConnectionError(error) { disconnected = true }
            if error as? SSHRemoteError == .conflict {
                conflictingFile = try? await client.readFile(path: selectedFile)
            }
            // Keep `editorText` and `expectedSHA` intact on conflict or disconnect so drafts are never lost.
            self.error = error.localizedDescription
        }
    }

    private func refreshGit() async {
        guard hostInfo?.isGitRepo == true else { return }
        busy = true
        defer { busy = false }
        error = nil
        do {
            gitStatus = try await client.gitStatus()
            disconnected = false
        } catch {
            if isConnectionError(error) { disconnected = true }
            self.error = error.localizedDescription
        }
    }

    private func loadDiff(_ path: String, staged: Bool) async {
        busy = true
        defer { busy = false }
        error = nil
        do {
            selectedDiff = try await client.gitDiff(path: path, staged: staged)
            disconnected = false
        } catch {
            if isConnectionError(error) { disconnected = true }
            self.error = error.localizedDescription
        }
    }

    private func stage(_ path: String) async {
        busy = true
        defer { busy = false }
        error = nil
        notice = nil
        do {
            try await client.gitStage([path])
            gitStatus = try await client.gitStatus()
            disconnected = false
        } catch {
            if isConnectionError(error) { disconnected = true }
            self.error = error.localizedDescription
        }
    }

    private func unstage(_ path: String) async {
        busy = true
        defer { busy = false }
        error = nil
        notice = nil
        do {
            try await client.gitUnstage([path])
            gitStatus = try await client.gitStatus()
            disconnected = false
        } catch {
            if isConnectionError(error) { disconnected = true }
            self.error = error.localizedDescription
        }
    }

    private func commit() async {
        busy = true
        defer { busy = false }
        error = nil
        notice = nil
        do {
            let sha = try await client.gitCommit(message: commitMessage)
            commitMessage = ""
            selectedDiff = ""
            gitStatus = try await client.gitStatus()
            disconnected = false
            notice = String(localized: "已在远端提交（\(String(sha.prefix(8)))）")
        } catch {
            if isConnectionError(error) { disconnected = true }
            self.error = error.localizedDescription
        }
    }

    private func executeCommand() async {
        let cmd = commandText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cmd.isEmpty else { return }
        busy = true
        defer { busy = false }
        error = nil
        notice = nil
        do {
            let result = try await client.runCommand(cmd, timeout: commandTimeout)
            commandResult = result
            commandHistory.removeAll { $0 == cmd }
            commandHistory.insert(cmd, at: 0)
            if commandHistory.count > 8 { commandHistory = Array(commandHistory.prefix(8)) }
            disconnected = false
            if hostInfo?.isGitRepo == true { gitStatus = try? await client.gitStatus() }
        } catch {
            if isConnectionError(error) { disconnected = true }
            self.error = error.localizedDescription
        }
    }
}
