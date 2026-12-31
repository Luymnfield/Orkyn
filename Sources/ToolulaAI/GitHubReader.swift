import SwiftUI
import ToolulaCore

struct GitHubReader: View {
    let detail: GitHubDetail
    let tree: WorktreeRecord
    let leaf: UUID
    @EnvironmentObject var app: AppState
    @ObservedObject var workbench: WorkbenchState
    @ObservedObject private var monitor = GitHubMonitor.shared
    @Binding var composer: GitHubComposer.Context?
    /// Something on GitHub was changed from here.
    let refresh: () -> Void
    /// The discussion or the pull request that is being changed.
    @State private var changing: String?
    private var item: GitHubItem { detail.item }
    private var state: GitSnapshot? {
        guard let snapshot = workbench.gitSnapshot, snapshot.root == tree.path else { return nil }
        return snapshot
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                overview
                if item.state == "open", item.head != nil, let number = item.number {
                    GitHubWatchControl(repo: detail.repository.name, number: number, worktreeId: tree.id)
                }
                if let number = item.number, let repair = monitor.repair(for: detail.repository.name, number: number),
                   repair.status == .pending || repair.status == .preparing || repair.status == .approved || repair.status == .failed {
                    repairBanner(repair)
                }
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
        .onAppear { if item.head != nil { monitor.reloadRepairs() } }
    }

    @ViewBuilder private func repairBanner(_ repair: GitHubRepair) -> some View {
        let shortSHA = String(repair.headSHA.prefix(8))
        let progress = monitor.repairProgress[repair.id]
        HStack(spacing: 10) {
            Image(systemName: "wrench.and.screwdriver")
                .foregroundStyle(repair.status == .failed ? PelorusTheme.danger : PelorusTheme.amber)
            VStack(alignment: .leading, spacing: 2) {
                switch repair.status {
                case .pending:
                    Text("CI 未通过，已生成待审批修复任务（\(shortSHA)）").font(.callout.weight(.medium))
                case .preparing:
                    Text("正在验证 PR 并创建隔离工作区（\(shortSHA)）").font(.callout.weight(.medium))
                case .approved:
                    Text(verbatim: repairStatusTitle(progress, shortSHA: shortSHA)).font(.callout.weight(.medium))
                    if let summary = repairStatusSummary(progress), !summary.isEmpty {
                        Text(verbatim: String(summary.prefix(180)))
                            .font(.caption).foregroundStyle(PelorusTheme.subtle).lineLimit(2)
                    }
                case .failed:
                    Text("修复任务启动失败（\(shortSHA)）").font(.callout.weight(.medium))
                case .dismissed, .superseded:
                    EmptyView()
                }
                if let error = repair.error, !error.isEmpty {
                    Text(verbatim: error).font(.caption).foregroundStyle(PelorusTheme.amber).lineLimit(2)
                }
            }
            Spacer()
            if repair.status == .pending || repair.status == .preparing {
                Button("去处理") { app.showRequests = true }.buttonStyle(.pelorusPrimary).controlSize(.small)
            } else if repair.status == .approved, let childId = repair.childWorktreeId, let sessionId = repair.sessionId {
                Button("查看会话") {
                    workbench.selectedWorktreeId = childId
                    workbench.openAgent(repair.provider, id: sessionId)
                }.buttonStyle(.studioSoft).controlSize(.small)
            }
        }
        .padding(12)
        .background(PelorusTheme.surface, in: RoundedRectangle(cornerRadius: 10))
    }

    private func repairStatusTitle(_ progress: GitHubRepairProgress?, shortSHA: String) -> String {
        let label: String
        switch progress {
        case .queued: label = String(localized: "修复任务排队中")
        case .running: label = String(localized: "正在隔离工作区修复并复测")
        case .stopping: label = String(localized: "正在停止修复任务")
        case .awaitingApproval: label = String(localized: "修复任务等待工具审批")
        case .waitingCredit: label = String(localized: "修复任务等待余额恢复")
        case .completed: label = String(localized: "修复任务已完成")
        case .failed: label = String(localized: "修复任务未完成")
        case .interrupted: label = String(localized: "修复任务已中断")
        case nil: label = String(localized: "已启动隔离修复任务")
        }
        return "\(label) (\(shortSHA))"
    }

