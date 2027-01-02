import SwiftUI
import ToolulaCore

/// Account waits are kept separate from approval actions.
struct NeedsYouView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var chat: ChatStore
    @EnvironmentObject var automations: AutomationStore
    @EnvironmentObject var app: AppState
    @ObservedObject var workbench: WorkbenchState
    @ObservedObject private var fleet = FleetOrchestrator.shared
    @ObservedObject private var bots = BotOrchestrator.shared
    @ObservedObject private var github = GitHubMonitor.shared
    @ObservedObject private var workflows = WorkflowCenter.shared


    /// Nothing is preselected, so ⌘↩ acts only after the user picks a card with the arrow keys.
    @State private var focused: String?
    @State private var repairProviders: [String: NativeAgent] = [:]

    /// Cards in display order with their primary action. Uncertain GitHub replies are excluded on purpose.
    private var entries: [(id: String, run: () -> Void)] {
        var list: [(id: String, run: () -> Void)] = []
        for item in workbench.agentReviews where !item.needsAnswer { list.append(("n" + "\(item.id)", { workbench.decide(item, allow: true) })) }
        for repair in github.pendingRepairs where repair.status == .pending {
            let chosen = repairProviders[repair.id] ?? repair.provider
            guard chosen.executable != nil, !github.approvingRepairs.contains(repair.id) else { continue }
            list.append(("p" + repair.id, { approveRepair(repair, provider: chosen) }))
        }
        for item in chat.approvals { list.append(("c" + item.id.uuidString, { chat.answerApproval(item.id, true) })) }
        if let item = automations.approval { list.append(("a", { automations.answer(item.id, true) })) }
        for run in bots.pendingRequests {
            guard let bot = bots.bots.first(where: { $0.id == run.botId }), bot.enabled, bot.runner.executableName != nil,
                  workbench.projects.contains(where: { $0.id == bot.projectId }) else { continue }
            list.append(("b" + run.id, { bots.approveBackground(run) }))
        }
        for thread in bots.githubReplies where thread.reply != .uncertain {
            list.append(("g" + thread.runID, { bots.publishGitHubReply(thread) }))
        }
        for thread in bots.chatReplies where thread.reply != .uncertain {
            list.append(("m" + thread.runID, { bots.publishChatReply(thread) }))
        }
        return list
    }

    private func move(_ step: Int) {
        let ids = entries.map(\.id)
        guard !ids.isEmpty else { return }
        let index = focused.flatMap { ids.firstIndex(of: $0) }
        focused = ids[index.map { min(max($0 + step, 0), ids.count - 1) } ?? (step > 0 ? 0 : ids.count - 1)]
    }

    private func runFocused() {
        guard let focused, let entry = entries.first(where: { $0.id == focused }) else { return }
        entry.run()
        self.focused = nil
    }

    private func mark<V: View>(_ id: String, _ view: V) -> some View {
        view.overlay(RoundedRectangle(cornerRadius: Radius.card)
                .stroke(PelorusTheme.accent, lineWidth: 2).opacity(focused == id ? 1 : 0))
            .id(id)
            .animation(.easeOut(duration: 0.12), value: focused)
    }
    private var waitingBots: [BotRunRecord] { bots.runs.filter { bots.waitingCreditIDs.contains($0.id) } }
    private var waiting: Bool { !workbench.waitingForCredit.isEmpty || !waitingBots.isEmpty }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("待处理", systemImage: "tray.full").font(.title2.bold())
                Spacer()
                SheetCloseButton()
            }.padding(20)
            PaneLine()
            if let error = workbench.reviewError ?? github.repairError ?? bots.lastError {
                Text(verbatim: error).foregroundStyle(PelorusTheme.danger).padding()
            }
            if !waiting && workbench.agentReviews.isEmpty && github.pendingRepairs.isEmpty && chat.approvals.isEmpty && automations.approval == nil &&
                bots.pendingRequests.isEmpty && bots.unpublishedReplies == 0 && fleet.pendingRequests.isEmpty && workflows.waiting.isEmpty {
                ContentUnavailableView("暂无待处理请求", systemImage: "checkmark.circle")
            } else {
                AdaptiveScroll {
                    VStack(spacing: 12) {
                        if waiting { creditSection }
                        ForEach(workflows.waiting) { WorkflowCard(run: $0) }
                        ForEach(workbench.agentReviews) { item in
                            if item.needsAnswer { AgentAnswerCard(item: item, workbench: workbench) } else { mark("n" + "\(item.id)", nativeCard(item)) }
                        }
                        ForEach(github.pendingRepairs) { repair in
                            mark("p" + repair.id, repairCard(repair))
                        }
                        ForEach(chat.approvals, id: \.id) { item in
                            let conversation = chat.conversations.first { $0.id == item.conversationId }
                            let title = conversation?.title ?? ""
                            mark("c" + item.id.uuidString, card("bubble.left", title.isEmpty ? item.call.name : "\(title) · \(item.call.name)",
                                 conversation?.workDir ?? "", item.summary) {
                                Button("拒绝") { chat.answerApproval(item.id, false) }
                                Button("允许") { chat.answerApproval(item.id, true) }.buttonStyle(.pelorusPrimary)
                            })
                        }
                        if let item = automations.approval {
                            mark("a", card("clock", item.taskName, "", item.summary) {
                                Button("拒绝") { automations.answer(item.id, false) }
                                Button("允许") { automations.answer(item.id, true) }.buttonStyle(.pelorusPrimary)
                            })
                        }
                        ForEach(bots.pendingRequests) { run in
                            mark("b" + run.id, botCard(run))
                        }
                        ForEach(bots.githubReplies) { thread in
                            mark("g" + thread.runID, replyCard(thread))
                        }
                        ForEach(bots.chatReplies) { thread in
                            mark("m" + thread.runID, chatReplyCard(thread))
                        }
                        ForEach(fleet.pendingRequests) { item in
                            card("square.stack.3d.up", item.title, item.fromName, item.body) {
                                Button("多 Agent 分配台") {
                                    app.section = .workspace
                                    if fleet.runs.contains(where: { $0.id == item.runId }) { fleet.selectedRunId = item.runId }
                                    workbench.board = .fleet
                                    dismiss()
                                }
                            }
                        }
                    }.padding(20)
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if !entries.isEmpty {
                Text("↑↓ 选择 · ⌘↩ 执行所选的主要操作")
                    .font(TypeScale.caption).foregroundStyle(PelorusTheme.tertiary)
                    .frame(maxWidth: .infinity).padding(.vertical, Space.s)
            }
        }
        .background {
            Group {
                Button("") { move(1) }.keyboardShortcut(.downArrow, modifiers: [])
                Button("") { move(-1) }.keyboardShortcut(.upArrow, modifiers: [])
                Button("") { runFocused() }.keyboardShortcut(.return, modifiers: .command)
            }
            .opacity(0).allowsHitTesting(false).accessibilityHidden(true)
        }
        .frame(width: 580).frame(minHeight: 260, maxHeight: 640)
        .toastHost()
        .onAppear { github.reloadRepairs() }
        .onDisappear { workbench.reviewError = nil; github.repairError = nil }
    }

    private func approveRepair(_ repair: GitHubRepair, provider: NativeAgent) {
        github.approveRepair(repair, provider: provider, worktreeId: nil) { session in
            dismiss()
            workbench.selectedWorktreeId = session.worktreeId
            workbench.openAgent(provider, id: session.id)
        }
    }

    private func repairCard(_ repair: GitHubRepair) -> some View {
        let chosen = repairProviders[repair.id] ?? repair.provider
        let busy = repair.status == .preparing || github.approvingRepairs.contains(repair.id)
        let checksText = repair.failedChecks.isEmpty
            ? String(localized: "检查未通过，批准后将拉取失败日志并在隔离工作区修复和复测。")
            : repair.failedChecks.joined(separator: "\n")
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label { Text(verbatim: "PR #\(repair.number) · \(repair.repo)") } icon: {
                    Image(systemName: "wrench.and.screwdriver").foregroundStyle(PelorusTheme.amber)
                }.font(.headline)
                Spacer()
                Text(verbatim: String(repair.headSHA.prefix(8)))
                    .font(.caption.monospaced()).foregroundStyle(.secondary)
            }
            if !repair.title.isEmpty {
                Text(verbatim: repair.title).font(.callout.weight(.medium)).lineLimit(2)
            }
            Text(verbatim: checksText)
                .font(repair.failedChecks.isEmpty ? .callout : .system(.caption, design: .monospaced))
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10).background(PelorusTheme.canvas, in: RoundedRectangle(cornerRadius: 8))
            if let error = repair.error, !error.isEmpty {
                Text(verbatim: error).font(.caption).foregroundStyle(PelorusTheme.amber)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                Picker("编程助手", selection: Binding(
                    get: { chosen },
                    set: { repairProviders[repair.id] = $0 }
                )) {
                    ForEach(AgentPreferences.offered, id: \.self) { cli in
                        Text(verbatim: cli.name).tag(cli).disabled(cli.executable == nil)
                    }
                }.labelsHidden().controlSize(.small).fixedSize().disabled(busy)
                if let url = repair.url {
                    Link("在 GitHub 打开", destination: url).font(.caption).tint(PelorusTheme.accentText)
                }
                Spacer()
                if busy { ProgressView().controlSize(.mini) }
                Button("忽略") { github.dismissRepair(repair) }.disabled(busy)
                Button("批准并隔离修复") { approveRepair(repair, provider: chosen) }
                    .buttonStyle(.pelorusPrimary)
                    .disabled(busy || chosen.executable == nil)
            }
        }
        .padding(16).pelorusCard(elevated: true, cornerRadius: 10)
    }

    private func jump(_ target: TaskLink.Target) {
        dismiss()
        workbench.navigate(target, app: app)
    }

    private var creditSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("等待 Claude 余额恢复", systemImage: "clock").font(.headline).foregroundStyle(PelorusTheme.amber)
                Spacer()
                Button("管理账号") { app.showRequests = false; app.openSettings(.claude) }
            }
            Text("开启自动切换后，可用账号恢复时会继续原任务。").font(.caption).foregroundStyle(.secondary)
            ForEach(workbench.waitingForCredit) { job in
                HStack {
                    Text(verbatim: job.title).lineLimit(1)
                    Spacer()
                    Button("查看会话") { jump(.session(job.worktreeId, job.provider, job.id)) }
                }
            }
            ForEach(waitingBots) { job in
                HStack {
                    Text(verbatim: bots.bots.first(where: { $0.id == job.botId })?.name ?? job.botId).lineLimit(1)
                    Spacer()
                    Button("查看运行记录") { jump(.bot(job.id)) }
                }
            }
        }.padding(16).pelorusCard(elevated: true, cornerRadius: 10)
    }

    /// Collapse only known wrapper fields. Never hide extra arguments, a different
    /// working directory, a remote environment or a patch behind a tool's title.
    static func command(for item: AgentRuntime.Review) -> String? {
        guard !item.tool.isEmpty,
              var fields = try? JSONSerialization.jsonObject(with: Data(item.detail.utf8)) as? [String: Any]
        else { return nil }
        var key = "command"
        if item.provider == .codex, item.tool == "Shell", fields["environmentId"] as? String == "local" {
            fields["environmentId"] = nil
        }
        if item.provider == .gemini, item.tool == "execute" {
            key = "title"
            if let blocks = fields["content"] as? [[String: Any]], blocks.count == 1,
               blocks[0].count == 2, blocks[0]["type"] as? String == "content",
               let text = blocks[0]["content"] as? [String: String], text.count == 2,
               text["type"] == "text", let note = text["text"],
               note.hasPrefix("[current working directory "), note.hasSuffix("]") {
                let path = String(note.dropFirst("[current working directory ".count).dropLast())
                if path == item.directory || path == "/private" + item.directory && item.directory.hasPrefix("/var/") {
                    fields["content"] = nil
                }
            }
        }
        guard fields.count == 1, let value = fields[key] as? String, !value.isEmpty,
              value.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return value
    }

    private func nativeCard(_ item: AgentRuntime.Review) -> some View {
        let title = item.tool.isEmpty ? item.provider.name : item.provider.name + " · " + item.tool
        let command = Self.command(for: item)
        let context = item.context.components(separatedBy: "\n").filter {
            !$0.isEmpty && $0 != item.tool && $0 != command && $0 != item.directory
        }
        let folder = URL(fileURLWithPath: item.directory).resolvingSymlinksInPath().path + "/"
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label { Text(verbatim: title) } icon: {
                    Image(systemName: "hand.raised").foregroundStyle(PelorusTheme.accentText)
                }.font(.headline).layoutPriority(1)
                Spacer()
                Label {
                    Text(verbatim: item.directory).lineLimit(1).truncationMode(.middle)
                } icon: { Image(systemName: "folder") }
                    .font(.caption).foregroundStyle(.secondary).help(Text(verbatim: item.directory))
            }
            Text(verbatim: command ?? item.detail)
                .font(item.tool.isEmpty ? .body : .system(.body, design: .monospaced))
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12).background(PelorusTheme.canvas, in: RoundedRectangle(cornerRadius: 10))
            ForEach(context.indices, id: \.self) { i in
                let field = context[i]
                if field.hasPrefix(folder) {
                    Label { Text(verbatim: "./" + field.dropFirst(folder.count)) } icon: { Image(systemName: "doc") }
                        .help(Text(verbatim: field))
                } else {
                    Text(verbatim: field).textSelection(.enabled)
                }
            }
            .font(.caption).foregroundStyle(.secondary)
            HStack {
                if let job = workbench.activeAgents.first(where: { $0.id == item.sessionId }) {
                    Button("查看会话") { jump(.session(job.worktreeId, job.provider, job.id)) }
                }
                Spacer()
                Button("拒绝") { workbench.decide(item, allow: false) }
                Button(item.provider == .codex && item.tool == "Permissions" ? "允许本轮" : "仅允许一次") {
                    workbench.decide(item, allow: true)
                }
                    .buttonStyle(.pelorusPrimary)
            }
        }
        .padding(16).pelorusCard(elevated: true, cornerRadius: 10)
    }

    private func botCard(_ run: BotRunRecord) -> some View {
        let bot = bots.bots.first { $0.id == run.botId }
        let project = workbench.projects.first { $0.id == bot?.projectId }
        let context = [bot?.runner.rawValue, project?.name, run.triggerReason].compactMap { $0 }.joined(separator: " · ")
        let link = bots.delegations.first { $0.id == run.id }
        let title = link.map { $0.source + " → " + $0.target } ?? bot?.name ?? run.botId
        return card("cpu", title, context, run.summary) {
            Button("拒绝") { bots.rejectQueuedRun(run) }
            if let bot, bot.enabled {
                if bot.runner.executableName != nil {
                    Button("后台运行") { bots.approveBackground(run) }
                        .disabled(project == nil).buttonStyle(.pelorusPrimary)
                } else if link == nil {
                    Button("立即运行") { bots.startQueuedRun(run, chat: chat) }.buttonStyle(.pelorusPrimary)
                }
            }
        }
    }

    /// Publishing is outward-facing, so the full text is shown and nothing is sent without this click.
    private func replyCard(_ thread: GitHubThread) -> some View {
        let bot = bots.bots.first { $0.id == thread.botID }?.name ?? thread.botID
        let context = [thread.title, "@" + thread.author, thread.error].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        let busy = bots.publishing.contains(thread.runID)
        return card("arrowshape.turn.up.left", "\(bot) → \(thread.reference)", context, thread.body ?? "", markdown: true) {
            if thread.reply == .uncertain {
                Text("发布结果未知，请先到 GitHub 核对").font(.caption).foregroundStyle(PelorusTheme.amber)
            }
            Link("在 GitHub 打开", destination: URL(string: "https://github.com/\(thread.repo)/issues/\(thread.number)")!)
                .tint(PelorusTheme.accentText)
            Button("忽略") { bots.dismissGitHubReply(thread) }.disabled(busy)
            Button(thread.reply == .uncertain ? "已核对，再次发布" : "发布到 GitHub") {
                bots.publishGitHubReply(thread, checked: thread.reply == .uncertain)
            }.buttonStyle(.pelorusPrimary).disabled(busy)
        }
    }

    private func chatReplyCard(_ thread: ChatThread) -> some View {
        let bot = bots.bots.first { $0.id == thread.botID }?.name ?? thread.botID
        let channel = bots.chatTriggers.first { $0.platform == thread.platform && $0.channel == thread.channel }?.name ?? thread.channel
        let author = thread.authorName.isEmpty && thread.platform != .feishu ? thread.author : thread.authorName
        let context = [thread.platform.name, author, thread.excerpt, thread.error].compactMap { $0 }.filter { !$0.isEmpty }
            .joined(separator: " · ")
        let busy = bots.publishing.contains(thread.runID)
        return card("bubble.left.and.bubble.right", "\(bot) → \(thread.platform == .feishu ? "" : "#")\(channel)", context, thread.body ?? "") {
            if thread.reply == .uncertain {
                Text("发布结果未知，请先到频道里核对").font(.caption).foregroundStyle(PelorusTheme.amber)
            }
            if let link = thread.link {
                Link("在 \(thread.platform.name) 打开", destination: link)
                    .tint(PelorusTheme.accentText)
            }
            Button("忽略") { bots.dismissChatReply(thread) }.disabled(busy)
            Button(thread.reply == .uncertain ? "已核对，再次发布" : "回复到讨论串") {
                bots.publishChatReply(thread, checked: thread.reply == .uncertain)
            }.buttonStyle(.pelorusPrimary).disabled(busy)
        }
    }

    private func card<Actions: View>(_ icon: String, _ title: String, _ context: String, _ summary: String,
                                     markdown: Bool = false,
                                     @ViewBuilder actions: () -> Actions) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label { Text(verbatim: title) } icon: { Image(systemName: icon) }.font(.headline)
            if !context.isEmpty { Text(verbatim: context).font(.caption).foregroundStyle(.secondary) }
            Group {
                if markdown, let rich = try? AttributedString(markdown: summary,
                    options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
                    Text(rich)
                } else {
                    Text(verbatim: summary)
                }
            }
            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            HStack { Spacer(); actions() }
        }
        .padding(16).pelorusCard(elevated: true, cornerRadius: 10)
    }
}
