import SwiftUI
import ToolulaCore

/// Unified SSH remote workspace panel: files (conflict-safe save), Git (diff/stage/commit), and quick command execution.
/// Unsaved file drafts survive connection drops and reconnects.
struct RemoteWorkspaceView: View {
    let workspace: SSHWorkspace
    let onOpenTerminal: () -> Void

    @State private var tab = 0
    @State private var hostInfo: RemoteHostInfo?
    @State private var files: [String] = []
    @State private var fileFilter = ""
    @State private var selectedFile: String?
    @State private var editorText = ""
    @State private var originalText = ""
    @State private var expectedSHA: String?
    @State private var gitStatus: RemoteGitStatus?
    @State private var selectedDiff = ""
    @State private var commitMessage = ""
    @State private var busy = false
    @State private var disconnected = false
    @State private var error: String?
    @State private var notice: String?

    private var client: SSHRemoteClient { SSHRemoteClient(workspace: workspace) }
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
            if let error {
                Text(verbatim: error).font(.caption).foregroundStyle(PelorusTheme.danger).textSelection(.enabled)
            }
            if let notice {
                Text(verbatim: notice).font(.caption).foregroundStyle(PelorusTheme.live)
            }
            Picker("远端视图", selection: $tab) {
                Text("远端文件").tag(0)
                Text("远端 Git").tag(1)
            }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: 220)

            if tab == 0 {
                filesPane
            } else {
                gitPane
            }
        }
        .padding(12)
        .pelorusCard()
        .task(id: workspace) { await connect() }
    }

    private var filesPane: some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 6) {
                TextField("筛选远端文件", text: $fileFilter).studioField()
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
                }
                .listStyle(.plain)
                .frame(minHeight: 200)
            }
            .frame(width: 190)

            VStack(alignment: .leading, spacing: 6) {
                if let selectedFile {
                    HStack {
                        Text(verbatim: selectedFile).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle)
                        if dirty { Text("未保存").font(.caption).foregroundStyle(PelorusTheme.amber) }
                        Spacer()
                        Button("重载") { Task { await openFile(selectedFile, discardDraft: true) } }
                            .controlSize(.small).buttonStyle(.studioSoft).disabled(busy)
                        Button("保存") { Task { await saveFile() } }
                            .controlSize(.small).buttonStyle(.pelorusPrimary).disabled(busy || !dirty)
                    }
                    TextEditor(text: $editorText)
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
                                    Button("取消暂存") { Task { await unstage(entry.path) } }.controlSize(.mini).buttonStyle(.studioSoft)
                                }
                                if entry.unstaged || entry.untracked {
                                    Button("暂存") { Task { await stage(entry.path) } }.controlSize(.mini).buttonStyle(.studioSoft)
                                }
                            }
                        }
                    }
                }.frame(maxHeight: 110)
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
        .onAppear { Task { await refreshGit() } }
    }

    private func connect() async {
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
        } catch {
            disconnected = true
            self.error = error.localizedDescription
        }
    }

    private func isConnectionError(_ error: Error) -> Bool {
        if case SSHRemoteError.timeout = error { return true }
        if case SSHRemoteError.failed(let code, _) = error, code == 255 { return true }
        return false
    }

    private func openFile(_ path: String, discardDraft: Bool = false) async {
        if !discardDraft, dirty, selectedFile != path {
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
            expectedSHA = file.sha256
            disconnected = false
        } catch {
            if isConnectionError(error) { disconnected = true }
            self.error = error.localizedDescription
        }
    }

    private func saveFile() async {
        guard let selectedFile else { return }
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
        do {
            selectedDiff = try await client.gitDiff(path: path, staged: staged)
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func stage(_ path: String) async {
        busy = true
        defer { busy = false }
        do {
            try await client.gitStage([path])
            gitStatus = try await client.gitStatus()
        } catch { self.error = error.localizedDescription }
    }

    private func unstage(_ path: String) async {
        busy = true
        defer { busy = false }
        do {
            try await client.gitUnstage([path])
            gitStatus = try await client.gitStatus()
        } catch { self.error = error.localizedDescription }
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
            notice = String(localized: "已在远端提交（\(String(sha.prefix(8)))）")
        } catch { self.error = error.localizedDescription }
    }
}