    private func repairStatusSummary(_ progress: GitHubRepairProgress?) -> String? {
        switch progress {
        case .completed(let summary), .failed(let summary): return summary
        default: return nil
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
            FlowLayout(spacing: 8) {
                Menu {
                    ForEach(AgentPreferences.offered, id: \.self) { provider in
                        Button {
                            do {
                                let prompt = try detail.prompt(repair: false, base: head)
                                workbench.openAgent(provider, inLeaf: leaf, draft: prompt)
                            } catch { workbench.lastError = error.localizedDescription }
                        } label: { Text(verbatim: provider.name) }
                    }
                } label: { Label("审查草稿", systemImage: "text.bubble") }.fixedSize()
                if item.section == .actions || detail.checks.contains(where: { $0.result == "failure" }) {
                    Menu {
                        ForEach(AgentPreferences.offered, id: \.self) { provider in
                            Button { repairHere(provider, head: head) } label: { Text(verbatim: provider.name) }
                                .disabled(provider.executable == nil)
                        }
                    } label: { Label("在这里修复", systemImage: "wrench.and.screwdriver") }.fixedSize().disabled(!matches)
                }
                if item.number != nil {
                    Button(item.head == nil ? "写评论" : "审查或评论") { composer = .init(repo: detail.repository, state: snapshot, kind: .comment(detail)) }
                }
                if item.section == .pulls, item.state == "open" {
                    if item.draft == true {
                        Button("标为可审查") { composer = .init(repo: detail.repository, state: snapshot, kind: .ready(detail)) }
                    } else {
                        Button(item.autoMerge == nil ? "合并…" : "现在合并…") { composer = .init(repo: detail.repository, state: snapshot, kind: .merge(detail)) }
                            .disabled(item.mergeable == false)
                    }
                }
                Button("隔离修复") { composer = .init(repo: detail.repository, state: snapshot, kind: .repair(detail)) }
                    .buttonStyle(.pelorusPrimary).disabled(!matches)
            }.controlSize(.small)
            if item.state == "open", item.autoMerge != nil {
                HStack {
                    Label("检查和审查都通过后，GitHub 会自动合并。", systemImage: "clock.arrow.circlepath").font(.caption).foregroundStyle(PelorusTheme.live)
                    Button("取消自动合并") { change("merge") { try await $0.stopMergingLater(detail) } }.controlSize(.small).disabled(changing != nil)
                }
            }
            if item.state == "open", item.mergeable == false {
                Text("这个 PR 与目标分支有冲突。请先在“更改”中合并或变基，再推送。")
                    .font(.caption).foregroundStyle(PelorusTheme.amber)
            }
            if !matches {
                Text("本地提交与 GitHub 不同。切换到对应提交后可隔离修复。")
                    .font(.caption).foregroundStyle(PelorusTheme.amber)
            }
        }
    }

