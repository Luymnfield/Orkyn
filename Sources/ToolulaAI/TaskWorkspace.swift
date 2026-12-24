import SwiftUI
import ToolulaCore

/// Issues from Linear, GitLab and Jira in one tab.
struct TaskWorkspace: View {
    let tree: WorktreeRecord
    let leaf: UUID
    @ObservedObject var workbench: WorkbenchState
    @AppStorage("tasks.source") private var source = TaskSource.linear.rawValue

    var body: some View {
        let current = TaskSource(rawValue: source) ?? .linear
        TaskList(tree: tree, leaf: leaf, workbench: workbench, source: $source, inbox: .of(current)).id(current)
    }
}

private struct TaskList: View {
    let tree: WorktreeRecord
    let leaf: UUID
    @ObservedObject var workbench: WorkbenchState
    @Binding var source: String
    @ObservedObject var inbox: TaskInbox
    @State private var filter = ""
    @State private var showDetail = false
    @State private var confirmRemoval = false

    private var results: [TaskIssue] { inbox.page?.issues.filter { $0.matches(filter) } ?? [] }
    private var selection: TaskIssue? { results.first { $0.id == inbox.selected } ?? results.first }

    var body: some View {
        VStack(spacing: 0) {
            header
            PaneLine()
            if !inbox.ready {
                Spacer()
                ProgressView().controlSize(.small)
                Spacer()
            } else if !inbox.connected || inbox.rejected {
                TaskConnect(inbox: inbox)
            } else if inbox.page != nil {
                if let error = inbox.error { problem(error).padding(12) }
                GeometryReader { proxy in
                    if proxy.size.width >= 630 {
                        HStack(spacing: 0) {
                            list.frame(width: min(320, max(236, proxy.size.width * 0.35)))
                            PaneLine()
                            reader(compact: false)
                        }
                    } else if showDetail && selection != nil {
                        reader(compact: true)
                    } else { list }
                }
            } else {
                Spacer()
                VStack(spacing: 12) {
                    if let error = inbox.error { problem(error) }
                    Button("再试一次") { inbox.load() }.buttonStyle(.pelorusPrimary).disabled(inbox.busy)
                }.padding(20)
                Spacer()
            }
        }
        .background(PelorusTheme.canvas)
        .onAppear { inbox.start() }
        .onChange(of: inbox.cursors) { _, _ in reset() }
        .onChange(of: inbox.mine) { _, _ in reset() }
        .onChange(of: inbox.connected) { _, _ in reset() }
        .confirmationDialog(Text("断开 \(inbox.source.name)？"), isPresented: $confirmRemoval, titleVisibility: .visible) {
            Button("断开连接", role: .destructive) { inbox.disconnect() }
        } message: { Text("密钥会从此 Mac 移除。本地会话和任务关联将保留。") }
    }

    private func reset() {
        filter = ""
        inbox.selected = nil
        showDetail = false
    }

