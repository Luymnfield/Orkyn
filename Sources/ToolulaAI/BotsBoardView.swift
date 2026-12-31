import SwiftUI
import ToolulaCore

/// Every Bot, what waits for the user, where work comes from and what was finished.
struct BotsBoardView: FormPage {
    @ObservedObject var workbench: WorkbenchState
    @ObservedObject var bots = BotOrchestrator.shared
    @ObservedObject var models = ModelManager.shared
    @ObservedObject var daemon = DaemonBridge.shared
    @EnvironmentObject var chat: ChatStore
    @EnvironmentObject var app: AppState

    @Environment(\.openWindow) private var openWindow
    @State private var showCreateSheet = false
    @State private var showPod = false
    @State private var podStart: PodSpecies?
    @State private var editingBot: BotRecord?
    @State private var teamBot: BotRecord?
    @State private var journalBot: BotRecord?
    @AppStorage("bots.organization.v1") private var organizationData = Data()
    @State private var grouping: BotRecord?
    @State private var folderName = ""
    @State private var selectedFolder: String?
    @State private var search = ""
    private var organization: BotOrganization {
        get { (try? JSONDecoder().decode(BotOrganization.self, from: organizationData)) ?? BotOrganization() }
        nonmutating set { if let data = try? JSONEncoder().encode(newValue) { organizationData = data } }
    }
    @State private var removal: BotRecord?
    @State private var showGitHub = false
    @State private var showChat = false
    /// The GitHub page asked for a first Bot.
    @State private var wantsBot = false
    @State private var quotaBot: BotRecord?
    @State private var albumBot: BotRecord?
    @State private var allResults = false
    @State private var advanced = SelfTest.isActive && CommandLine.arguments.contains("--bots-advanced")

