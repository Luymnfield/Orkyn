import SwiftUI
import ToolulaCore

struct AgentMenuItems: View {
    @ObservedObject var workbench: WorkbenchState
    let leafId: UUID

    var body: some View {
        ForEach(NativeAgent.allCases, id: \.self) { provider in
            Button { workbench.openAgent(provider, inLeaf: leafId) } label: {
                Label(provider.name, systemImage: "chevron.left.forwardslash.chevron.right")
            }
        }
        Button { workbench.agentHistoryLeaf = leafId } label: {
            Label("编程会话历史", systemImage: "clock.arrow.circlepath")
        }
    }
}

struct AgentHistoryView: View {
    @ObservedObject var workbench: WorkbenchState
    @State private var history: [AgentHistoryItem] = []
    @State private var query = ""
    @State private var error: String?

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Text("编程会话历史").font(.headline)
                Spacer()
                Button("完成") { workbench.agentHistoryLeaf = nil }.keyboardShortcut(.cancelAction)
            }
            TextField("搜索会话", text: $query).textFieldStyle(.roundedBorder)
            List(history.filter { query.isEmpty || ($0.provider.name + " " + $0.title).localizedCaseInsensitiveContains(query) }) { item in
                Button {
                    workbench.openAgent(item.provider, id: item.id, inLeaf: workbench.agentHistoryLeaf)
                    workbench.agentHistoryLeaf = nil
                } label: {
                    HStack {
                        Text(verbatim: item.provider.name).font(.caption).foregroundStyle(PelorusTheme.accentText)
                            .frame(width: 86, alignment: .leading)
                        Text(verbatim: item.title).lineLimit(1)
                        Spacer()
                        Image(systemName: "arrow.up.right").foregroundStyle(PelorusTheme.subtle)
                    }
                    .padding(.vertical, 6).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .overlay {
                if let error { Text(verbatim: error) }
                else if history.isEmpty { Text("当前工作区还没有编程会话").foregroundStyle(PelorusTheme.subtle) }
            }
        }
        .padding(20).frame(width: 490, height: 360)
        .onAppear {
            guard let wt = workbench.selectedWorktree else { return }
            do { history = try CoreBridge.shared.database?.agentHistory(worktreeId: wt.id) ?? [] }
            catch { self.error = error.localizedDescription }
        }
    }
}

struct NativeAgentView: View {
    let id: UUID
    let worktree: WorktreeRecord
    @ObservedObject var workbench: WorkbenchState
    @State private var controller: AgentController?
    @State private var failure: String?