    private func problem(_ text: String) -> some View {
        Label { Text(verbatim: text).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: "exclamationmark.triangle") }
            .foregroundStyle(PelorusTheme.removedLine)
    }

    private var header: some View {
        HStack(spacing: 12) {
            Picker("任务来源", selection: $source) {
                ForEach(TaskSource.allCases, id: \.self) { Text(verbatim: $0.name).tag($0.rawValue) }
            }.labelsHidden().pickerStyle(.segmented).fixedSize()
            if let page = inbox.page {
                Text(verbatim: page.account).lineLimit(1).foregroundStyle(PelorusTheme.subtle)
            }
            Spacer()
            if inbox.busy && inbox.ready { ProgressView().controlSize(.small) }
            if inbox.connected {
                Group {
                    Button { inbox.load(mine: inbox.mine, cursors: inbox.cursors) } label: {
                        Image(systemName: "arrow.clockwise")
                    }.accessibilityLabel("刷新").help("刷新")
                    Menu {
                        Button("断开连接", role: .destructive) { confirmRemoval = true }
                    } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).tint(PelorusTheme.ink).fixedSize().accessibilityLabel("管理账号")
                }.disabled(inbox.busy)
            }
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 16).padding(.vertical, 12).background(PelorusTheme.sidebar)
    }

    private var list: some View {
        let items = results
        let highlighted = items.first { $0.id == inbox.selected }?.id ?? items.first?.id
        return VStack(spacing: 12) {
            Picker("任务范围", selection: Binding(get: { inbox.mine }, set: { inbox.load(mine: $0) })) {
                Text("分配给我").tag(true)
                Text(inbox.source == .linear ? "全部任务" : "我创建的").tag(false)
            }.labelsHidden().pickerStyle(.segmented).disabled(inbox.busy)
            TextField("筛选本页任务、团队或负责人", text: $filter).softField()
            ScrollView {
                LazyVStack(spacing: 6) {
                    if items.isEmpty {
                        Text(filter.isEmpty ? (inbox.mine ? "没有分配给你的未完成任务" : "这里还没有任务") : "没有匹配的结果")
                            .foregroundStyle(.secondary).multilineTextAlignment(.center).padding(.top, 16)
                    }
                    ForEach(items) { issue in
                        Button {
                            inbox.selected = issue.id
                            showDetail = true
                        } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text(verbatim: issue.identifier).font(.caption.monospaced().weight(.medium))
                                    Spacer()
                                    if let state = issue.state { Text(verbatim: state).font(.caption) }
                                }.foregroundStyle(PelorusTheme.accentText)
                                Text(verbatim: issue.title).fontWeight(.medium).lineLimit(2)
                                Text(verbatim: [issue.group, issue.assignee].compactMap { $0 }.joined(separator: " · "))
                                    .font(.caption).foregroundStyle(PelorusTheme.subtle).lineLimit(1)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading).padding(12)
                            .background(issue.id == highlighted ? PelorusTheme.navSelected : PelorusTheme.surface,
                                        in: RoundedRectangle(cornerRadius: 10))
                            .contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }
            }
            HStack {
                Button { inbox.load(mine: inbox.mine, cursors: Array(inbox.cursors.dropLast())) } label: {
                    Image(systemName: "chevron.left")
                }.disabled(inbox.cursors.isEmpty).accessibilityLabel("上一页")
                Spacer()
                Text(verbatim: String(inbox.cursors.count + 1)).font(.caption.monospacedDigit())
                Spacer()
                Button {
                    if let next = inbox.page?.next { inbox.load(mine: inbox.mine, cursors: inbox.cursors + [next]) }
                } label: { Image(systemName: "chevron.right") }
                .disabled(inbox.page?.next == nil).accessibilityLabel("下一页")
            }.disabled(inbox.busy)
        }.padding(12).background(PelorusTheme.sidebar)
    }

    @ViewBuilder private func reader(compact: Bool) -> some View {
        if let issue = selection {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack {
                        if compact {
                            Button { showDetail = false } label: { Label("返回", systemImage: "chevron.left") }
                        }
                        Text(verbatim: issue.identifier).font(.callout.monospaced().bold()).foregroundStyle(PelorusTheme.accentText)
                        Spacer()
                        if let url = issue.link {
                            Link(destination: url) { Label("在 \(issue.source.name) 中打开", systemImage: "arrow.up.right.square") }
                        }
                    }
                    Text(verbatim: issue.title).font(.title2.bold()).textSelection(.enabled)
                    Text(verbatim: [issue.group, issue.project, issue.state, issue.assignee]
                        .compactMap { $0 }.joined(separator: " · ")).foregroundStyle(PelorusTheme.subtle)
                    HStack(spacing: 12) {
                        Menu {
                            ForEach(AgentPreferences.offered, id: \.self) { agent in
                                Button { workbench.openTaskDraft(issue, provider: agent, tree: tree, leaf: leaf) }
                                label: { Text(verbatim: agent.name) }
                            }
                        } label: { Label("交给 Agent", systemImage: "square.and.pencil") }
                        .menuStyle(.button).buttonStyle(.pelorusPrimary).fixedSize().disabled(inbox.busy)
                        .help("内容会先放进输入框，由你检查后发送。")
                        Label { Text(verbatim: tree.displayName ?? tree.name).lineLimit(1) } icon: { Image(systemName: "folder") }
                            .foregroundStyle(PelorusTheme.subtle)
                    }
                    Divider()
                    if !issue.body.isEmpty {
                        MarkdownText(text: issue.body).lineSpacing(4)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    LinkedSessions(issue: issue, workbench: workbench).id(issue.id)
                }.frame(maxWidth: .infinity, alignment: .leading).padding(20)
            }
        } else { Spacer() }
    }
}

/// Connect a service, with each step in the order a person does it.
private struct TaskConnect: View {
    @ObservedObject var inbox: TaskInbox
    @State private var address = ""
    @State private var email = ""
    @State private var key = ""

