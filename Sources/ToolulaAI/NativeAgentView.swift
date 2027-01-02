import SwiftUI
import ToolulaCore

struct AgentMenuItems: View {
    @EnvironmentObject private var app: AppState
    @ObservedObject var workbench: WorkbenchState
    let leafId: UUID

    var body: some View {
        ForEach(AgentPreferences.offered, id: \.self) { provider in
            Button { workbench.startAgent(provider, inLeaf: leafId) } label: {
                Label(provider.name, systemImage: CLIChatModel.icon(provider))
            }
        }
        if AgentPreferences.more { Button { app.openSettings(.agents) } label: { Label("添加更多 AI…", systemImage: "plus") } }
        Button { workbench.agentHistoryLeaf = leafId } label: {
            Label("编程会话历史", systemImage: "clock.arrow.circlepath")
        }
    }
}

struct AgentHistoryView: View {
    @ObservedObject var workbench: WorkbenchState
    @State private var history: [AgentHistoryItem] = []
    @State private var external: [ExternalAgentSession] = []
    @State private var query = ""
    @State private var error: String?

    private func matches(_ text: String) -> Bool { query.isEmpty || text.localizedCaseInsensitiveContains(query) }

    private func open(_ item: ExternalAgentSession) {
        guard let wt = workbench.selectedWorktree else { return }
        let leaf = workbench.agentHistoryLeaf
        Task {
            await workbench.openLocalSession(item, from: wt, inLeaf: leaf)
            if workbench.lastError == nil { workbench.agentHistoryLeaf = nil } else { error = workbench.lastError }
        }
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Text("编程会话历史").font(.heading)
                Spacer()
                Button("完成") { workbench.agentHistoryLeaf = nil }.keyboardShortcut(.cancelAction)
            }
            TextField("搜索会话", text: $query).softField()
            List {
              Section("Orkyn 会话") {
                ForEach(history.filter { matches($0.provider.name + " " + $0.title) }) { item in
                Button {
                    workbench.openAgent(item.provider, id: item.id, inLeaf: workbench.agentHistoryLeaf)
                    workbench.agentHistoryLeaf = nil
                } label: {
                    HStack {
                        Text(verbatim: item.provider.name).font(.small).foregroundStyle(PelorusTheme.accentText)
                            .frame(width: 86, alignment: .leading)
                        Text(verbatim: item.title).lineLimit(1)
                        Spacer()
                        Image(systemName: "arrow.up.right").foregroundStyle(PelorusTheme.subtle)
                    }
                    .padding(.vertical, 6).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                }
              }
              if !external.isEmpty {
                Section {
                    ForEach(external.filter { matches($0.provider.name + " " + $0.title) }) { item in
                        Button { open(item) } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(verbatim: item.provider.name).font(.small).foregroundStyle(PelorusTheme.accentText)
                                    Text(verbatim: item.updatedAt.formatted(date: .numeric, time: .shortened))
                                        .font(.tiny).foregroundStyle(PelorusTheme.subtle)
                                }.frame(width: 86, alignment: .leading)
                                Text(verbatim: item.title).lineLimit(1)
                                Spacer()
                                if workbench.importingLocal == item.id { ProgressView().controlSize(.mini) }
                                else if item.imported { Text("已导入").font(.small).foregroundStyle(PelorusTheme.subtle) }
                                Image(systemName: "square.and.arrow.down").foregroundStyle(PelorusTheme.subtle)
                            }
                            .padding(.vertical, 6).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).disabled(workbench.importingLocal != nil)
                        .help(Text("导入后在窗口中继续同一个会话。原记录文件不会被修改。"))
                        LocalChildList(session: item)
                    }
                } header: {
                    Text("本机 CLI 会话")
                }
              }
            }
            .overlay {
                if let error { Text(verbatim: error) }
                else if history.isEmpty && external.isEmpty { Text("当前工作区还没有编程会话").foregroundStyle(PelorusTheme.subtle) }
            }
        }
        .padding(20).frame(width: 520, height: 420)
        .onAppear {
            guard let wt = workbench.selectedWorktree else { return }
            do { history = try CoreBridge.shared.database?.agentHistory(worktreeId: wt.id) ?? [] }
            catch { self.error = error.localizedDescription }
            let db = CoreBridge.shared.database
            Task {
                let layout = CoreBridge.shared.layout
                let others = workbench.worktrees.map(\.path)
                external = await Task.detached { ExternalSessions.list(in: wt.path, others: others, store: db, layout: layout) }.value
            }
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
    @State private var confirmExit = false
    @State private var showingProgress = false
    @State private var picking = false
    @State private var dropping = false
    @State private var returning: AgentEntry?
    @State private var dismissedFollowUp: UUID?
    @StateObject private var keys = ComposerKeys()
    @ObservedObject private var tools = AgentToolHost.shared
    @AppStorage(SendKey.key) private var sendKey = SendKey.enter
    @ObservedObject private var agents = AgentModels.shared
    @FocusState private var focused: Bool
    private var provider: NativeAgent { model.session.provider }

    var body: some View {
        VStack(spacing: 0) {
            header
            if model.pendingTransfer != nil {
                Label("发送后，此助手将接手原 Fleet 任务，沿用工作区、预算与验收标准。", systemImage: "arrow.triangle.swap")
                    .font(.small).foregroundStyle(PelorusTheme.accentText).padding(10)
            }
            if let warning = model.warning {
                Text(verbatim: warning).foregroundStyle(PelorusTheme.amber).padding(12).textSelection(.enabled)
            }
            if let terminal = model.terminal {
                TerminalPaneView(handle: terminal.handle, worktree: worktree, workbench: workbench)
            } else {
                VStack(spacing: 0) {
                    transcript
                    WorkersPanel(session: model.session.id, workbench: workbench)
                    composer
                }
                .overlay {
                    if dropping {
                        RoundedRectangle(cornerRadius: 12).stroke(PelorusTheme.accent, lineWidth: 2).padding(4).allowsHitTesting(false)
                    }
                }
                .onDrop(of: [.fileURL, .image], isTargeted: $dropping) { providers in
                    guard model.installed else { return false }
                    model.drop(providers, root: worktree.path)
                    focused = true
                    return true
                }
            }
        }
        .foregroundStyle(PelorusTheme.ink)
        .background(PelorusTheme.canvas)
        .alert("结束终端并返回对话？", isPresented: $confirmExit) {
            Button("结束终端", role: .destructive) { model.stop() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("正在执行的命令可能会中断。也可以在终端输入 /exit 正常退出。")
        }
        .sheet(isPresented: $showingProgress) { SessionProgressView(session: model.session.id) }
        .sheet(item: $returning) { entry in
            ReturnSheet(model: model, entry: entry) { branch in show(branch, of: entry, instead: true) }
        }
        .onAppear {
            focused = model.draft.isEmpty
            AgentAlerts.shared.visible.insert(model.session.id)
        }
        .onDisappear { AgentAlerts.shared.visible.remove(model.session.id) }
        .onChange(of: sessionTitle, initial: true) { _, display in
            let session = model.session
            if workbench.agentTitles[session.id] != display { workbench.agentTitles[session.id] = display }
        }
    }

    /// The message goes back into the field. `instead` closes this tab; the conversation stays in the history.
    private func show(_ branch: AgentSession, of entry: AgentEntry, instead: Bool) {
        let old = model.session.id, tab = workbench.activeLayout.agentTab(old)
        workbench.openAgent(branch.provider, id: branch.id, inLeaf: tab?.0, draft: entry.text)
        if instead, let (leaf, id) = tab { workbench.closeTab(id, inLeaf: leaf) }
    }

    private func openBranch(before entry: AgentEntry) {
        Task { if let branch = await model.branch(before: entry) { show(branch, of: entry, instead: false) } }
    }

    private var sessionTitle: String {
        if let item = workbench.localSessions(for: worktree).first(where: { $0.id == model.session.id }) {
            return item.title
        }
        let title = model.session.title
        if title.hasPrefix("<system-reminder>") || title.hasPrefix("Background (from the session") {
            return provider.name
        }
        return title
    }

    private var header: some View {
        HStack(spacing: 8) {
            Button {
                app.openSettings(SettingsPage(rawValue: provider.rawValue))
            } label: {
                HStack(spacing: 6) {
                    ProviderMark(name: provider.name)
                    Text(verbatim: provider.name).font(.base.weight(.semibold))
                    if provider == .claude, let label = model.session.claudeAccount {
                        Text(verbatim: label).frame(maxWidth: 105).truncationMode(.tail)
                    }
                    Image(systemName: "chevron.down").font(.tiny).foregroundStyle(PelorusTheme.subtle)
                }
            }.buttonStyle(.plain).help(Text("管理账号"))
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
                    Text(model.queued ? model.queueTitle : "后台运行中")
                        .foregroundStyle(PelorusTheme.live).help("退出 Orkyn 后仍会继续，点击停止可取消任务。")
                }
            } else if model.session.ownRemoteID != nil && model.warning == nil {
                ViewThatFits(in: .horizontal) {
                    Label("已保存", systemImage: "checkmark.circle").fixedSize()
                    Image(systemName: "checkmark.circle").accessibilityLabel(Text("已保存"))
                }.foregroundStyle(PelorusTheme.subtle)
            }
            Spacer(minLength: 0)
            Button {
                if model.terminal == nil { model.openTerminal() } else { confirmExit = true }
            } label: {
                Label(model.terminal == nil ? "终端" : "对话", systemImage: model.terminal == nil ? "terminal" : "bubble.left")
                    .font(.note.weight(.medium)).fixedSize()
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(PelorusTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: 8))
            }.buttonStyle(.plain)
            .disabled(!model.installed || model.session.ownRemoteID == nil || (model.session.busy && model.terminal == nil) || model.stopping)
            .help(Text("收到会话 ID 后，可在两轮对话之间切换到终端"))
            if model.session.duty == nil { ProjectMemoryButton(projectId: worktree.projectId, compact: true).buttonStyle(.plain) }
            Menu {
                Button("自动进度") { showingProgress = true }
                Divider()
                ForEach(AgentPreferences.offered.filter { $0 != provider }, id: \.self) { target in
                    Button(String(format: String(localized: "交接给 %@"), target.name)) { handOff(to: target) }
                        .disabled(target.executable == nil || model.session.busy || model.terminal != nil || !model.session.entries.contains { $0.kind == .user })
                }
            } label: {
                Image(systemName: "arrowshape.turn.up.right").accessibilityLabel(Text("交接给其他助手")).frame(width: 22, height: 22)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .help(Text("在本地整理交接说明并开新会话，不调用模型。发送前可以修改。"))
            Button { workbench.agentHistoryLeaf = workbench.focusedLeaf.id } label: {
                Image(systemName: "clock.arrow.circlepath").frame(width: 22, height: 22)
            }
            .buttonStyle(.plain).accessibilityLabel(Text("编程会话历史")).help(Text("编程会话历史"))
        }
        .font(.small).lineLimit(1)
        .padding(.horizontal, 20).padding(.vertical, 8)
        .overlay(alignment: .bottom) { PelorusTheme.border.frame(height: 1) }
    }

    /// The CLI's own models and effort levels. Applies from the next turn of the same session.
    private var modelMenu: some View {
        let session = model.session
        let selection = CLIChatModel.id(provider, session.model ?? "")
        let name = session.model == nil ? String(localized: "默认模型")
            : CLIChatModel.model(selection, profile: session.codexProfile)?.name ?? session.model ?? ""
        return Button { picking.toggle() } label: {
            HStack(spacing: 4) {
                Image(systemName: "slider.horizontal.3")
                Text(verbatim: session.effort == nil ? name : name + " · " + CLIChatModel.effortName(session.effort))
                    .frame(maxWidth: 200).truncationMode(.tail)
                Image(systemName: "chevron.down").font(.tiny)
            }.contentShape(Rectangle())
        }
        .buttonStyle(.plain).fixedSize()
        .foregroundStyle(PelorusTheme.ink)
        .disabled(session.busy || model.terminal != nil)
        .help(Text("为这个会话选择模型，从下一轮开始生效，继续同一个会话。"))
        .popover(isPresented: $picking, arrowEdge: .top) {
            ModelPickerPanel(selection: selection, reasoning: .constant("none"),
                             effort: Binding(get: { model.session.effort }, set: { model.setModel(model.session.model, effort: $0) }),
                             only: provider, profile: session.codexProfile, pick: { id in
                let levels = CLIChatModel.model(id, profile: session.codexProfile)?.efforts ?? []
                model.setModel(CLIChatModel.parse(id)?.model, effort: model.session.effort.flatMap { levels.contains($0) ? $0 : nil })
            }, manage: {})
        }
    }

    private func handOff(to target: NativeAgent) {
        let session = model.session
        let directory = worktree.path
        let leaf = workbench.focusedLeaf.id
        guard let database = CoreBridge.shared.database else { return }
        Task {
            do {
                let (brief, transfer) = try await Task.detached {
                    let transfer = try database.prepareFleetTransfer(from: session)
                    return (AgentHandoff.brief(session, directory: directory, to: target, fleet: transfer?.context, record: AgentHandoff.saveRecord(session)), transfer)
                }.value
                guard workbench.selectedWorktree?.id == session.worktreeId, !model.session.busy,
                      session.entries.last?.id == model.session.entries.last?.id else { return }
                workbench.openAgent(target, inLeaf: leaf, draft: brief, transfer: transfer)
            } catch { model.warning = error.localizedDescription }
        }
    }

    private var transcript: some View {
        // Its actions stay visible, so that they are found.
        let latest = model.session.entries.last { AgentRuntime.branches(model.session, at: $0) }?.id
        return conversation(latest)
    }

    private func conversation(_ latest: UUID?) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 21) {
                    if model.session.entries.isEmpty {
                        VStack(spacing: 12) {
                            ProviderMark(name: provider.name, size: 40)
                            Text(verbatim: provider.name).font(PelorusTheme.editorialFont(size: 26))
                            Text("从当前工作区开始。发送一条消息后，可在终端继续同一会话。")
                                .foregroundStyle(PelorusTheme.subtle).multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity).padding(.top, 72)
                    }
                    ForEach(model.session.entries.filter { $0.kind != .assistant || !$0.text.isEmpty }) { entry in
                        AgentEntryView(entry: entry, name: provider.name, busy: model.session.busy,
                                       latest: entry.id == latest, branches: !model.session.busy && model.terminal == nil && AgentRuntime.branches(model.session, at: entry),
                                       open: { workbench.openAgent($0, id: $1) },
                                       goBack: { returning = entry }, branch: { openBranch(before: entry) })
                            .equatable()
                    }
                    AgentToolRequests(session: model.session.id, workbench: workbench)
                    if model.session.busy, !model.awaitingApproval, !model.waitingCredit, model.session.entries.last?.kind != .assistant {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.mini)
                            Text(model.stopping ? "正在停止…" : model.queued ? model.queueTitle : "思考中…")
                        }.font(.note).foregroundStyle(PelorusTheme.subtle)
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

    private var followUp: AgentFollowUp? {
        guard let state = workbench.gitSnapshot, state.root == worktree.path else { return nil }
        return AgentFollowUp.next(model.session, conflicts: !state.conflicts.isEmpty, changed: !state.changes.isEmpty)
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !model.session.busy, model.draft.isEmpty, model.pictures.isEmpty,
               let last = model.session.entries.last, last.kind == .failure || last.kind == .interrupted,
               let previous = model.session.entries.last(where: { $0.kind == .user && !$0.isSteered && !$0.text.hasPrefix(Orchestration.mark) }) {
                HStack {
                    if last.detail != "declined" {
                        Text("重试前请检查工作区内已完成的更改。").foregroundStyle(PelorusTheme.subtle)
                    }
                    Spacer()
                    Button("载入上次请求") {
                        model.load(previous.text)
                        focused = true
                    }.controlSize(.small)
                }.font(.small)
            }
            let next = followUp, saves = tools.enabled && AgentFollowUp.savesSkill(model.session)
            if model.installed, model.draft.isEmpty, model.pictures.isEmpty, model.queue.isEmpty,
               !model.awaitingApproval, dismissedFollowUp != model.session.entries.last?.id, next != nil || saves {
                HStack(spacing: 14) {
                    if let next {
                        Button {
                            model.load(next.prompt)
                            focused = true
                        } label: { Label { Text(verbatim: next.title) } icon: { Image(systemName: "text.bubble") } }
                            .buttonStyle(.plain).help(Text(verbatim: next.prompt))
                    }
                    if saves {
                        Button { model.send(AgentFollowUp.skillPrompt) } label: { Label("存成技能", systemImage: "sparkles") }
                            .buttonStyle(.plain).help(Text("把这次的做法存成技能，下次一句话就能用"))
                    }
                    Spacer()
                    Button { dismissedFollowUp = model.session.entries.last?.id } label: { Image(systemName: "xmark") }
                        .buttonStyle(.plain).accessibilityLabel(Text("关闭"))
                }.font(.small).foregroundStyle(PelorusTheme.subtle)
            }
            if model.session.entries.isEmpty && model.installed {
                Text("退出 Orkyn 后仍会继续，点击停止可取消任务。")
                    .font(.small).foregroundStyle(PelorusTheme.subtle)
            }
            if !model.installed {
                HStack {
                    Text("未找到命令行工具。请先安装并登录，再重新打开此标签。").foregroundStyle(PelorusTheme.amber)
                    Link("安装说明", destination: model.session.provider.website)
                }
            }
            if !model.queue.isEmpty { AgentQueueList(model: model) }
            if model.session.planning == true { PlanStrip(model: model) }
            AgentComposerField(model: model, worktree: worktree, focused: $focused, keys: keys)
            ViewThatFits(in: .horizontal) {
                controls(words: true)
                controls(words: false)
            }
            .font(.small).foregroundStyle(PelorusTheme.subtle)
        }
        .padding(16).orkComposer()
        .overlay(alignment: .bottomLeading) {
            HStack(spacing: 8) {
                Button {
                    NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: worktree.path)
                } label: {
                    Label(worktree.displayName ?? worktree.name, systemImage: "folder")
                }.buttonStyle(.plain).help(Text(verbatim: worktree.path))
                if let branch = worktree.branch, branch != (worktree.displayName ?? worktree.name) {
                    Label(branch, systemImage: "arrow.triangle.branch")
                }
            }.lineLimit(1).truncationMode(.middle).font(.note).foregroundStyle(PelorusTheme.subtle)
                .padding(.horizontal, 8).offset(y: 25)
        }
        .frame(maxWidth: 760).padding(.horizontal, 24).padding(.bottom, 42)
    }

    /// Without words when there is little room.
    private func controls(words: Bool) -> some View {
            HStack(spacing: 6) {
                Button { model.choose(root: worktree.path); focused = true } label: { ComposerLabel(title: "图片和文件", icon: "paperclip", words: words) }
                    .buttonStyle(.plain).disabled(!model.installed)
                    .help(Text("添加图片或文件。也可以拖入、粘贴，或输入 @ 引用文件。")).accessibilityLabel(Text("添加图片或文件"))
                if provider == .claude {
                    Button {
                        focused = true
                        // The field takes the focus first.
                        DispatchQueue.main.async { keys.beginCommand() }
                    } label: { ComposerLabel(title: "命令", icon: nil, words: words) }
                        .buttonStyle(.plain).disabled(!model.installed).help(Text("命令和技能。也可以在开头输入 /。")).accessibilityLabel(Text("命令"))
                    if model.session.duty == nil {
                        Button { model.setPlanning(model.session.planning != true); focused = true } label: {
                            ComposerLabel(title: "先做计划", icon: "list.bullet.clipboard", words: words, on: model.session.planning == true)
                        }
                            .buttonStyle(.plain).disabled(!model.installed || model.session.busy)
                            .help(Text("Claude 先读代码并给出计划，你同意后才动手。快捷键 ⇧⇥")).accessibilityLabel(Text("先做计划"))
                            .accessibilityAddTraits(model.session.planning == true ? .isSelected : [])
                    }
                }
                if provider != .claude, model.session.duty == nil {
                    Button {
                        focused = true
                        DispatchQueue.main.async { keys.beginCommand() }
                    } label: { ComposerLabel(title: "技能", icon: "sparkles", words: words) }
                        .buttonStyle(.plain).disabled(!model.installed).help(Text("使用技能。也可以在开头输入 /。")).accessibilityLabel(Text("使用技能"))
                }
                modelMenu.padding(.leading, 4)
                Spacer(minLength: 0)
                if !model.session.busy {
                    Toggle("执行前确认", isOn: $model.requireApproval)
                        .toggleStyle(.switch).controlSize(.mini).fixedSize()
                        .help("此会话的新任务会先进入待处理，批准后才会启动。")
                }
                if model.session.busy, model.terminal == nil, !model.message.isEmpty {
                    if model.canSteer { Button { model.enqueue(now: true) } label: { Text("立即插话") + Text(verbatim: " " + sendKey.steer) }.buttonStyle(.plain).foregroundStyle(PelorusTheme.accentText)
                        .help(Text("不等这一轮结束，在下一步之前告诉智能体。")) }
                    Button { model.enqueue() } label: { Text("排队") + Text(verbatim: " " + sendKey.symbol) }.buttonStyle(.plain).foregroundStyle(PelorusTheme.accentText)
                        .help(Text("这一轮结束后自动发送。"))
                }
                if model.terminal == nil, let context = model.session.context, let level = context.level {
                    ContextGauge(model: model, directory: worktree.path, context: context, level: level)
                }
                Button {
                    if model.session.busy { model.stop() } else { model.send() }
                } label: {
                    Image(systemName: model.session.busy ? "stop.fill" : "arrow.up")
                        .font(.base.weight(.semibold)).foregroundStyle(PelorusTheme.onAccent)
                        .frame(width: 31, height: 31).background(PelorusTheme.accent, in: Circle())
                }
                .buttonStyle(.plain)
                .disabled(model.stopping || (!model.session.busy && (!model.installed || model.message.isEmpty)))
                .accessibilityLabel(model.session.busy ? Text("停止") : Text("发送"))
            }
    }
}