    var body: some View {
        Group {
            if let controller {
                AgentConversation(model: controller, worktree: worktree, workbench: workbench)
            } else if let failure {
                Text(verbatim: failure).foregroundStyle(PelorusTheme.amber)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .onAppear {
            do {
                controller = try AgentWorkspace.shared.controller(id: id, worktree: worktree)
                if controller == nil { failure = String(localized: "无法在当前工作区中找到此会话。") }
            } catch { failure = error.localizedDescription }
        }
    }
}

private struct AgentConversation: View {
    @EnvironmentObject private var app: AppState
    @ObservedObject var model: AgentController
    let worktree: WorktreeRecord
    @ObservedObject var workbench: WorkbenchState
    @State private var manageAccounts = false
    @State private var confirmExit = false
    @FocusState private var focused: Bool
    private var provider: NativeAgent { model.session.provider }

    var body: some View {
        VStack(spacing: 0) {
            header
            if let warning = model.warning {
                Text(verbatim: warning).foregroundStyle(PelorusTheme.amber).padding(12).textSelection(.enabled)
            }
            if let terminal = model.terminal {
                TerminalPaneView(handle: terminal.handle, worktree: worktree, workbench: workbench)
            } else {
                transcript
                composer
            }
        }
        .foregroundStyle(PelorusTheme.ink)
        .background(PelorusTheme.canvas)
        .sheet(isPresented: $manageAccounts) {
            VStack(spacing: 0) {
                ClaudeAccountsView()
                Button("完成") { manageAccounts = false }.keyboardShortcut(.cancelAction).padding(.bottom, 16)
            }.frame(width: 580, height: 500).background(PelorusTheme.canvas)
        }
        .alert("结束终端并返回对话？", isPresented: $confirmExit) {
            Button("结束终端", role: .destructive) { model.stop() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("正在执行的命令可能会中断。也可以在终端输入 /exit 正常退出。")
        }
        .onAppear { focused = model.draft.isEmpty }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "chevron.left.forwardslash.chevron.right").foregroundStyle(PelorusTheme.accentText)
            Text(verbatim: provider.name).font(.callout.weight(.semibold))
            if provider == .claude {
                Button { manageAccounts = true } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "person.2")
                        if let label = model.session.claudeAccount {
                            Text(verbatim: label).frame(maxWidth: 105).truncationMode(.tail)
                        }
                    }
                }.buttonStyle(.plain).foregroundStyle(PelorusTheme.accentText)
                    .help("Claude 账号").accessibilityLabel(Text("Claude 账号"))
            }
            if model.session.busy {
                if !model.awaitingApproval && !model.waitingCredit { ProgressView().controlSize(.mini) }
                if model.stopping { Text("正在停止…") }
                else if model.waitingCredit {
                    Label("等待 Claude 余额恢复", systemImage: "clock").foregroundStyle(PelorusTheme.amber)
                }
                else if model.awaitingApproval {
                    Button("等待审批") { app.showRequests = true }.foregroundStyle(PelorusTheme.amber)
                }
                else if model.terminal != nil { Text("运行中").foregroundStyle(PelorusTheme.live) }
                else {
                    Text(model.queued ? "排队中" : "后台运行中")
                        .foregroundStyle(PelorusTheme.live).help("退出 Orkyn 后仍会继续，点击停止可取消任务。")
                }
            } else if model.session.remoteID != nil && model.warning == nil {
                ViewThatFits(in: .horizontal) {
                    Label("已保存", systemImage: "checkmark.circle").fixedSize()
                    Image(systemName: "checkmark.circle").accessibilityLabel(Text("已保存"))
                }.foregroundStyle(PelorusTheme.subtle)
            }
            Spacer(minLength: 0)
            Picker("会话模式", selection: Binding(
                get: { model.terminal != nil },
                set: { if $0 { model.openTerminal() } else if model.terminal != nil { confirmExit = true } }
            )) {
                Text("对话").tag(false)
                Text("终端").tag(true)
            }
            .labelsHidden().pickerStyle(.segmented).frame(width: 116)
            .disabled(!model.installed || model.session.remoteID == nil || (model.session.busy && model.terminal == nil) || model.stopping)
            .help(Text("收到会话 ID 后，可在两轮对话之间切换到终端"))
            Button { workbench.agentHistoryLeaf = workbench.focusedLeaf.id } label: {
                Image(systemName: "clock.arrow.circlepath").frame(width: 22, height: 22)
            }
            .buttonStyle(.plain).accessibilityLabel(Text("编程会话历史")).help(Text("编程会话历史"))
        }
        .font(.caption).lineLimit(1)
        .padding(.horizontal, 20).padding(.vertical, 8)
        .overlay(alignment: .bottom) { Divider() }
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    if model.session.entries.isEmpty {
                        VStack(spacing: 12) {
                            Image(systemName: "chevron.left.forwardslash.chevron.right")
                                .font(.title2).foregroundStyle(PelorusTheme.accentText)
                                .frame(width: 48, height: 48).background(PelorusTheme.navSelected, in: Circle())
                            Text(verbatim: provider.name).font(PelorusTheme.editorialFont(size: 26))
                            Text("从当前工作区开始。发送一条消息后，可在终端继续同一会话。")
                                .foregroundStyle(PelorusTheme.subtle).multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity).padding(.top, 72)
                    }
                    ForEach(model.session.entries) { entry in
                        AgentEntryView(entry: entry, name: provider.name, busy: model.session.busy)
                    }
                    Color.clear.frame(height: 1).id("end")
                }
                .frame(maxWidth: 760).padding(.horizontal, 24).padding(.vertical, 20)
                .frame(maxWidth: .infinity)
            }
            .defaultScrollAnchor(model.session.entries.isEmpty ? .top : .bottom)
            .onChange(of: model.session.entries.last?.id) { _, _ in proxy.scrollTo("end", anchor: .bottom) }
        }
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !model.session.busy, model.draft.isEmpty,
               let last = model.session.entries.last, last.kind == .failure || last.kind == .interrupted,
               let previous = model.session.entries.last(where: { $0.kind == .user }) {
                HStack {
                    if last.detail != "declined" {
                        Text("重试前请检查工作区内已完成的更改。").foregroundStyle(PelorusTheme.subtle)
                    }
                    Spacer()
                    Button("载入上次请求") {
                        model.draft = previous.text
                        focused = true
                    }.controlSize(.small)
                }.font(.caption)
            }
            if model.session.entries.isEmpty && model.installed {
                Text("退出 Orkyn 后仍会继续，点击停止可取消任务。")
                    .font(.caption).foregroundStyle(PelorusTheme.subtle)
            }
            if !model.installed {
                Text("未找到命令行工具。请先安装并登录，再重新打开此标签。")
                    .foregroundStyle(PelorusTheme.amber)
            }
            TextField("描述你想完成的任务…", text: $model.draft, axis: .vertical)
                .lineLimit(2...8).textFieldStyle(.plain).font(.body).focused($focused)
                .disabled(!model.installed)
                .onSubmit { model.send() }
            HStack(spacing: 8) {
                Image(systemName: "folder")
                Text(verbatim: worktree.displayName ?? worktree.name).lineLimit(1).help(worktree.path)
                if let branch = worktree.branch, branch != (worktree.displayName ?? worktree.name) {
                    Image(systemName: "arrow.triangle.branch")
                    Text(verbatim: branch).lineLimit(1).truncationMode(.middle)
                }
                Spacer()
                if !model.session.busy {
                    Toggle("执行前确认", isOn: $model.requireApproval)
                        .toggleStyle(.checkbox).fixedSize()
                        .help("此会话的新任务会先进入待处理，批准后才会启动。")
                }
                Button {
                    if model.session.busy { model.stop() } else { model.send() }
                } label: {
                    Image(systemName: model.session.busy ? "stop.fill" : "arrow.up")
                        .font(.body.weight(.semibold)).foregroundStyle(PelorusTheme.onAccent)
                        .frame(width: 31, height: 31).background(PelorusTheme.accent, in: Circle())
                }
                .buttonStyle(.plain)
                .disabled(model.stopping || (!model.session.busy && (!model.installed || model.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)))
                .accessibilityLabel(model.session.busy ? Text("停止") : Text("发送"))
            }
            .font(.caption).foregroundStyle(PelorusTheme.subtle)
        }
        .padding(16).pelorusCard(cornerRadius: 14)
        .frame(maxWidth: 760).padding(.horizontal, 24).padding(.bottom, 20)
    }
}