    var body: some View {
        ScrollViewReader { reader in
            ScrollView {
                VStack(alignment: .leading, spacing: 30) {
                    header
                    if let problem = daemon.lastError ?? bots.lastError, !problem.isEmpty { trouble(problem) }
                    if !asking.isEmpty || !daemon.chatKnocks.isEmpty || bots.unpublishedReplies > 0 { waiting }
                    if bots.bots.isEmpty { empty } else { roster }
                    if !working.isEmpty { section("正在做") { list(working) } }
                    sources
                    if !finished.isEmpty { results }
                    service
                }
                .padding(.horizontal, 32).padding(.top, 20).padding(.bottom, 40)
                .frame(maxWidth: 1000).frame(maxWidth: .infinity)
            }
            .task(id: bots.focusedRunID) {
                guard let id = bots.focusedRunID else { return }
                await Task.yield()
                guard !Task.isCancelled else { return }
                reader.scrollTo(id, anchor: .center)
            }
        }
        .background(PelorusTheme.canvas)
        .tint(PelorusTheme.accent)
        .sheet(isPresented: $showPod) {
            PodPickerSheet(bots: bots, projects: workbench.projects, preferredProject: currentProject, initial: podStart) {
                showCreateSheet = true
            }
        }
        .sheet(isPresented: $showCreateSheet) {
            BotEditor(existing: nil, projects: workbench.projects, project: workbench.selectedWorktree?.projectId, model: models.chatModel)
        }
        .sheet(item: $grouping) { bot in
            VStack(alignment: .leading, spacing: 14) {
                Text(verbatim: bot.name).font(.headline)
                HStack {
                    TextField("分组名称，留空移出分组", text: $folderName)
                    if !folderNames.isEmpty {
                        Menu("已有分组") {
                            ForEach(folderNames, id: \.self) { name in
                                Button { folderName = name } label: { Text(verbatim: name) }
                            }
                        }.fixedSize()
                    }
                }
                HStack {
                    Spacer()
                    Button("取消") { grouping = nil }.keyboardShortcut(.cancelAction)
                    Button("保存") {
                        organization.move(bot.id, to: folderName)
                        selectedFolder = nil
                        grouping = nil
                    }.keyboardShortcut(.defaultAction).disabled(folderName.count > 48)
                }
            }.padding(24).frame(width: 380)
        }
        .sheet(item: $editingBot) { bot in
            BotEditor(existing: bot, projects: workbench.projects, project: nil, model: models.chatModel)
        }
        .sheet(item: $teamBot) { bot in
            BotDelegationSheet(bot: bot, bots: bots)
        }
        .sheet(isPresented: $showGitHub, onDismiss: { if wantsBot { wantsBot = false; podStart = nil; showPod = true } }) {
            GitHubTriggersSheet(bots: bots, gateway: daemon.descriptor?.baseURLString) { wantsBot = true; showGitHub = false }
        }
        .sheet(isPresented: $showChat) {
            ChatTriggersSheet(bots: bots, platform: CommandLine.arguments.contains("--discord") ? .discord
                              : CommandLine.arguments.contains("--linear") ? .linear : ChatTriggersSheet.usual(bots))
        }
        .sheet(item: $quotaBot) { bot in QuotaKeeperSheet(bot: bot, bots: bots) }
        .sheet(item: $albumBot) { bot in AlbumSheet(bot: bot, bots: bots) }
        .sheet(item: $journalBot) { bot in
            BotMemorySheet(bot: bot) {
                journalBot = nil
            }
        }
        .confirmationDialog(Text("删除 \(removal?.name ?? "")？"), isPresented: Binding { removal != nil } set: { if !$0 { removal = nil } },
                            titleVisibility: .visible, presenting: removal) { bot in
            Button("删除 Bot", role: .destructive) { bots.deleteBot(bot); organization.forget(bot.id); selectedFolder = nil }
        } message: { _ in Text("它的设置和记忆会一起删除。只想让它休息，关掉开关就行。") }
        #if TOOLULA_SELFTEST
        .onAppear {
            if SelfTest.isActive, CommandLine.arguments.contains("--bot-memory-test"),
               let demo = bots.bots.first(where: { $0.name == "PhotoShelf Scout" }) {
                journalBot = demo
            }
            if SelfTest.isActive, CommandLine.arguments.contains("--github-trigger-test") {
                showGitHub = true
            }
            if SelfTest.isActive, CommandLine.arguments.contains("--chat-trigger-test") {
                showChat = true
            }
            if SelfTest.isActive, CommandLine.arguments.contains("--pod-picker") {
                podStart = PodMember.roster.first { CommandLine.arguments.contains("--pod-\($0.id)") }?.species
                showPod = true
            }
            if SelfTest.isActive, CommandLine.arguments.contains("--pod-hired"), bots.bots.isEmpty,
               let project = workbench.projects.first {
                for member in PodMember.roster where member.local {
                    let bot = bots.hireLocal(member)
                    if member.species == .manta, let folder = SelfTest.albumFolder() {
                        bots.savePodSettings(AlbumSettings(folder: folder.path), for: bot)
                    }
                }
                for member in PodMember.roster where member.ready && !member.local {
                    var bot = bots.createBot(name: member.nameText, role: member.role, preamble: member.preamble,
                                             project: project, runner: .codex, scheduleKind: member.schedule,
                                             cronExpression: member.cron, workspaceMode: member.workspace)
                    bot.species = member.species
                    _ = bots.saveBot(bot)
                }
            }
            if SelfTest.isActive, CommandLine.arguments.contains("--pod-quota") {
                quotaBot = bots.bots.first { $0.species == .octopus }
            }
            if SelfTest.isActive, CommandLine.arguments.contains("--pod-album") {
                albumBot = bots.bots.first { $0.species == .manta }
            }
            if SelfTest.isActive, CommandLine.arguments.contains("--bot-delegation-test") {
                teamBot = bots.bots.first { $0.name == "PhotoShelf" }
            }
        }
        #endif
        .task {
            while !Task.isCancelled {
                bots.refreshBackground()
                bots.syncActiveRuns(chat: chat)
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    // MARK: What there is

    /// Runs that cannot go on without the user.
    private var asking: [BotRunRecord] {
        bots.runs.filter { $0.status == .needsUser || ($0.status == .queued && !bots.backgroundIDs.contains($0.id)) }
    }
    private var working: [BotRunRecord] {
        bots.runs.filter { $0.status == .running || ($0.status == .queued && bots.backgroundIDs.contains($0.id)) }
    }
    private var finished: [BotRunRecord] { bots.runs.filter { [.completed, .failed, .cancelled].contains($0.status) } }

    private func section<Content: View>(_ name: LocalizedStringKey, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(name).font(TypeScale.section).accessibilityAddTraits(.isHeader)
            content()
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 5) {
                Text("你的 Bot").font(TypeScale.display).foregroundStyle(PelorusTheme.ink).accessibilityAddTraits(.isHeader)
                summary.font(.callout).foregroundStyle(PelorusTheme.subtle).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            if workbench.selectedWorktree != nil {
                Button("返回工作区") { workbench.showBotsBoard = false }.buttonStyle(.plain).font(.callout).foregroundStyle(PelorusTheme.subtle)
            }
            if !bots.bots.isEmpty {
                let add = Button { podStart = nil; showPod = true } label: { Label("新建 Bot", systemImage: "plus") }
                // One coloured button at a time: first what waits, then a new Bot.
                if asking.isEmpty { add.buttonStyle(.pelorusPrimary) } else { add.buttonStyle(.studioSoft) }
            }
        }
    }

    private var summary: Text {
        if bots.bots.isEmpty { return Text("每个 Bot 负责一件事，做完先交给你看。") }
        var parts: [Text] = []
        let busy = working.filter { $0.status == .running }.count
        if !asking.isEmpty { parts.append(Text("\(asking.count) 件事在等你").foregroundStyle(PelorusTheme.amber)) }
        if busy > 0 { parts.append(Text("\(busy) 个正在干活").foregroundStyle(PelorusTheme.live)) }
        if parts.isEmpty { parts.append(Text("现在没有事要你处理")) }
        parts.append(Text("\(bots.activeBotCount) 个 Bot 已启用"))
        return parts.dropFirst().reduce(parts[0]) { $0 + Text(verbatim: "  ·  ") + $1 }
    }

    private func trouble(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(PelorusTheme.amber).accessibilityHidden(true)
            Text(verbatim: text).font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button("知道了") { daemon.lastError = nil; bots.lastError = nil }.buttonStyle(.studioSoft).controlSize(.small)
        }.padding(14).pelorusCard()
    }

    // MARK: Waiting for the user

    private var waiting: some View {
        section("等你决定") {
            VStack(spacing: 10) {
                ForEach(asking) { ask($0) }
                if !daemon.chatKnocks.isEmpty {
                    notice("hand.wave", Text("\(daemon.chatKnocks.count) 条聊天消息在找 Orkyn"), Text("看看是谁，再决定要不要接。")) { showChat = true }
                }
                if bots.unpublishedReplies > 0 {
                    notice("arrowshape.turn.up.left", Text("\(bots.unpublishedReplies) 条回复写好了"), Text("你看过之后才会发出去。")) { app.showRequests = true }
                }
            }
        }
    }

    private func notice(_ icon: String, _ title: Text, _ detail: Text, _ action: @escaping () -> Void) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon).font(.system(size: 15, weight: .medium)).foregroundStyle(PelorusTheme.amber)
                .frame(width: 36, height: 36).background(PelorusTheme.amber.opacity(0.12), in: RoundedRectangle(cornerRadius: 10)).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) { title.fontWeight(.medium); detail.font(.callout).foregroundStyle(PelorusTheme.subtle) }
            Spacer(minLength: 12)
            Button("查看", action: action).buttonStyle(.studioSoft)
        }.padding(16).pelorusCard()
    }

    private func ask(_ run: BotRunRecord) -> some View {
        let bot = bots.bots.first { $0.id == run.botId }
        let link = bots.delegations.first { $0.id == run.id }
        let ready = bot?.enabled == true, background = bot?.inBackground == true
        return HStack(alignment: .top, spacing: 14) {
            BotFace(bot: bot)
            VStack(alignment: .leading, spacing: 5) {
                Text(run.status == .needsUser ? "\(bot?.name ?? "Bot") 停下来问你" : "\(bot?.name ?? "Bot") 想开始干活").fontWeight(.semibold)
                (Text(verbatim: PlainTime.reason(run.triggerReason) + " · ") + Text(run.startedAt, format: .relative(presentation: .named)))
                    .font(.caption).foregroundStyle(PelorusTheme.subtle)
                if let link { Text("\(link.source) 交来的").font(.caption).foregroundStyle(PelorusTheme.accentText) }
                RunText(text: run.summary, lines: 4)
                if !ready { Text("它正在休息，打开开关后才能开始。").font(.caption).foregroundStyle(PelorusTheme.amber) }
            }
            Spacer(minLength: 12)
            HStack(spacing: 8) {
                if run.status == .needsUser {
                    if run.worktreeId != nil { Button("打开工作区") { open(run) }.buttonStyle(.studioSoft) }
                    Button("去处理") { app.showRequests = true }.buttonStyle(.pelorusPrimary)
                } else {
                    if background, link == nil {
                        Menu {
                            Button("开始，并看着它做") { bots.startQueuedRun(run, chat: chat) }.disabled(!ready)
                        } label: { Image(systemName: "ellipsis.circle").accessibilityLabel(Text("更多")) }
                            .menuStyle(.borderlessButton).menuIndicator(.hidden).tint(PelorusTheme.ink).fixedSize()
                    }
                    Button("不做") { bots.rejectQueuedRun(run) }.buttonStyle(.studioSoft)
                    if background || link == nil {
                        Button("开始") { if background { bots.approveBackground(run) } else { bots.startQueuedRun(run, chat: chat) } }
                            .buttonStyle(.pelorusPrimary).disabled(!ready)
                    }
                }
            }
        }
        .padding(16).pelorusCard().modifier(Focused(on: run.id == bots.focusedRunID, id: run.id))
    }

    private func open(_ run: BotRunRecord) {
        guard let id = run.worktreeId else { return }
        workbench.selectedWorktreeId = id
        workbench.showBotsBoard = false
    }

    // MARK: The Bots

    private var folderNames: [String] {
        let layout = organization
        return Set(bots.bots.compactMap { layout.folders[$0.id] }).sorted()
    }

    @ViewBuilder private var roster: some View {
        let layout = organization
        let folders = folderNames
        let visible = layout.ordered(bots.bots, in: selectedFolder, matching: search)
        if bots.bots.count > 3 || !folders.isEmpty || !search.isEmpty || selectedFolder != nil {
            HStack {
                TextField("搜索 Bot 或分组", text: $search).textFieldStyle(.roundedBorder)
                Picker("分组", selection: $selectedFolder) {
                    Text("全部分组").tag(String?.none)
                    Text("未分组").tag(Optional(""))
                    ForEach(folders, id: \.self) { Text(verbatim: $0).tag(Optional($0)) }
                }.labelsHidden().frame(maxWidth: 180)
            }
        }
        if visible.isEmpty { Text("没有匹配的 Bot").foregroundStyle(PelorusTheme.subtle) }
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 340), spacing: 14, alignment: .top)], spacing: 14) {
            ForEach(visible) { bot in
                let run = working.first { $0.botId == bot.id && $0.status == .running } ?? working.first { $0.botId == bot.id }
                BotCard(bot: bot, run: run, requestCount: asking.filter { $0.botId == bot.id }.count,
                        pinned: layout.pins.contains(bot.id), folder: layout.folders[bot.id], queue: run.flatMap(queueNote),
                        project: workbench.projects.first { $0.id == bot.projectId }?.name, localNote: localNote(bot)) { action in
                    switch action {
                    case .pin: organization.togglePin(bot.id)
                    case .folder: folderName = layout.folders[bot.id] ?? ""; grouping = bot
                    case .start: if bot.inBackground { bots.runInBackground(bot) } else { _ = bots.triggerBot(bot, reason: "manual", chat: chat) }
                    case .watch: _ = bots.triggerBot(bot, reason: "manual", chat: chat)
                    case .check: _ = bots.triggerBot(bot, reason: "heartbeat", chat: chat)
                    case .toggle: bots.toggleEnabled(bot)
                    case .edit: editingBot = bot
                    case .team: teamBot = bot
                    case .memory: journalBot = bot
                    case .tool: if bot.species == .octopus { quotaBot = bot } else { albumBot = bot }
                    case .delete: removal = bot
                    }
                }
            }
        }
    }

    /// Why a run in the background has not begun.
    private func queueNote(_ run: BotRunRecord) -> LocalizedStringKey? {
        guard run.status == .queued else { return nil }
        if let hold = bots.quotaHolds[run.id] { return "等额度 · \(hold.label) \("\(Int(hold.used.rounded()))%")" }
        if bots.waitingCreditIDs.contains(run.id) { return "等待 Claude 余额恢复" }
        return bots.queuePlaces[run.id].map(QueuePlace.title) ?? "排队中"
    }

    /// The one-line status a local member shows instead of runner and project.
    private func localNote(_ bot: BotRecord) -> String? {
        switch bot.species {
        case .octopus:
            guard bot.enabled else { return String(localized: "已暂停，任务不再等待") }
            let held = bots.quotaHolds.count
            if held > 0 { return String(localized: "\(String(held)) 个定时任务在等额度") }
            let policy = bots.podSettings(QuotaPolicy.self, for: bot) ?? .standard
            let limits = String(localized: "上限 5 小时 \("\(Int(policy.sessionLimit))%") · 每周 \("\(Int(policy.weeklyLimit))%")")
            return limits
        case .manta:
            let folder = bots.podSettings(AlbumSettings.self, for: bot)?.folder ?? ""
            return folder.isEmpty ? String(localized: "还没有选择文件夹") : (folder as NSString).abbreviatingWithTildeInPath
        default: return nil
        }
    }

    // MARK: Runs

    private func list(_ runs: [BotRunRecord]) -> some View {
        VStack(spacing: 0) {
            ForEach(runs) { run in
                if run.id != runs.first?.id { FineRule().padding(.leading, 16) }
                row(run)
            }
        }.pelorusCard()
    }

    private func row(_ run: BotRunRecord) -> some View {
        let bot = bots.bots.first { $0.id == run.botId }
        let link = bots.delegations.first { $0.id == run.id }
        return BotRunRow(name: bot?.name ?? "Bot", source: link?.source, run: run, queue: queueNote(run)) {
            if link != nil || bots.delegations.contains(where: { $0.parent == run.id }) {
                Button("查看分工") {
                    let source = link?.sourceID ?? run.botId
                    teamBot = bots.bots.first { $0.id == source }
                }
            }
            if bots.backgroundIDs.contains(run.id) {
                if run.finishedAt == nil { Button("停止", role: .destructive) { bots.cancelBackground(run) } }
                else if run.status != .completed, link?.superseded != true { Button("重试") { bots.retryBackground(run) }.disabled(bot?.enabled != true) }
            }
            if run.worktreeId != nil {
                Button("打开工作区") { open(run) }
                if run.changedFileCount > 0, run.status == .completed {
                    Button("采用改动") { _ = bots.adoptRun(run, removeAfterMerge: true, chat: chat) }
                        .foregroundStyle(PelorusTheme.accentText).help(Text("把它的改动合并到原来的工作区"))
                }
            }
        }
        .modifier(Focused(on: run.id == bots.focusedRunID, id: run.id))
    }

    private var results: some View {
        let short = finished.prefix(5).map(\.id)
        return section("最近做完的") {
            list(finished.filter { allResults || short.contains($0.id) || $0.id == bots.focusedRunID })
            if finished.count > short.count {
                Button(allResults ? "收起" : "显示全部") { allResults.toggle() }.buttonStyle(.plain).font(.callout).foregroundStyle(PelorusTheme.accentText)
            }
        }
    }

    // MARK: Where work comes from

    private var sources: some View {
        section("从别处接活") {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 280), spacing: 14, alignment: .top)], spacing: 14) {
                let live = ChatPlatform.allCases.filter { bots.chatConnected($0) }
                let broken = live.filter { ServiceState($0, bots: bots, daemon: daemon).problem }
                SourceTile(icon: "bubble.left.and.bubble.right", name: "聊天派活",
                           detail: !broken.isEmpty ? Text("\(names(broken)) 的连接出了问题") : live.isEmpty ? Text("在飞书、Slack 或 Discord 里说一句，Bot 就去做。") : Text("已连接 \(names(live))"),
                           live: !live.isEmpty && broken.isEmpty, problem: !broken.isEmpty) { showChat = true }
                SourceTile(icon: "arrow.triangle.branch", name: "GitHub 派活",
                           detail: bots.githubTriggers.isEmpty ? Text("在 Issue 或 PR 下留言，Bot 就去做。") : Text(verbatim: bots.githubTriggers.map(\.repo).formatted(.list(type: .and, width: .narrow)))) { showGitHub = true }
                SourceTile(icon: "puzzlepiece.extension", name: "插件市场", detail: Text("给 Bot 添加现成的本领。")) { openWindow(id: "market") }
            }
        }
    }

    private func names(_ platforms: [ChatPlatform]) -> String { platforms.map(\.name).formatted(.list(type: .and, width: .narrow)) }

    // MARK: Advanced

    /// The local service other programs can talk to. Nobody needs this for everyday work.
    private var service: some View {
        SettingsPanel {
            fold("高级", "slider.horizontal.3", $advanced)
            if advanced {
                row("后台服务") {
                    StatusDot(color: daemon.isRunning ? PelorusTheme.live : PelorusTheme.tertiary)
                    Text(daemon.isRunning ? "正在运行" : "没有运行").foregroundStyle(PelorusTheme.subtle)
                    if daemon.isRunning { Button("停止") { daemon.stop() }.buttonStyle(.studioSoft).controlSize(.small) }
                    else { Button("启动") { daemon.startIfNeeded() }.buttonStyle(.studioSoft).controlSize(.small) }
                }
                hint("聊天和 GitHub 的请求由它接收。停止后，新请求不会进来。")
                if let address = daemon.descriptor?.baseURLString {
                    FineRule()
                    row("服务地址") {
                        Text(verbatim: address).font(.callout.monospaced()).textSelection(.enabled).foregroundStyle(PelorusTheme.subtle)
                        Button("复制") { daemon.copyEndpointURL(); ToastCenter.shared.show("已复制", icon: "doc.on.doc.fill") }.buttonStyle(.studioSoft).controlSize(.small)
                    }
                    hint("你自己的程序可以把请求发到 /v1/webhooks/webhook，并从 /v1/events 读取进展。只有这台 Mac 能访问。")
                    FineRule()
                    row("试一次") {
                        Button("发送测试请求") {
                            let binding = bots.selectedBot?.connectors.first { $0.enabled && !$0.isOutbound }
                            daemon.sendTestConnectorEvent(kind: binding?.kind ?? .webhook, target: binding?.target ?? "", summary: "Test trigger from Bots board")
                        }.buttonStyle(.studioSoft).controlSize(.small)
                    }
                }
                if !daemon.recentEvents.isEmpty {
                    FineRule()
                    Text("最近收到的请求").font(.callout).foregroundStyle(PelorusTheme.subtle)
                    ForEach(daemon.recentEvents.prefix(5)) { event in
                        HStack(spacing: 10) {
                            Text(verbatim: PlainTime.service(event.kind.rawValue)).fontWeight(.medium)
                            Text(verbatim: event.summary.isEmpty ? event.eventName : event.summary).foregroundStyle(PelorusTheme.subtle).lineLimit(1).help(Text(verbatim: event.eventName))
                            Spacer()
                            Text(event.matchedBotIds.isEmpty ? "没有 Bot 负责" : "交给了 \(event.matchedBotIds.count) 个 Bot")
                                .foregroundStyle(event.matchedBotIds.isEmpty ? PelorusTheme.tertiary : PelorusTheme.live)
                        }.font(.callout)
                    }
                }
            }
        }
    }

    // MARK: First Bot

    private var currentProject: ProjectRecord? {
        workbench.selectedWorktree.flatMap { wt in workbench.projects.first { $0.id == wt.projectId } } ?? workbench.projects.first
    }

    private var empty: some View {
        section("先请一位来帮忙") {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 300), spacing: 14)], spacing: 14) {
                ForEach(PodMember.roster) { member in
                    Button { podStart = member.species; showPod = true } label: { PodMemberCard(member: member) }
                        .buttonStyle(.plain).disabled(!member.ready)
                }
            }
            Button { showCreateSheet = true } label: { Label("都不合适？自己写一个", systemImage: "square.and.pencil") }
                .buttonStyle(.plain).foregroundStyle(PelorusTheme.accentText)
        }
    }
}