    private var source: TaskSource { inbox.source }
    private var site: URL? { source == .linear ? TaskInbox.linear : source.site(address) }
    private var token: String { key.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var person: String { email.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var complete: Bool { site != nil && !token.isEmpty && (source != .jira || person.contains("@")) }

    private var keyPage: URL {
        switch source {
        case .linear: return URL(string: "https://linear.app/settings/account/security")!
        case .jira: return URL(string: "https://id.atlassian.com/manage-profile/security/api-tokens")!
        case .gitlab:
            return URL(string: (site?.absoluteString ?? "https://gitlab.com")
                       + "/-/user_settings/personal_access_tokens?name=Orkyn&scopes=read_api")!
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(inbox.rejected ? "重新连接 \(source.name)" : "连接 \(source.name)").font(.title2.bold())
                Text("连接后可以在这里查看任务，并直接交给 Agent。Orkyn 只读取，不会修改任务。")
                    .foregroundStyle(PelorusTheme.subtle).fixedSize(horizontal: false, vertical: true)
                if source == .jira {
                    entry("Jira 地址") { TextField("Jira 地址", text: $address, prompt: Text(verbatim: "acme.atlassian.net")).softField() }
                    entry("登录 Jira 的邮箱") { TextField("登录 Jira 的邮箱", text: $email, prompt: Text(verbatim: "name@example.com")).softField() }
                } else if source == .gitlab {
                    entry("GitLab 地址") { TextField("GitLab 地址", text: $address, prompt: Text(verbatim: "gitlab.com")).softField() }
                }
                if !address.isEmpty && site == nil {
                    Text(source == .jira ? "请填写以 atlassian.net 结尾的地址。暂不支持自己架设的 Jira。" : "请填写 https 地址，例如 gitlab.example.com。")
                        .font(.callout).foregroundStyle(PelorusTheme.subtle).fixedSize(horizontal: false, vertical: true)
                }
                entry("API 密钥") {
                    HStack(spacing: 10) {
                        SecureField("API 密钥", text: $key, prompt: Text("粘贴密钥")).softField().onSubmit(connect)
                        Link(destination: keyPage) { Label("获取密钥", systemImage: "arrow.up.right") }
                            .foregroundStyle(PelorusTheme.accentText)
                    }
                }
                if let error = inbox.error {
                    Label { Text(verbatim: error).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: "exclamationmark.triangle") }
                        .foregroundStyle(PelorusTheme.removedLine)
                }
                HStack {
                    Label("密钥只保存在本机钥匙串", systemImage: "lock").font(.caption).foregroundStyle(PelorusTheme.subtle)
                    Spacer()
                    Button("连接", action: connect).buttonStyle(.pelorusPrimary).disabled(!complete)
                }
            }
            .disabled(inbox.busy).frame(maxWidth: 380).padding(24).frame(maxWidth: .infinity)
        }
    }

    private func connect() {
        guard complete, !inbox.busy, let site else { return }
        inbox.load(account: TaskAccount(site: site, email: person, token: token))
    }

    private func entry<Value: View>(_ name: LocalizedStringKey, @ViewBuilder _ value: () -> Value) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(name).font(.callout).foregroundStyle(PelorusTheme.subtle).accessibilityHidden(true)
            value()
        }
    }
}

private struct LinkedSessions: View {
    let issue: TaskIssue
    @ObservedObject var workbench: WorkbenchState
    @EnvironmentObject var app: AppState
    @State private var links: [TaskSession] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !links.isEmpty { Text("关联会话").font(.headline) }
            ForEach(links) { item in
                if let wt = workbench.worktrees.first(where: { $0.id == item.tree }) {
                    Button {
                        do {
                            if let controller = try AgentWorkspace.shared.controller(id: item.id, worktree: wt),
                               controller.session.entries.isEmpty, !controller.session.busy, controller.draft.isEmpty {
                                controller.draft = issue.draft
                            }
                            workbench.navigate(.session(item.tree, item.provider, item.id), app: app)
                        } catch { workbench.lastError = error.localizedDescription }
                    } label: {
                        HStack {
                            Text(verbatim: item.title).lineLimit(1)
                            Spacer()
                            Text(verbatim: wt.displayName ?? wt.name).lineLimit(1).foregroundStyle(.secondary)
                            Image(systemName: "arrow.up.right")
                        }.padding(12).background(PelorusTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: 10))
                    }.buttonStyle(.plain)
                }
            }
        }
        .onAppear {
            guard let store = CoreBridge.shared.database else { return }
            do { links = try TaskSession.history(store, issue: issue.id) }
            catch { workbench.lastError = error.localizedDescription }
        }
    }
}
