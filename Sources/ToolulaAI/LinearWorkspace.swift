import SwiftUI
import ToolulaCore

struct LinearWorkspace: View {
    let tree: WorktreeRecord
    let leaf: UUID
    @ObservedObject var workbench: WorkbenchState
    @ObservedObject private var inbox = LinearInbox.shared
    @State private var key = ""
    @State private var filter = ""
    @State private var showDetail = false
    @State private var confirmRemoval = false

    private var results: [LinearIssue] { inbox.page?.issues.filter { $0.matches(filter) } ?? [] }
    private var selection: LinearIssue? { results.first { $0.id == inbox.selected } ?? results.first }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if let error = inbox.error {
                Text(verbatim: error).foregroundStyle(PelorusTheme.removedLine).padding(12)
            }
            if !inbox.connected {
                connect
            } else if inbox.page != nil {
                GeometryReader { proxy in
                    if proxy.size.width >= 630 {
                        HStack(spacing: 0) {
                            list.frame(width: min(320, max(236, proxy.size.width * 0.35)))
                            Divider()
                            reader(compact: false)
                        }
                    } else if showDetail && selection != nil {
                        reader(compact: true)
                    } else { list }
                }
            } else {
                Spacer()
                Button("刷新") { inbox.load() }.disabled(inbox.busy)
                Spacer()
            }
        }
        .background(PelorusTheme.canvas)
        .onAppear { inbox.start() }
        .onChange(of: inbox.cursors) { _, _ in reset() }
        .onChange(of: inbox.mine) { _, _ in reset() }
        .onChange(of: inbox.connected) { _, _ in reset() }
        .confirmationDialog("移除此 Mac 上的 Linear 密钥？", isPresented: $confirmRemoval,
                            titleVisibility: .visible) {
            Button("断开连接", role: .destructive) { inbox.disconnect() }
        } message: { Text("本地会话和任务关联将保留。") }
    }

    private func reset() {
        key = ""
        filter = ""
        inbox.selected = nil
        showDetail = false
    }

    private var header: some View {
        HStack(spacing: 12) {
            Label("Linear", systemImage: "circle.hexagongrid").fontWeight(.semibold).foregroundStyle(PelorusTheme.accentText)
            if let page = inbox.page {
                Text(verbatim: page.account).lineLimit(1).foregroundStyle(PelorusTheme.subtle)
            }
            Spacer()
            if inbox.busy { ProgressView().controlSize(.small) }
            if inbox.connected {
                Button { inbox.load(mine: inbox.mine, cursors: inbox.cursors) } label: {
                    Image(systemName: "arrow.clockwise")
                }.accessibilityLabel("刷新").help("刷新")
                Menu {
                    Button("断开连接", role: .destructive) { confirmRemoval = true }
                } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).tint(PelorusTheme.ink).fixedSize().accessibilityLabel("管理账号")
            }
        }
        .disabled(inbox.busy).buttonStyle(.plain)
        .padding(.horizontal, 16).padding(.vertical, 12).background(PelorusTheme.sidebar)
    }

    private var connect: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("连接 Linear", systemImage: "circle.hexagongrid").font(.title2.bold())
            Text("使用个人 API 密钥读取任务。验证通过后，密钥仅保存在本机钥匙串。")
                .foregroundStyle(PelorusTheme.subtle).fixedSize(horizontal: false, vertical: true)
            SecureField("Linear API 密钥", text: $key).textFieldStyle(.roundedBorder)
            HStack {
                Link("获取密钥", destination: URL(string: "https://linear.app/settings/account/security")!)
                Spacer()
                Button("连接") {
                    let token = key.trimmingCharacters(in: .whitespacesAndNewlines)
                    key = ""
                    inbox.load(key: token)
                }.buttonStyle(.pelorusPrimary).disabled(key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .disabled(inbox.busy).frame(maxWidth: 350).padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var list: some View {
        let items = results
        let highlighted = items.first { $0.id == inbox.selected }?.id ?? items.first?.id
        return VStack(spacing: 12) {
            Picker("任务范围", selection: Binding(get: { inbox.mine }, set: { inbox.load(mine: $0) })) {
                Text("分配给我").tag(true)
                Text("全部任务").tag(false)
            }.labelsHidden().pickerStyle(.segmented).disabled(inbox.busy)
            TextField("筛选本页任务、团队或负责人", text: $filter).textFieldStyle(.roundedBorder)
            ScrollView {
                LazyVStack(spacing: 6) {
                    if items.isEmpty { Text("没有匹配的结果").foregroundStyle(.secondary).padding(.top, 16) }
                    ForEach(items) { issue in
                        Button {
                            inbox.selected = issue.id
                            showDetail = true
                        } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text(verbatim: issue.identifier).font(.caption.monospaced().weight(.medium))
                                    Spacer()
                                    Text(verbatim: issue.state.name).font(.caption)
                                }.foregroundStyle(PelorusTheme.accentText)
                                Text(verbatim: issue.title).fontWeight(.medium).lineLimit(2)
                                Text(verbatim: [issue.team.name, issue.assignee?.name].compactMap { $0 }.joined(separator: " · "))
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
                            Link(destination: url) { Label("Linear", systemImage: "arrow.up.right.square") }
                        }
                    }
                    Text(verbatim: issue.title).font(.title2.bold()).textSelection(.enabled)
                    Text(verbatim: [issue.team.name, issue.project?.name, issue.state.name, issue.assignee?.name]
                        .compactMap { $0 }.joined(separator: " · ")).foregroundStyle(PelorusTheme.subtle)
                    if let body = issue.description, !body.isEmpty {
                        Text(verbatim: body).lineSpacing(4).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Divider()
                    Label { Text(verbatim: tree.displayName ?? tree.name).lineLimit(1) } icon: { Image(systemName: "folder") }
                        .font(.headline)
                    Menu {
                        ForEach(AgentPreferences.offered, id: \.self) { agent in
                            Button { workbench.openLinearDraft(issue, provider: agent, tree: tree, leaf: leaf) }
                            label: { Text(verbatim: agent.name) }
                        }
                    } label: { Label("创建 Agent 草稿", systemImage: "square.and.pencil") }
                    .fixedSize().disabled(inbox.busy)
                    LinkedSessions(issue: issue, workbench: workbench).id(issue.id)
                }.frame(maxWidth: .infinity, alignment: .leading).padding(20)
            }
        } else { Spacer() }
    }
}

private struct LinkedSessions: View {
    let issue: LinearIssue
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