    /// Opens a chat with the failed checks and their logs. The user reads and sends it.
    private func repairHere(_ provider: NativeAgent, head: String) {
        Task {
            do {
                let prompt = try await GitHubClient(repo: detail.repository).withLogs(detail).prompt(repair: true, base: head)
                guard workbench.selectedWorktreeId == tree.id else { return }
                workbench.openAgent(provider, inLeaf: leaf, draft: prompt)
            } catch { workbench.lastError = error.localizedDescription }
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

    private func change(_ id: String, _ work: @escaping (GitHubClient) async throws -> Void) {
        changing = id
        Task {
            defer { changing = nil }
            do { try await work(GitHubClient(repo: detail.repository)) }
            catch { workbench.lastError = error.localizedDescription }
            refresh()
        }
    }

    private var discussion: some View {
        let known = Set(detail.comments.filter { $0.path != nil }.map(\.id))
        let first = detail.comments.filter { $0.inReplyToId.map { !known.contains($0) } ?? true }
        return Group {
            Label("审查与讨论", systemImage: "bubble.left.and.bubble.right").font(.headline)
            ForEach(Array(first.enumerated()), id: \.offset) { _, comment in
                let thread = comment.path == nil ? nil : detail.threads[comment.id]
                let answers = comment.path == nil ? [] : detail.comments.filter { $0.inReplyToId == comment.id }
                Group {
                    if let thread, thread.resolved {
                        DisclosureGroup {
                            entry(comment, answers, thread).padding(.top, 8)
                        } label: {
                            Label { Text(verbatim: comment.location ?? "").font(.caption.monospaced()).lineLimit(1).truncationMode(.head) } icon: { Image(systemName: "checkmark.circle") }
                            Text("已解决").font(.caption)
                        }.foregroundStyle(PelorusTheme.subtle)
                    } else { entry(comment, answers, thread) }
                }.padding(12).background(PelorusTheme.surface, in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    private func entry(_ comment: GitHubComment, _ answers: [GitHubComment], _ thread: GitHubReviewThread?) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            words(comment, place: true)
            ForEach(Array(answers.enumerated()), id: \.offset) { _, answer in
                words(answer, place: false).padding(.leading, 12).overlay(alignment: .leading) { PelorusTheme.border.frame(width: 2) }
            }
            if comment.path != nil {
                HStack {
                    Button("回复") {
                        if let state { composer = .init(repo: detail.repository, state: state, kind: .reply(detail, comment)) }
                    }.disabled(state?.head == nil)
                    if let thread {
                        Button(thread.resolved ? "重新打开讨论" : "标为已解决") { change(thread.id) { try await $0.setResolved(thread, !thread.resolved) } }
                            .disabled(changing != nil)
                        if changing == thread.id { ProgressView().controlSize(.mini) }
                        if thread.outdated { Text("这里的代码之后改过").font(.caption).foregroundStyle(PelorusTheme.subtle) }
                    }
                }.buttonStyle(.studioSoft).controlSize(.small)
            }
        }
    }

    private func words(_ comment: GitHubComment, place: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(verbatim: comment.user?.login ?? "GitHub").font(.callout.weight(.medium))
                if let status = comment.state { GitHubStateBadge(state: status) }
                Spacer()
                Text(verbatim: String((comment.createdAt ?? comment.submittedAt ?? "").prefix(10)))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if place, let location = comment.location {
                if let path = comment.path, let line = comment.line, line > 0, comment.side != "LEFT",
                   canOpen(path), comment.commitId == item.sha {
                    Button { workbench.openFileTab(path: path, line: line, inLeaf: leaf) }
                        label: { Text(verbatim: location) }.buttonStyle(.link).font(.caption.monospaced())
                } else { Text(verbatim: location).font(.caption.monospaced()).foregroundStyle(.secondary) }
            }
            if let body = comment.body, !body.isEmpty {
                Text(verbatim: body).textSelection(.enabled).font(.callout).lineSpacing(2)
            }
        }.foregroundStyle(PelorusTheme.ink)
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
                        Button("打开本地文件") { workbench.openFileTab(path: file.filename, inLeaf: leaf) }.buttonStyle(.studioSoft).controlSize(.small)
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
        enum Kind { case draft, comment(GitHubDetail), reply(GitHubDetail, GitHubComment), repair(GitHubDetail), merge(GitHubDetail), ready(GitHubDetail) }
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
    @State private var asDraft = true
    @State private var writing = false
    @State private var verdict = GitHubClient.Review.comment
    @State private var methods: [GitHubClient.MergeMethod] = []
    @State private var method: GitHubClient.MergeMethod?
    /// The repository lets GitHub merge later, and whether the user wants that.
    @State private var canWait = false
    @State private var later = false

    private var disabled: Bool {
        switch context.kind {
        case .repair: return provider.executable == nil
        case .merge: return account == nil || method == nil
        case .ready: return account == nil
        case .draft: return account == nil || writing || branch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || branch == context.state.branch || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .comment, .reply: return account == nil || verdict != .approve && message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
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
                HStack {
                    Toggle("先作为草稿", isOn: $asDraft).toggleStyle(.checkbox)
                    Spacer()
                    if writing { ProgressView().controlSize(.small) }
                    Button { write() } label: { Label("让 Claude 写", systemImage: "sparkles") }
                        .disabled(writing || branch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                Text("只发布已推送的提交，本地未提交的修改不会上传。").font(.caption)
            case .reply(_, let comment):
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: [comment.user?.login, comment.location].compactMap { $0 }.joined(separator: " · ")).font(.caption.monospaced()).foregroundStyle(.secondary)
                    Text(verbatim: comment.body ?? "").font(.callout).lineLimit(5)
                }
            case .comment(let detail), .repair(let detail), .merge(let detail), .ready(let detail):
                Text(verbatim: "\(detail.item.reference)  \(detail.item.heading)").lineLimit(3)
            }
            if case .repair = context.kind {
                Picker("编程助手", selection: $provider) {
                    ForEach(AgentPreferences.offered, id: \.self) { cli in
                        Text(verbatim: cli.name).tag(cli).disabled(cli.executable == nil)
                    }
                }
                Text("基于本地提交创建独立工作区。任务进入待审批列表，批准后由后台执行。")
                    .fixedSize(horizontal: false, vertical: true)
                Text(verbatim: String(context.state.head?.prefix(12) ?? "")).font(.caption.monospaced())
                if provider.executable == nil { Text("请先安装编程助手。").foregroundStyle(PelorusTheme.amber) }
            } else {
                switch context.kind {
                case .merge(let detail): mergeOptions(detail)
                case .ready: Text("审查者会收到通知，之后可以合并。").font(.callout)
                default:
                    if case .comment(let detail) = context.kind, let account, detail.item.canReview(as: account) {
                        Picker("审查意见", selection: $verdict) {
                            Text("仅评论").tag(GitHubClient.Review.comment)
                            Text("批准").tag(GitHubClient.Review.approve)
                            Text("要求修改").tag(GitHubClient.Review.changes)
                        }.pickerStyle(.segmented)
                    }
                    TextEditor(text: $message).font(.body).frame(height: 145).padding(6)
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(PelorusTheme.borderStrong))
                }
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
                    Button(verb) { confirm = true }.disabled(disabled)
                }
            }
        }
        .textFieldStyle(.roundedBorder).padding(24).frame(width: 460).disabled(busy).interactiveDismissDisabled(busy)
        .task {
            if case .repair = context.kind { return }
            do {
                let client = GitHubClient(repo: context.repo)
                if case .merge(let detail) = context.kind {
                    let options = try await client.mergeOptions()
                    methods = options.methods
                    method = methods.first
                    if methods.isEmpty { throw GitHubIssue.inaccessible }
                    // Waiting only makes sense while something is missing. GitHub refuses it otherwise.
                    canWait = options.automatic && detail.item.autoMerge == nil && (detail.active || detail.item.mergeableState == "blocked")
                    later = canWait
                }
                if case .draft = context.kind, branch.isEmpty {
                    let state = context.state
                    let base = try? await Task.detached { try GitWorkbench(root: state.root).refs(state).base }.value
                    if let base, branch.isEmpty { branch = String(base.name.dropFirst(base.remote.count + 1)) }
                }
                account = try await client.login()
            } catch { self.error = error.localizedDescription }
        }
        .alert(question, isPresented: $confirm) {
            Button("取消", role: .cancel) {}
            Button(verb) { submit() }
        } message: { Text(verbatim: confirmation) }
    }

    private var verb: LocalizedStringKey {
        switch context.kind {
        case .merge: return later ? "通过后自动合并" : "合并"
        case .ready: return "标为可审查"
        case .comment where verdict == .approve: return "批准"
        case .comment where verdict == .changes: return "要求修改"
        default: return "发布到 GitHub"
        }
    }
    private var question: LocalizedStringKey {
        switch context.kind {
        case .merge: return later ? "通过后自动合并这个 PR？" : "合并这个 PR？"
        case .ready: return "标为可审查？"
        case .comment where verdict == .approve: return "批准这个 PR？"
        case .comment where verdict == .changes: return "要求修改这个 PR？"
        default: return "确认发布到 GitHub？"
        }
    }

    private func name(_ method: GitHubClient.MergeMethod) -> String {
        switch method {
        case .squash: return String(localized: "压缩成一个提交")
        case .merge: return String(localized: "保留全部提交，并加一个合并提交")
        case .rebase: return String(localized: "把提交逐个接在目标分支后面")
        }
    }

    @ViewBuilder private func mergeOptions(_ detail: GitHubDetail) -> some View {
        Text(verbatim: "\(detail.item.head?.ref ?? "")  →  \(detail.item.base?.ref ?? "")").font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
        Picker("合并方式", selection: $method) {
            ForEach(methods, id: \.self) { Text(verbatim: name($0)).tag(Optional($0)) }
        }.pickerStyle(.radioGroup)
        if canWait {
            Toggle("等检查和审查都通过后自动合并", isOn: $later).toggleStyle(.checkbox)
        }
        let failed = detail.checks.filter { !["success", "neutral", "skipped"].contains($0.result) }
        if !failed.isEmpty {
            Label { Text("还没有通过的检查：\(failed.prefix(5).map(\.name).joined(separator: ", "))") } icon: { Image(systemName: "exclamationmark.triangle") }
                .font(.caption).foregroundStyle(PelorusTheme.amber).fixedSize(horizontal: false, vertical: true)
        }
        Text("合并后分支会保留。").font(.caption).foregroundStyle(.secondary)
    }

    private func write() {
        let state = context.state, base = branch.trimmingCharacters(in: .whitespacesAndNewlines), before = (title, message)
        writing = true
        error = nil
        Task {
            defer { writing = false }
            do {
                let draft = try await Task.detached { try GitDraft.pullRequest(state, base: base) }.value
                if title == before.0 { title = draft.title }
                if message == before.1 { message = draft.body }
            } catch { self.error = error.localizedDescription }
        }
    }

    private var confirmation: String {
        let author = "@" + (account ?? "") + "  →  " + context.repo.name
        switch context.kind {
        case .draft: return author + "\n" + (context.state.branch ?? "") + " → " + branch + "\n" + title
        case .comment(let detail) where verdict != .comment:
            return author + " " + detail.item.reference + " @" + (detail.item.user?.login ?? "")
                + "\n" + (detail.item.sha ?? "") + "\n" + String(message.prefix(160))
        case .comment(let detail), .reply(let detail, _): return author + " " + detail.item.reference + "\n" + String(message.prefix(160))
        case .merge(let detail): return author + " " + detail.item.reference + " → " + (detail.item.base?.ref ?? "") + "\n" + (method.map(name) ?? "")
        case .ready(let detail): return author + " " + detail.item.reference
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
                                                        ready: !asDraft, snapshot: context.state, as: account ?? "")
                    published(item.url(in: context.repo))
                case .comment(let detail):
                    try await client.comment(message, on: detail, tree: tree, head: head, as: account ?? "", review: verdict)
                    published(detail.item.url(in: context.repo))
                case .reply(let detail, let comment):
                    try await client.reply(message, to: comment, on: detail, as: account ?? "")
                    published(detail.item.url(in: context.repo))
                case .merge(let detail):
                    guard let method else { return }
                    if later { try await client.mergeLater(detail, method: method, as: account ?? "") }
                    else { try await client.merge(detail, method: method, as: account ?? "") }
                    published(detail.item.url(in: context.repo))
                case .ready(let detail):
                    try await client.markReady(detail, as: account ?? "")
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
