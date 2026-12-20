import SwiftUI
import ToolulaCore

struct GitChangesView: View {
    let tree: WorktreeRecord
    @ObservedObject var workbench: WorkbenchState
    @State private var branches: [String] = []
    @State private var remotes: [GitRemote] = []
    @State private var newBranch = ""
    @State private var creating = false
    @State private var push: (GitRemote, GitSnapshot)?
    @State private var issue: String?
    @State private var refsIssue: String?
    @State private var pushed: String?

    private var message: Binding<String> {
        Binding(get: { workbench.gitMessages[tree.id] ?? "" }, set: { workbench.gitMessages[tree.id] = $0 })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let error = issue ?? workbench.gitError ?? refsIssue {
                Text(verbatim: error).foregroundStyle(PelorusTheme.amber).textSelection(.enabled).font(.caption)
            }
            if let snapshot = workbench.gitSnapshot, snapshot.root == tree.path {
                branchBar(snapshot)
                if let pushed { Text(verbatim: pushed).font(.caption).foregroundStyle(PelorusTheme.live) }
                if snapshot.merging {
                    Label("正在合并分支", systemImage: "arrow.triangle.merge").font(.caption).foregroundStyle(PelorusTheme.amber)
                }
                if snapshot.changes.isEmpty && !snapshot.merging {
                    Text("工作区干净，没有未提交的修改。").font(.caption).foregroundStyle(.secondary)
                } else {
                    group("冲突", snapshot.conflicts, snapshot, staged: false)
                    group("已暂存", snapshot.staged, snapshot, staged: true)
                    group("未暂存", snapshot.unstaged, snapshot, staged: false)
                    TextField("提交说明", text: message, axis: .vertical)
                        .lineLimit(1...4).textFieldStyle(.roundedBorder)
                    Button { run(.commit(message.wrappedValue), snapshot) } label: {
                        Label("提交已暂存的更改", systemImage: "checkmark").frame(maxWidth: .infinity)
                    }.buttonStyle(.pelorusPrimary)
                        .disabled((snapshot.staged.isEmpty && !snapshot.merging) || !snapshot.conflicts.isEmpty ||
                                  message.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            } else if workbench.gitError == nil { ProgressView().controlSize(.small) }
        }
        .disabled(workbench.gitBusy)
        .task(id: workbench.gitRevision) {
            let git = GitWorkbench(root: tree.path)
            do {
                let refs = try await Task.detached { (try git.branches(), try git.remotes()) }.value
                guard !Task.isCancelled else { return }
                (branches, remotes) = refs
                refsIssue = nil
            } catch { if !Task.isCancelled { refsIssue = error.localizedDescription } }
        }
        .alert("新建并切换分支", isPresented: $creating) {
            TextField("分支名称", text: $newBranch)
            Button("创建") {
                if let state = workbench.gitSnapshot { run(.create(newBranch), state) }
            }
            Button("取消", role: .cancel) {}
        }
        .alert("确认推送", isPresented: Binding(get: { push != nil }, set: { if !$0 { push = nil } }),
               presenting: push) { target in
            Button("推送") { run(.push(target.0), target.1) }
            Button("取消", role: .cancel) {}
        } message: { target in
            Text(verbatim: "\(target.0.display)\n\(target.1.branch ?? "") · \(target.1.head?.prefix(12) ?? "")")
        }
    }

    private func branchBar(_ state: GitSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Menu {
                    Button("新建并切换分支") { newBranch = ""; creating = true }
                    Divider()
                    ForEach(branches, id: \.self) { name in
                        Button { run(.switchTo(name), state) } label: { Text(verbatim: name) }
                            .disabled(name == state.branch)
                    }
                } label: {
                    Label { Text(verbatim: state.branch ?? "HEAD").lineLimit(1).truncationMode(.middle) }
                        icon: { Image(systemName: "arrow.triangle.branch") }
                }.menuStyle(.borderlessButton).tint(PelorusTheme.ink).disabled(!state.conflicts.isEmpty || state.merging)
                if workbench.gitBusy { ProgressView().controlSize(.mini) }
            }
            HStack {
                Text(verbatim: [state.head.map { String($0.prefix(8)) }, state.upstream, state.divergence].compactMap { $0 }.joined(separator: "  "))
                    .font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                Menu {
                    ForEach(remotes, id: \.name) { remote in
                        Button { push = (remote, state) } label: { Text(verbatim: remote.display) }
                    }
                } label: { Label("推送", systemImage: "arrow.up") }
                    .fixedSize().controlSize(.small)
                    .disabled(remotes.isEmpty || state.head == nil || state.branch == nil || !state.conflicts.isEmpty)
            }
        }
    }

    @ViewBuilder private func group(_ title: LocalizedStringKey, _ items: [GitChange], _ state: GitSnapshot, staged: Bool) -> some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(title).font(.callout.weight(.medium))
                    Text(verbatim: "\(items.count)").foregroundStyle(.secondary).font(.caption.monospacedDigit())
                }
                ForEach(items) { file in
                    HStack(spacing: 6) {
                        Button { workbench.openDiffTab(path: file.path, staged: staged) } label: {
                            HStack {
                                Text(verbatim: file.conflict ? "!" : staged ? file.index : file.working)
                                    .font(.caption.monospaced().bold()).frame(width: 14)
                                    .foregroundStyle(file.conflict ? PelorusTheme.amber : staged ? PelorusTheme.live : PelorusTheme.accentText)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(verbatim: (file.path as NSString).lastPathComponent).font(.callout)
                                    if file.path.contains("/") {
                                        Text(verbatim: (file.path as NSString).deletingLastPathComponent)
                                            .font(.caption2).foregroundStyle(.secondary)
                                    }
                                }.lineLimit(1).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain).help(Text(verbatim: file.path))
                        if file.conflict {
                            Button { workbench.openFileTab(path: file.path) } label: { Image(systemName: "pencil") }
                                .accessibilityLabel(Text("编辑文件"))
                            Button("标记已解决") { run(.resolve(file.path), state) }
                        } else {
                            Button { run(staged ? .unstage(file.path) : .stage(file.path), state) } label: {
                                Image(systemName: staged ? "minus" : "plus").frame(width: 18, height: 17)
                            }.help(staged ? "取消暂存" : "暂存").accessibilityLabel(Text(staged ? "取消暂存" : "暂存"))
                        }
                    }.controlSize(.small).padding(.vertical, 4).padding(.horizontal, 6)
                        .background(PelorusTheme.surface, in: RoundedRectangle(cornerRadius: 6))
                }
            }
        }
    }

    private func run(_ action: GitAction, _ state: GitSnapshot) {
        guard let manager = CoreBridge.shared.workspaces, !workbench.gitBusy, workbench.selectedWorktreeId == tree.id else { return }
        issue = nil
        pushed = nil
        switch action {
        case .unstage, .push: break
        default:
            if EditorRegistry.shared.hasDraft(in: tree.id) {
                issue = String(localized: "请先保存工作区内的编辑草稿。")
                return
            }
        }
        workbench.gitBusy = true
        let id = tree.id
        Task {
            defer {
                workbench.gitBusy = false
                workbench.gitRevision = UUID()
                workbench.refreshRuntimeMetrics()
            }
            do {
                try await Task.detached { try manager.applyGit(action, treeID: id, expected: state) }.value
                if case .commit = action { workbench.gitMessages[id] = nil }
                if case .push(let remote) = action { pushed = "✓ \(remote.name) · \(state.head?.prefix(8) ?? "")" }
            } catch { issue = error.localizedDescription }
        }
    }
}
