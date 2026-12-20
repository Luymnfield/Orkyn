import SwiftUI
import ToolulaCore

struct GitHubReader: View {
    let detail: GitHubDetail
    let tree: WorktreeRecord
    let leaf: UUID
    @ObservedObject var workbench: WorkbenchState
    @Binding var composer: GitHubComposer.Context?
    private var item: GitHubItem { detail.item }
    private var state: GitSnapshot? {
        guard let snapshot = workbench.gitSnapshot, snapshot.root == tree.path else { return nil }
        return snapshot
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                overview
                if let state, let head = state.head { actions(state, head: head) }
                if !detail.warnings.isEmpty {
                    Text(verbatim: detail.warnings.joined(separator: "\n")).font(.caption).foregroundStyle(PelorusTheme.amber)
                }
                if detail.truncated {
                    Text("每类最多显示 100 条，完整内容请在 GitHub 查看。").font(.caption).foregroundStyle(.secondary)
                }
                if let body = item.body, !body.isEmpty {
                    Text(verbatim: String(body.prefix(6000))).textSelection(.enabled).font(.callout).lineSpacing(3)
                    if body.count > 6000 { Text("内容已截断").font(.caption).foregroundStyle(.secondary) }
                }
                if item.section != .issues { checks }
                if !detail.comments.isEmpty { discussion }
                if !detail.files.isEmpty { files }
            }.padding(20).frame(maxWidth: 850, alignment: .leading).frame(maxWidth: .infinity)
        }
    }

    private var overview: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(verbatim: "\(item.section.rawValue) \(item.reference)").font(.caption.monospaced().bold())
                GitHubStateBadge(state: item.result)
                Spacer()
                Link(destination: item.url(in: detail.repository)) {
                    Label("GitHub", systemImage: "arrow.up.right.square")
                }.font(.caption).foregroundStyle(PelorusTheme.accentText)
            }
            Text(verbatim: item.heading).font(.title2.weight(.semibold)).textSelection(.enabled)
            if let head = item.head, let base = item.base {
                Text(verbatim: "\(head.label ?? head.ref)  →  \(base.ref)   ·   \(head.sha.prefix(8))")
                    .font(.caption.monospaced()).foregroundStyle(PelorusTheme.subtle).textSelection(.enabled)
            } else {
                Text(verbatim: [item.name, item.headBranch, item.headSha.map { String($0.prefix(8)) }, item.user?.login,
                                String(item.updatedAt.prefix(10))].compactMap { $0 }.joined(separator: "  ·  "))
                    .font(.caption).foregroundStyle(PelorusTheme.subtle)
            }
        }
    }

    private func actions(_ snapshot: GitSnapshot, head: String) -> some View {
        let matches = item.section == .issues || item.sha == head
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Menu {
                    ForEach(NativeAgent.allCases, id: \.self) { provider in
                        Button {
                            do {
                                let prompt = try detail.prompt(repair: false, base: head)
                                workbench.openAgent(provider, inLeaf: leaf, draft: prompt)
                            } catch { workbench.lastError = error.localizedDescription }
                        } label: { Text(verbatim: provider.name) }
                    }
                } label: { Label("审查草稿", systemImage: "text.bubble") }.fixedSize()
                if item.number != nil {
                    Button("写评论") { composer = .init(repo: detail.repository, state: snapshot, kind: .comment(detail)) }
                }
                Spacer(minLength: 0)
                Button("隔离修复") { composer = .init(repo: detail.repository, state: snapshot, kind: .repair(detail)) }
                    .buttonStyle(.pelorusPrimary).disabled(!matches)
            }.controlSize(.small)
            if !matches {
                Text("本地提交与 GitHub 不同。切换到对应提交后可隔离修复。")
                    .font(.caption).foregroundStyle(PelorusTheme.amber)
            }
        }
    }

    private var checks: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("持续集成", systemImage: "checkmark.circle").font(.headline)
                Spacer()
                if detail.active { Text("每 45 秒更新").font(.caption).foregroundStyle(.secondary) }
            }
            if detail.checks.isEmpty { Text("暂无可显示的检查").font(.callout).foregroundStyle(.secondary) }
            ForEach(detail.checks) { check in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(verbatim: check.name).font(.callout).lineLimit(3)
                        Spacer()
                        GitHubStateBadge(state: check.result)
                    }
                    if !check.failedSteps.isEmpty {
                        Text(verbatim: check.failedSteps.joined(separator: "\n"))
                            .font(.caption.monospaced()).foregroundStyle(PelorusTheme.removedLine).textSelection(.enabled)
                    }
                }.padding(12).background(PelorusTheme.surface, in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    private var discussion: some View {
        Group {
            Label("审查与讨论", systemImage: "bubble.left.and.bubble.right").font(.headline)
            ForEach(Array(detail.comments.enumerated()), id: \.offset) { _, comment in
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(verbatim: comment.user?.login ?? "GitHub").font(.callout.weight(.medium))
                        if let status = comment.state { GitHubStateBadge(state: status) }
                        Spacer()
                        Text(verbatim: String((comment.createdAt ?? comment.submittedAt ?? "").prefix(10)))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if let location = comment.location {
                        if let path = comment.path, let line = comment.line, line > 0, comment.side != "LEFT",
                           canOpen(path), comment.commitId == item.sha {
                            Button { workbench.openFileTab(path: path, line: line, inLeaf: leaf) }
                                label: { Text(verbatim: location) }.buttonStyle(.link).font(.caption.monospaced())
                        } else { Text(verbatim: location).font(.caption.monospaced()).foregroundStyle(.secondary) }
                    }
                    if let body = comment.body, !body.isEmpty {
                        Text(verbatim: body).textSelection(.enabled).font(.callout).lineSpacing(2)
                    }
                }.padding(12).background(PelorusTheme.surface, in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    private func canOpen(_ path: String) -> Bool {
        guard let state, state.head == item.sha, state.head != nil, !state.changes.contains(where: { $0.path == path })
        else { return false }
        return detail.files.contains { $0.filename == path && $0.safePath && $0.status != "removed" }
    }

    private var files: some View {
        Group {
            Label("变更文件", systemImage: "doc.on.doc").font(.headline)
            ForEach(detail.files) { file in
                DisclosureGroup {
                    if canOpen(file.filename) {
                        Button("打开本地文件") { workbench.openFileTab(path: file.filename, inLeaf: leaf) }.controlSize(.small)
                    }
                    if let patch = file.patch {
                        ScrollView(.horizontal) {
                            Text(verbatim: patch).font(.caption.monospaced()).fixedSize().textSelection(.enabled)
                        }.padding(.vertical, 8)
                    } else { Text("GitHub 未提供文本差异。").font(.caption) }
                } label: {
                    HStack {
                        Text(verbatim: file.filename).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text(verbatim: "+\(file.additions)").foregroundStyle(PelorusTheme.live)
                        Text(verbatim: "−\(file.deletions)").foregroundStyle(PelorusTheme.removedLine)
                    }.font(.caption.monospacedDigit())
                }
            }
        }
    }
}

struct GitHubComposer: View {
    struct Context: Identifiable {
        enum Kind { case draft, comment(GitHubDetail), repair(GitHubDetail) }
        let id = UUID()
        let repo: GitHubRepository
        let state: GitSnapshot
        let kind: Kind
    }
    let context: Context
    let tree: WorktreeRecord
    @ObservedObject var workbench: WorkbenchState
    let published: (URL) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var account: String?
    @State private var branch = ""
    @State private var title = ""
    @State private var message = ""
    @State private var provider = NativeAgent.allCases.first { $0.executable != nil } ?? .claude
    @State private var busy = false
    @State private var error: String?
    @State private var confirm = false

    private var disabled: Bool {
        switch context.kind {
        case .repair: return provider.executable == nil
        case .draft: return account == nil || branch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || branch == context.state.branch || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .comment: return account == nil || message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(verbatim: context.repo.name).font(.headline)
            switch context.kind {
            case .draft:
                Text(verbatim: "\(context.state.branch ?? "")  ·  \(context.state.head?.prefix(10) ?? "")").font(.callout.monospaced())
                TextField("目标分支", text: $branch)
                TextField("PR 标题", text: $title)
                Text("只发布已推送的提交，本地未提交的修改不会上传。").font(.caption)
            case .comment(let detail), .repair(let detail):
                Text(verbatim: "\(detail.item.reference)  \(detail.item.heading)").lineLimit(3)
            }
            if case .repair = context.kind {
                Picker("编程助手", selection: $provider) {
                    ForEach(NativeAgent.allCases, id: \.self) { cli in
                        Text(verbatim: cli.name).tag(cli).disabled(cli.executable == nil)
                    }
                }
                Text("基于本地提交创建独立工作区。任务进入待审批列表，批准后由后台执行。")
                    .fixedSize(horizontal: false, vertical: true)
                Text(verbatim: String(context.state.head?.prefix(12) ?? "")).font(.caption.monospaced())
                if provider.executable == nil { Text("请先安装编程助手。").foregroundStyle(PelorusTheme.amber) }
            } else {
                TextEditor(text: $message).font(.body).frame(height: 145).padding(6)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(PelorusTheme.borderStrong))
                if let account {
                    Label { Text(verbatim: "@" + account + "  →  " + context.repo.name) }
                        icon: { Image(systemName: "person.crop.circle") }
                        .font(.caption).foregroundStyle(.secondary)
                } else if error == nil { ProgressView().controlSize(.small) }
            }
            if let error { Text(verbatim: error).foregroundStyle(PelorusTheme.amber).textSelection(.enabled) }
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                if case .repair = context.kind {
                    Button("创建修复任务") { submit() }.disabled(disabled)
                } else {
                    Button("发布到 GitHub") { confirm = true }.disabled(disabled)
                }
            }
        }
        .textFieldStyle(.roundedBorder).padding(24).frame(width: 460).disabled(busy).interactiveDismissDisabled(busy)
        .task {
            if case .repair = context.kind { return }
            do { account = try await GitHubClient(repo: context.repo).login() }
            catch { self.error = error.localizedDescription }
        }
        .alert("确认发布到 GitHub？", isPresented: $confirm) {
            Button("取消", role: .cancel) {}
            Button("发布") { submit() }
        } message: { Text(verbatim: confirmation) }
    }

    private var confirmation: String {
        let author = "@" + (account ?? "") + "  →  " + context.repo.name
        switch context.kind {
        case .draft: return author + "\n" + (context.state.branch ?? "") + " → " + branch + "\n" + title
        case .comment(let detail): return author + " " + detail.item.reference + "\n" + String(message.prefix(160))
        case .repair: return ""
        }
    }

    private func submit() {
        guard !busy, workbench.selectedWorktreeId == tree.id, let head = context.state.head,
              let manager = CoreBridge.shared.workspaces else { return }
        busy = true
        error = nil
        let client = GitHubClient(repo: context.repo)
        Task {
            defer { busy = false }
            do {
                switch context.kind {
                case .draft:
                    let item = try await client.draftPR(title: title, body: message, base: branch.trimmingCharacters(in: .whitespacesAndNewlines),
                                                        snapshot: context.state, as: account ?? "")
                    published(item.url(in: context.repo))
                case .comment(let detail):
                    try await client.comment(message, on: detail, tree: tree, head: head, as: account ?? "")
                    published(detail.item.url(in: context.repo))
                case .repair(let detail):
                    let session = try await client.prepareRepair(detail, tree: tree, head: head, provider: provider, manager: manager)
                    dismiss()
                    workbench.reload()
                    workbench.selectedWorktreeId = session.worktreeId
                    workbench.openAgent(provider, id: session.id)
                    return
                }
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}