enum AgentTranscript {
    /// Only fold a complete tool event. Mixed prose and code must stay visible.
    static func toolBlock(_ raw: String) -> (name: String, detail: String)? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for tag in ["external_agent_tool_call", "external_agent_tool_result"] {
            let close = "[/\(tag)]"
            guard value.hasPrefix("[\(tag):") || value.hasPrefix("[\(tag)]"),
                  let end = value.firstIndex(of: "]"), let tail = value.range(of: close),
                  tail.upperBound == value.endIndex, tail.lowerBound > end else { continue }
            let name = value[..<end].dropFirst(tag.count + 1).trimmingCharacters(in: CharacterSet(charactersIn: ": "))
            let detail = value[value.index(after: end)..<tail.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            return (name.isEmpty ? String(localized: "工具输出") : name, detail)
        }
        return nil
    }

    /// Hide transport delimiters only when they occupy a whole line outside a code block.
    static func displayText(_ raw: String) -> String {
        guard raw.contains("external_agent_tool_result") || raw.contains("<EXTERNAL SESSION IMPORTED>") else { return raw }
        var fence: String?
        return raw.components(separatedBy: "\n").filter { line in
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if let current = fence {
                if trimmed.hasPrefix(current) { fence = nil }
                return true
            }
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") { fence = String(trimmed.prefix(3)) }
            return !["<EXTERNAL SESSION IMPORTED>", "[external_agent_tool_result]", "[/external_agent_tool_result]"].contains(trimmed)
        }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

private struct AgentEntryView: View, Equatable {
    /// While an answer streams, only its own entry changes.
    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.entry.id == b.entry.id && a.busy == b.busy && a.branches == b.branches && a.latest == b.latest && a.name == b.name && a.entry.succeeded == b.entry.succeeded
            && a.entry.text == b.entry.text && a.entry.detail == b.entry.detail
    }

    let entry: AgentEntry
    let name: String
    let busy: Bool
    let latest: Bool
    let branches: Bool
    let open: (NativeAgent, UUID) -> Void
    let goBack: () -> Void
    let branch: () -> Void
    @State private var hovering = false

    /// One view for each entry. Otherwise the list has to build all of them to know how many rows there are.
    var body: some View {
        VStack(alignment: .leading, spacing: 21) { content }.frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var content: some View {
        switch entry.kind {
        case .user where entry.text.hasPrefix(Orchestration.mark):
            WorkerNews(text: entry.text)
        case .user:
            let (words, pictures) = AgentAttachments.split(WorkerNews.task(entry.text))
            VStack(alignment: .trailing, spacing: 4) {
                VStack(alignment: .leading, spacing: 10) {
                    if !pictures.isEmpty {
                        AgentPictureStrip(pictures: pictures, size: 96)
                            .frame(width: CGFloat(min(pictures.count, 4)) * 104 - 8)
                    }
                    if let goal = AgentHandoff.originalGoal(words) {
                        DisclosureGroup {
                            Text(verbatim: words).textSelection(.enabled).padding(.top, 6)
                        } label: {
                            Label("交接说明", systemImage: "arrow.triangle.swap").font(.note.weight(.medium))
                        }
                        Text(verbatim: goal).lineLimit(3).textSelection(.enabled)
                    } else if !words.isEmpty { Text(verbatim: words).font(.system(size: 15)).lineSpacing(4).textSelection(.enabled) }
                }
                    .padding(.horizontal, 16).padding(.vertical, 12)
                    .background(PelorusTheme.userBubble, in: RoundedRectangle(cornerRadius: 15))
                if entry.isSteered { Text("中途插话").font(.small).foregroundStyle(PelorusTheme.subtle) }
                else {
                    CodingMessageActions(text: words, goBack: branches ? goBack : nil, branch: branches ? branch : nil)
                        .opacity(hovering || latest && branches ? 1 : 0)
                }
            }
                .contentShape(Rectangle()).onHover { hovering = $0 }
                .frame(maxWidth: .infinity, alignment: .trailing).padding(.leading, 32)
        case .assistant:
            let text = AgentTranscript.displayText(entry.text)
            if let block = AgentTranscript.toolBlock(entry.text) {
                DisclosureGroup {
                    Text(verbatim: block.detail).textSelection(.enabled).font(.note.monospaced())
                        .frame(maxWidth: .infinity, alignment: .leading).padding(10)
                        .background(PelorusTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: 9))
                } label: {
                    Label(block.name, systemImage: "terminal").font(.note)
                        .foregroundStyle(PelorusTheme.subtle).lineLimit(1)
                }
            } else if !text.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 7) {
                        ProviderMark(name: name, size: 16)
                        Text(verbatim: name).font(.note.weight(.semibold))
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(text, forType: .string)
                        } label: { Image(systemName: "doc.on.doc").font(.small) }
                            .buttonStyle(.plain).foregroundStyle(PelorusTheme.subtle)
                            .accessibilityLabel(Text("复制")).help(Text("复制"))
                    }
                    MarkdownText(text: text).font(.system(size: 15)).lineSpacing(5)
                }
            }
        case .tool where entry.compaction != nil:
            if let (before, after) = entry.compaction { CompactionMark(before: before, after: after) }
        case .tool where entry.restoredFiles != nil:
            RestoredFiles(files: entry.restoredFiles ?? [])
        case .tool:
            DisclosureGroup {
                Text(verbatim: entry.detail.isEmpty ? entry.text : entry.detail)
                    .textSelection(.enabled).font(.small.monospaced()).padding(.top, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: entry.succeeded.map { $0 ? "checkmark.circle" : "exclamationmark.circle" } ?? (busy ? "clock" : "minus.circle"))
                        .foregroundStyle(entry.succeeded == true ? PelorusTheme.live : PelorusTheme.amber)
                    let label = AgentToolLabel(entry)
                    if let title = label.title { Label { Text(verbatim: title) } icon: { Image(systemName: label.icon) }.font(.note).fixedSize() }
                    Text(verbatim: label.target).font(.note.monospaced()).foregroundStyle(label.title == nil ? PelorusTheme.ink : PelorusTheme.subtle)
                        .lineLimit(1).truncationMode(.middle)
                }
            }
            .padding(.vertical, -4).padding(.horizontal, 8)   // steps belong together
            let pictures = AgentPictures.find(entry)
            if !pictures.isEmpty { AgentPictures(paths: pictures) }
        case .failure:
            // The background helper may speak another language than the app.
            let agent = NativeAgent.allCases.first { $0.name == name && $0.signInCommand.map(entry.text.contains) == true }
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Label {
                    if agent != nil { Text("\(name) 还没有登录。登录后重新发送。") } else { Text(verbatim: entry.text).textSelection(.enabled) }
                } icon: { Image(systemName: "exclamationmark.triangle") }.foregroundStyle(PelorusTheme.amber)
                if let agent { Button("登录…") { WorkbenchState.shared.signIn(agent) }.buttonStyle(.studioSoft).controlSize(.small) }
            }
        case .interrupted where AgentRelay.relayed(entry) != nil:
            if let (agent, id) = AgentRelay.relayed(entry) {
                HStack(spacing: 8) {
                    Label(String(format: String(localized: "额度已用完，已接力到 %@"), agent.name), systemImage: "arrow.triangle.branch")
                        .font(.small).foregroundStyle(PelorusTheme.subtle)
                    Button("打开接力会话") { open(agent, id) }.buttonStyle(.studioSoft).controlSize(.small)
                }
            }
        case .interrupted:
            Label(entry.detail == "omitted" ? "已省略较早的记录" : entry.detail == "declined" ? "请求已拒绝，任务未启动。" : "本轮已中断，未自动重发。",
                  systemImage: entry.detail == "omitted" ? "ellipsis.circle" : "pause.circle")
                .font(.small).foregroundStyle(PelorusTheme.subtle)
        case .terminal:
            if entry.succeeded == true {
                Label("已从终端返回，继续使用同一会话。", systemImage: "terminal")
                    .font(.small).foregroundStyle(PelorusTheme.subtle)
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

extension AgentRuntime.Active {
    var displayTitle: LocalizedStringKey {
        if manuallyPaused == true { return "已暂停" }
        guard state == .queued else { return state.displayTitle }
        if waitsForCheckout == true { return "等待工作区空闲" }
        return ahead.map(QueuePlace.title) ?? state.displayTitle
    }
}

enum QueuePlace {
    static func title(_ ahead: Int) -> LocalizedStringKey {
        ahead == 0 ? "排队中，下一个开始" : "排队中，前面还有 \(ahead) 个"
    }
}