private struct AgentEntryView: View {
    let entry: AgentEntry
    let name: String
    let busy: Bool

    var body: some View {
        switch entry.kind {
        case .user:
            Text(verbatim: entry.text).textSelection(.enabled)
                .padding(.horizontal, 16).padding(.vertical, 12)
                .background(PelorusTheme.userBubble, in: RoundedRectangle(cornerRadius: 15))
                .frame(maxWidth: .infinity, alignment: .trailing).padding(.leading, 32)
        case .assistant:
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: name).font(.caption.weight(.semibold)).foregroundStyle(PelorusTheme.accentText)
                Text(verbatim: entry.text).lineSpacing(4).textSelection(.enabled)
            }
        case .tool:
            DisclosureGroup {
                Text(verbatim: entry.detail.isEmpty ? entry.text : entry.detail)
                    .textSelection(.enabled).font(.caption.monospaced()).padding(.top, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: entry.succeeded.map { $0 ? "checkmark.circle" : "exclamationmark.circle" } ?? (busy ? "clock" : "minus.circle"))
                        .foregroundStyle(entry.succeeded == true ? PelorusTheme.live : PelorusTheme.amber)
                    Text(verbatim: entry.text).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
                }
            }
            .padding(12).background(PelorusTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: 10))
        case .failure:
            Label { Text(verbatim: entry.text).textSelection(.enabled) } icon: { Image(systemName: "exclamationmark.triangle") }
                .foregroundStyle(PelorusTheme.amber)
        case .interrupted:
            Label(entry.detail == "declined" ? "请求已拒绝，任务未启动。" : "本轮已中断，未自动重发。", systemImage: "pause.circle")
                .font(.caption).foregroundStyle(PelorusTheme.subtle)
        case .terminal:
            if entry.succeeded == true {
                Label("已从终端返回，继续使用同一会话。", systemImage: "terminal")
                    .font(.caption).foregroundStyle(PelorusTheme.subtle)
            } else {
                Label { Text(verbatim: entry.text) } icon: { Image(systemName: "terminal") }.foregroundStyle(PelorusTheme.amber)
            }
        }
    }
}

extension AgentRuntime.Active.State {
    var icon: String {
        switch self {
        case .running: return "waveform"
        case .queued: return "clock"
        case .stopping: return "stop.circle"
        case .waitingCredit: return "clock.badge.exclamationmark"
        case .awaitingApproval: return "hand.raised"
        }
    }

    var displayTitle: LocalizedStringKey {
        switch self {
        case .waitingCredit: return "等待 Claude 余额恢复"
        case .awaitingApproval: return "等待审批"
        case .running: return "后台运行中"
        case .queued: return "排队中"
        case .stopping: return "正在停止…"
        }
    }
}
