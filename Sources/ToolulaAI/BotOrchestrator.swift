import Foundation
import SwiftUI
import ToolulaCore

/// Manages persistent Bots, Cron / Interval / Heartbeat scheduling,
/// worktree-isolated autonomous runs (`new-per-run`), persistent memory journals,
/// and universal Needs-You / Result mailbox reporting.
@MainActor
final class BotOrchestrator: ObservableObject {
    static let shared = BotOrchestrator()

    @Published var bots: [BotRecord] = []
    @Published var runs: [BotRunRecord] = []
    @Published private(set) var delegations: [BotDelegation] = []

    func teamIDs(_ id: String) throws -> Set<String> {
        try db?.teamIDs(source: id) ?? []
    }

    func setTeammate(_ id: String, target: String, allowed: Bool) throws {
        try db?.setTeammate(source: id, target: target, allowed: allowed)
    }

    /// Unpublished replies to GitHub threads: drafts, failures and attempts with an unknown result.
    @Published private(set) var githubReplies: [GitHubThread] = []
    @Published private(set) var githubTriggers: [GitHubTrigger] = []
    @Published private(set) var publishing: Set<String> = []

    func saveGitHubTrigger(repo: String, allowed: [String], command: String, autoReply: Bool, rotate: Bool = false) throws -> String? {
        defer { reload() }
        return try db?.saveGitHubTrigger(repo: repo, allowed: allowed, command: command, autoReply: autoReply, rotate: rotate)
    }

    func removeGitHubTrigger(_ repo: String) {
        defer { reload() }
        do { try db?.removeGitHubTrigger(repo: repo); GitHubMonitor.shared.stop(repo.lowercased()); lastError = nil } catch { lastError = error.localizedDescription }
    }

    func githubSecret(_ repo: String) -> String? {
        do { return try db?.githubSecret(repo: repo) } catch { lastError = error.localizedDescription; return nil }
    }

    /// Lets a Bot take the work from a repository.
    func assign(_ bot: BotRecord, repository: String) {
        guard var bot = bots.first(where: { $0.id == bot.id }) else { return }
        bot.connectors.append(BotConnectorBinding(kind: .github, target: repository))
        _ = saveBot(bot)
    }

    /// GitHub repositories named by enabled CLI Bots, for suggesting new triggers.
    var boundRepositories: [String: [BotRecord]] {
        var result: [String: [BotRecord]] = [:]
        for bot in bots where bot.enabled && bot.projectId != nil && bot.runner.executableName != nil {
            for c in bot.connectors where c.enabled && c.kind == .github && !c.isOutbound {
                let repo = c.target.trimmingCharacters(in: .whitespacesAndNewlines)
                if !repo.isEmpty { result[repo.lowercased(), default: []].append(bot) }
            }
        }
        return result
    }

    func publishGitHubReply(_ thread: GitHubThread, checked: Bool = false) {
        guard let db, publishing.insert(thread.runID).inserted else { return }
        Task.detached {
            let outcome = Result { try db.postGitHubReply(run: thread.runID, checked: checked) }
            await MainActor.run {
                self.publishing.remove(thread.runID)
                switch outcome {
                case .success(let row):
                    self.lastError = row.reply == .posted ? nil : row.error
                    if row.reply == .posted { ToastCenter.shared.show("已发布到 GitHub", icon: "arrowshape.turn.up.left.fill") }
                case .failure(let error): self.lastError = error.localizedDescription
                }
                self.reload()
            }
        }
    }

    func dismissGitHubReply(_ thread: GitHubThread) {
        defer { reload() }
        do { try db?.dismissGitHubReply(run: thread.runID); lastError = nil } catch { lastError = error.localizedDescription }
    }

    /// Unpublished replies to Slack and Discord threads.
    @Published private(set) var chatReplies: [ChatThread] = []
    @Published private(set) var chatTriggers: [ChatTrigger] = []
    private let chatCredentials = ChatCredentials()

    var unpublishedReplies: Int { githubReplies.count + chatReplies.count }

    func chatConnected(_ platform: ChatPlatform) -> Bool { chatCredentials.connected(platform) }

    func connectChat(_ platform: ChatPlatform, botToken: String, appToken: String?) throws {
        try chatCredentials.connect(platform, botToken: botToken, appToken: appToken)
        DaemonBridge.shared.refreshChat()
        objectWillChange.send()
    }

    func connectFeishu(_ keys: FeishuKeys) throws {
        try chatCredentials.setFeishu(keys)
        DaemonBridge.shared.refreshChat()
        objectWillChange.send()
    }

    /// Lets a person in, together with the message they are waiting on.
    func welcome(_ knock: ChatKnock, bot: String?, label: String) throws {
        defer { reload(); DaemonBridge.shared.refreshChat() }
        try db?.welcome(knock, bot: bot, label: label)
        DaemonBridge.shared.dismiss(knock)
        ToastCenter.shared.show("已允许，请到“待处理”确认这件事")
    }

    func openChat(_ platform: ChatPlatform, channel: String, label: String, people: [String], bot: String?) throws {
        defer { reload(); DaemonBridge.shared.refreshChat() }
        try db?.openChat(platform: platform, channel: channel, label: label, people: people, bot: bot)
    }

    /// Its address comes from the saved token, so it is read once the page needs it.
    @Published private(set) var discordInvite: URL?
    func loadInvite() async {
        let credentials = chatCredentials
        discordInvite = await KeychainItems.load { credentials.discordInvite() }
    }

    /// Names of people, as far as their messages told them.
    var chatNames: [String: String] {
        let known = (try? db?.chatThreads()) ?? []
        return Dictionary(known.filter { !$0.authorName.isEmpty }.map { ($0.author, $0.authorName) }) { first, _ in first }
    }

    func disconnectChat(_ platform: ChatPlatform) {
        DaemonBridge.shared.dismiss(platform)
        do { try chatCredentials.disconnect(platform); lastError = nil } catch { lastError = error.localizedDescription }
        DaemonBridge.shared.refreshChat()
        objectWillChange.send()
    }

    func saveChatTrigger(platform: ChatPlatform, channel: String, label: String, allowed: [String],
                         command: String, autoReply: Bool) throws {
        defer { reload(); DaemonBridge.shared.refreshChat() }
        try db?.saveChatTrigger(platform: platform, channel: channel, label: label, allowed: allowed,
                                command: command, autoReply: autoReply)
    }

    func removeChatTrigger(_ trigger: ChatTrigger) {
        defer { reload(); DaemonBridge.shared.refreshChat() }
        do { try db?.removeChatTrigger(platform: trigger.platform, channel: trigger.channel); lastError = nil }
        catch { lastError = error.localizedDescription }
    }

    /// Bots bound to a channel ID through an enabled Slack or Discord connector.
    func boundBots(_ platform: ChatPlatform, channel: String) -> [BotRecord] {
        bots.filter { bot in
            bot.enabled && bot.projectId != nil && bot.runner.executableName != nil && bot.connectors.contains {
                $0.enabled && $0.kind == platform.connector && !$0.isOutbound &&
                $0.target.trimmingCharacters(in: .whitespacesAndNewlines) == channel
            }
        }
    }

    /// Channel IDs named by enabled CLI Bots without a trigger yet.
    func suggestedChannels(_ platform: ChatPlatform) -> [String] {
        let taken = Set(chatTriggers.filter { $0.platform == platform }.map(\.channel))
        let named = bots.filter { $0.enabled && $0.runner.executableName != nil }.flatMap(\.connectors)
            .filter { $0.enabled && $0.kind == platform.connector && !$0.isOutbound }
            .map { $0.target.trimmingCharacters(in: .whitespacesAndNewlines) }
        return Array(Set(named).subtracting(taken)).filter { !$0.isEmpty }.sorted()
    }

    func publishChatReply(_ thread: ChatThread, checked: Bool = false) {
        guard let db, publishing.insert(thread.runID).inserted else { return }
        let poster = ChatHTTPPoster.automatic(layout: CoreBridge.shared.layout) ?? ChatHTTPPoster()
        Task.detached {
            let outcome = Result { try db.postChatReply(run: thread.runID, checked: checked, poster: poster) }
            await MainActor.run {
                self.publishing.remove(thread.runID)
                switch outcome {
                case .success(let row):
                    self.lastError = row.reply == .posted ? nil : row.error
                    if row.reply == .posted {
                        ToastCenter.shared.show("已发布到 \(thread.platform.name)",
                                                icon: "arrowshape.turn.up.left.fill")
                    }
                case .failure(let error): self.lastError = error.localizedDescription
                }
                self.reload()
            }
        }
    }

    func dismissChatReply(_ thread: ChatThread) {
        defer { reload() }
        do { try db?.dismissChatReply(run: thread.runID); lastError = nil } catch { lastError = error.localizedDescription }
    }

    @Published var focusedRunID: String?
    @Published private(set) var waitingCreditIDs: Set<String> = []
    @Published private(set) var queuePlaces: [String: Int] = [:]
    /// Scheduled runs the octopus is holding, by run ID.
    @Published private(set) var quotaHolds: [String: QuotaHold] = [:]
    @Published var selectedBotId: String?
    @Published var lastError: String?
    @Published private(set) var backgroundIDs: Set<String> = []

    func memory(for bot: BotRecord) -> BotMemory {
        BotMemory(bot: bot, layout: workspaces?.layout ?? .default)
    }

    private var runtime: BotRuntime? {
        db.map { BotRuntime(store: $0, layout: workspaces?.layout ?? .default) }
    }

    private func dispatchBackground(_ action: (BotRuntime) throws -> Void) {
        guard let runtime else { return }
        defer { reload() }
        do {
            try action(runtime)
            try BotRuntime.launchWorker()
            lastError = nil
        } catch { lastError = error.localizedDescription }
    }

    func runInBackground(_ bot: BotRecord) {
        MemoryStore.shared.offerSharing()
        dispatchBackground { _ = try $0.enqueue(bot: bot.id) }
    }

    func assign(_ prompt: String, to bot: BotRecord, chat: ChatStore, accepted: (String) -> Void = { _ in }) -> String? {
        guard let current = try? db?.getBot(selector: bot.id), current.acceptsAssignment(for: bot) else {
            return String(localized: "Bot 设置已改变，请重新创建任务。")
        }
        if !current.inBackground {
            guard let run = triggerBot(current, promptOverride: prompt, chat: chat) else {
                return lastError ?? String(localized: "执行失败")
            }
            accepted(run.id)
            return run.status == .failed ? run.summary : nil
        }
        guard let runtime else { return String(localized: "保存失败") }
        MemoryStore.shared.offerSharing()
        do { accepted(try runtime.enqueue(assignmentFor: current, prompt: prompt).id) }
        catch { return error.localizedDescription }
        // Once queued, a launch failure must not invite duplicate submissions. tick() retries the worker.
        do { try BotRuntime.launchWorker(); lastError = nil }
        catch { lastError = error.localizedDescription }
        reload()
        return nil
    }

    var pendingRequests: [BotRunRecord] {
        runs.filter { $0.status == .queued && !backgroundIDs.contains($0.id) }
    }

    func rejectQueuedRun(_ run: BotRunRecord) {
        defer { reload() }
        do { try runtime?.reject(run.id); lastError = nil }
        catch { lastError = error.localizedDescription }
    }

    func approveBackground(_ run: BotRunRecord) {
        dispatchBackground { try $0.approve(run.id) }
    }

    func retryBackground(_ run: BotRunRecord) {
        dispatchBackground { _ = try $0.retry(run.id) }
    }

    func cancelBackground(_ run: BotRunRecord) {
        do { try runtime?.cancel(run.id); reload() }
        catch { lastError = error.localizedDescription }
    }

    func refreshBackground() {
        let previous = runs
        reload()
        let changes = runs.filter { run in
            backgroundIDs.contains(run.id) && previous.first(where: { $0.id == run.id })?.status != run.status
        }
        guard !changes.isEmpty else { return }
        WorkbenchState.shared.reload(chat: chatStore)
        FleetOrchestrator.shared.reload()
        for run in changes where run.finishedAt != nil {
            DaemonBridge.shared.broadcastSSE(event: "bot.completed", data: [
                "botId": .string(run.botId), "runId": .string(run.id), "status": .string(run.status.rawValue)
            ])
        }
    }

    private var storeOverride: ToolulaDatabase?
    private var managerOverride: WorkspaceManager?
    weak var chatStore: ChatStore?
    private var schedulerTimer: Timer?
    private var bridgedApprovalIds: Set<UUID> = []

    private var db: ToolulaDatabase? { storeOverride ?? CoreBridge.shared.database }
    private var workspaces: WorkspaceManager? { managerOverride ?? CoreBridge.shared.workspaces }

    init(database: ToolulaDatabase? = nil, workspaceManager: WorkspaceManager? = nil, autoStart: Bool = true) {
        self.storeOverride = database
        self.managerOverride = workspaceManager
        reload()
        if autoStart {
            schedulerTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.tick(chat: self?.chatStore)
                }
            }
        }
    }

    var selectedBot: BotRecord? {
        if let selectedBotId, let found = bots.first(where: { $0.id == selectedBotId }) { return found }
        return bots.first
    }

    var activeBotCount: Int {
        bots.filter(\.enabled).count
    }

    var runningCount: Int {
        runs.filter { $0.status == .running || $0.status == .queued || $0.status == .needsUser }.count
    }

    func runs(for botId: String) -> [BotRunRecord] {
        runs.filter { $0.botId == botId }
    }

    func reload() {
        guard let db else { return }
        do {
            let records = try db.listBots()
            let recent = try db.activeAndRecentRuns()
            let links = try db.delegations()
            if links != delegations { delegations = links }
            let replies = try db.githubThreads(replies: [.draft, .failed, .uncertain])
            if replies != githubReplies { githubReplies = replies }
            let triggers = try db.githubTriggers()
            if triggers != githubTriggers { githubTriggers = triggers }
            let chats = try db.chatThreads(replies: [.draft, .failed, .uncertain])
            if chats != chatReplies { chatReplies = chats }
            let channels = try db.chatTriggers()
            if channels != chatTriggers { chatTriggers = channels }
            let ids = try runtime?.recentIDs() ?? []
            let waiting = Set(try db.db.query("""
                SELECT run_id FROM runtime_jobs j JOIN bot_runs b ON b.id=j.run_id
                WHERE j.waiting_credit=1 AND b.status='queued' AND j.cancel_requested=0
                """).compactMap { $0.string("run_id") })
            if waitingCreditIDs != waiting { waitingCreditIDs = waiting }
            let places = try runtime?.queuePlaces() ?? [:]
            if queuePlaces != places { queuePlaces = places }
            let holds = Dictionary(try db.quotaHolds().map { ($0.runId, $0) }, uniquingKeysWith: { a, _ in a })
            if holds != quotaHolds { quotaHolds = holds }
            if records != bots {
                let rested = records.filter { now in !now.enabled && bots.contains { $0.id == now.id && $0.enabled } }
                bots = records
                for bot in rested { Notifier.send(title: bot.name, body: String(localized: "定时任务连续失败，已暂停。看看原因再让它继续。")) }
            }
            if recent != runs { runs = recent }
            if ids != backgroundIDs { backgroundIDs = ids }
            if selectedBotId == nil || !bots.contains(where: { $0.id == selectedBotId }) {
                selectedBotId = bots.first?.id
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    // MARK: - Bot CRUD

    @discardableResult
    func saveBot(_ bot: BotRecord) -> BotRecord {
        var next = bot
        next.updatedAt = Date()
        if next.enabled {
            next.nextRunAt = Self.computeNextRun(for: next, from: Date())
        } else {
            next.nextRunAt = nil
        }
        // The owner did this, so `reload` has no pause to report.
        if let i = bots.firstIndex(where: { $0.id == next.id }) { bots[i].enabled = next.enabled }
        do {
            try db?.upsertBot(next)
            if !bots.contains(where: { $0.id == next.id }) { _ = try memory(for: next).context() }
        } catch { lastError = error.localizedDescription }
        reload()
        selectedBotId = next.id
        return next
    }

    func createBot(
        name: String,
        role: String,
        preamble: String,
        project: ProjectRecord?,
        worktree: WorktreeRecord? = nil,
        runner: AgentRunnerKind = .pelorusLocal,
        modelId: String = "",
        scheduleKind: BotScheduleKind = .manual,
        intervalMinutes: Int = 60,
        cronExpression: String = "0 9 * * 1-5",
        workspaceMode: BotWorkspaceMode = .isolatedChildWorktree,
        heartbeatSeconds: Int = 300,
        autoApprove: Bool = false
    ) -> BotRecord {
        let now = Date()
        var bot = BotRecord(
            name: name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "New Bot" : name,
            role: role.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Autonomous Agent" : role,
            preamble: preamble,
            projectId: project?.id ?? worktree?.projectId,
            worktreeId: worktree?.id,
            runner: runner,
            modelId: modelId.isEmpty ? ModelManager.shared.chatModel : modelId,
            scheduleKind: scheduleKind,
            intervalMinutes: intervalMinutes,
            cronExpression: cronExpression,
            workspaceMode: workspaceMode,
            heartbeatSeconds: heartbeatSeconds,
            autoApprove: autoApprove,
            enabled: true,
            createdAt: now,
            updatedAt: now
        )
        bot.nextRunAt = Self.computeNextRun(for: bot, from: now)
        do {
            try db?.upsertBot(bot)
            _ = try memory(for: bot).context()
        } catch { lastError = error.localizedDescription }
        reload()
        selectedBotId = bot.id
        return bot
    }

    // MARK: - Pod settings and logbook

    func podSettings<T: Decodable>(_ type: T.Type, for bot: BotRecord) -> T? {
        try? db?.podSettings(type, bot: bot.id)
    }

    func savePodSettings<T: Encodable>(_ value: T, for bot: BotRecord) {
        do { try db?.savePodSettings(value, bot: bot.id) } catch { lastError = error.localizedDescription }
    }

    func podLog(for bot: BotRecord, limit: Int = 50) -> [PodLogEntry] {
        (try? db?.podLog(bot: bot.id, limit: limit)) ?? []
    }

    func logPod(_ bot: BotRecord, _ text: String) {
        try? db?.appendPodLog(bot: bot.id, text)
    }

    /// Hires a local member: no project, no CLI, nothing scheduled by the runtime.
    @discardableResult
    func hireLocal(_ member: PodMember) -> BotRecord {
        var bot = createBot(name: member.nameText, role: member.role, preamble: "", project: nil, runner: .pelorusLocal)
        bot.species = member.species
        return saveBot(bot)
    }

    /// Failures that paused this Bot, or nil when it works, was paused by hand or has no schedule.
    func restingAfter(_ bot: BotRecord) -> Int? {
        guard !bot.enabled, bot.scheduleKind != .manual, let n = try? db?.scheduledFailures(bot: bot.id),
              n >= Positions.failuresBeforePause else { return nil }
        return n
    }

    func toggleEnabled(_ bot: BotRecord) {
        var updated = bot
        updated.enabled.toggle()
        _ = saveBot(updated)
    }

    func deleteBot(_ bot: BotRecord) {
        do { try db?.deleteBot(id: bot.id) }
        catch { lastError = error.localizedDescription; return }
        if selectedBotId == bot.id { selectedBotId = nil }
        reload()
    }

    // MARK: - Trigger & Isolated Worktree Execution

    func startQueuedRun(_ run: BotRunRecord, chat: ChatStore) {
        guard let db, run.status == .queued else { return }
        do {
            guard let bot = try db.getBot(selector: run.botId), bot.enabled else { reload(); return }
            triggerBot(bot, reason: run.triggerReason, promptOverride: run.summary, chat: chat, queuedRun: run)
        } catch {
            lastError = error.localizedDescription
        }
    }

    @discardableResult
    func triggerBot(
        _ bot: BotRecord,
        reason: String = "manual",
        promptOverride: String? = nil,
        chat: ChatStore? = nil,
        launchExecution: Bool = true,
        queuedRun: BotRunRecord? = nil
    ) -> BotRunRecord? {
        guard let db else { return nil }

        guard let current = try? db.getBot(selector: bot.id), current.id == bot.id,
              current.worktreeId == bot.worktreeId, current.projectId == bot.projectId else {
            lastError = String(localized: "Bot 绑定的工作区已改变，请重新创建任务。")
            reload()
            return nil
        }
        let bot = current

        // Validate the memory before claiming a request or creating its worktree.
        let effectivePrompt: String
        do {
            let context = try [memory(for: bot).context(), db.delegationInstructions(for: bot)]
                .filter { !$0.isEmpty }.joined(separator: "\n\n")
            effectivePrompt = buildPrompt(for: bot, context: context, triggerReason: reason, promptOverride: promptOverride)
            guard effectivePrompt.utf8.count < 96 * 1024, !effectivePrompt.utf8.contains(0) else {
                lastError = String(localized: "Bot 任务内容过长，请缩短指令或记忆。")
                return nil
            }
            if let queuedRun {
                guard try db.matchesMemoryScope(run: queuedRun.id, bot: bot) else {
                    lastError = String(localized: "Bot 绑定的工作区已改变，请重新创建任务。")
                    return nil
                }
                guard try db.claimQueuedBotRun(queuedRun) else { reload(); return nil }
            }
        } catch {
            lastError = error.localizedDescription
            return nil
        }

        let targetProjectId = bot.projectId
            ?? WorkbenchState.shared.selectedWorktree?.projectId
            ?? WorkbenchState.shared.projects.first?.id

        var runWorktree: WorktreeRecord?
        if let workspaces, let projId = targetProjectId {
            let existingWTs = (try? db.listWorktrees(projectId: projId)) ?? []
            let parentWT = bot.worktreeId.flatMap { id in existingWTs.first { $0.id == id } }
                ?? existingWTs.first(where: { $0.isMain })
                ?? existingWTs.first

            switch bot.workspaceMode {
            case .isolatedChildWorktree:
                let stamp = Self.compactTimestamp()
                let slug = "bot-\(bot.name)-\(stamp)"
                runWorktree = try? workspaces.createWorktree(
                    name: slug,
                    projectSelector: "id:\(projId)",
                    parentSelector: parentWT.map { "id:\($0.id)" },
                    comment: "Bot [\(bot.name)] (\(reason))"
                )
            case .boundWorktree:
                runWorktree = parentWT
            case .mainCheckout:
                runWorktree = existingWTs.first(where: { $0.isMain }) ?? parentWT
            }

            if let runWorktree {
                _ = try? workspaces.setWorktree(selector: "id:\(runWorktree.id)", status: .working, unread: false)
            }
        }

        var run = BotRunRecord(
            botId: bot.id,
            triggerReason: reason,
            worktreeId: runWorktree?.id,
            branch: runWorktree?.branch,
            status: launchExecution ? .running : .queued,
            summary: runWorktree.map { "已在工作区 \($0.branch ?? $0.name) 启动 \(bot.name)…" } ?? "已启动 \(bot.name)…"
        )

        if let queuedRun {
            run.id = queuedRun.id
            run.startedAt = queuedRun.startedAt
        }
        if launchExecution, targetProjectId != nil, runWorktree == nil {
            run.status = .failed
            run.summary = "无法准备 Bot 工作区，任务未执行"
            run.finishedAt = Date()
        } else if launchExecution {
            if bot.runner == .pelorusLocal {
                if let chat {
                    let model = bot.modelId.isEmpty ? ModelManager.shared.chatModel : bot.modelId
                    var conv = Conversation(model: model)
                    conv.title = "[\(bot.name)] \(reason)"
                    conv.workDir = runWorktree?.path ?? ""
                    conv.agent = true
                    conv.autoApprove = bot.autoApprove
                    // Only runs that the owner or the clock started. A request from a chat or GitHub has to ask.
                    if bot.office == true, ["manual", "interval", "cron", "heartbeat"].contains(reason) { conv.office = true }
                    chat.conversations.insert(conv, at: 0)
                    chat.save()
                    run.conversationId = conv.id
                    chat.send(effectivePrompt, to: conv.id)
                    if let wtId = runWorktree?.id {
                        FleetOrchestrator.shared.attachTabToWorktree(
                            worktreeId: wtId,
                            tab: WorkspaceTab(title: bot.name, kind: .chat(conversationId: conv.id))
                        )
                    }
                }
            } else {
                let binaryMap = Dictionary(uniqueKeysWithValues: CLIAgentDiscovery.discoverInstalled().map { ($0.kind, $0.path) })
                let cmd = CLIAgentDiscovery.launchCommand(
                    kind: bot.runner,
                    binaryPath: binaryMap[bot.runner] ?? nil,
                    prompt: effectivePrompt
                )
                if let session = try? TerminalManager.shared.createSession(
                    worktreeId: runWorktree?.id ?? "bot-\(bot.id)",
                    workDir: runWorktree?.path ?? FileManager.default.homeDirectoryForCurrentUser.path,
                    title: "Bot: \(bot.name)",
                    command: cmd
                ) {
                    run.terminalHandle = session.handle
                    if let wtId = runWorktree?.id {
                        FleetOrchestrator.shared.attachTabToWorktree(
                            worktreeId: wtId,
                            tab: WorkspaceTab(title: "Bot: \(bot.name)", kind: .terminal(handle: session.handle))
                        )
                    }
                } else {
                    run.status = .failed
                    run.summary = "无法启动 CLI 终端进程"
                    run.finishedAt = Date()
                }
            }
        }

        do {
            try db.upsertBotRun(run)
            var updatedBot = try db.getBot(selector: bot.id) ?? bot
            updatedBot.lastRunAt = Date()
            if updatedBot.scheduleKind == .heartbeat {
                updatedBot.lastHeartbeatAt = updatedBot.lastRunAt
            }
            updatedBot.nextRunAt = Self.computeNextRun(for: updatedBot, from: Date())
            updatedBot.updatedAt = Date()
            try db.upsertBot(updatedBot)
            if let rest = try db.restAfterFailures(run) {
                try db.addMailboxMessage(MailboxMessage(runId: run.id, worktreeId: run.worktreeId, fromName: bot.name, kind: .needsYou,
                                                        title: rest, body: run.summary))
                FleetOrchestrator.shared.reload()
            }
            reload()
            WorkbenchState.shared.reload(chat: chat)
            lastError = nil
            return run
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    // MARK: - Scheduler & Heartbeat Tick

    func tick(now: Date = Date(), chat: ChatStore? = nil) {
        refreshBackground()
        syncActiveRuns(chat: chat)
        do {
            if let runtime, try !runtime.scheduleDue(now: now).isEmpty || runtime.hasQueuedWork() {
                try BotRuntime.launchWorker()
                reload()
            }
        } catch { lastError = error.localizedDescription }

        for bot in bots where bot.enabled {
            if bot.projectId != nil && bot.runner.executableName != nil { continue }
            // Skip triggering a duplicate run while the same bot already has one running
            let busy = runs.contains { $0.botId == bot.id && ($0.status == .running || $0.status == .needsUser) }
            guard !busy else { continue }
            func start(_ reason: String) {
                // A CLI cannot ask while it runs, so the question comes first.
                guard bot.runner.executableName != nil, !bot.autoApprove else { _ = triggerBot(bot, reason: reason, chat: chat); return }
                do {
                    if !pendingRequests.contains(where: { $0.botId == bot.id && $0.triggerReason == reason }) {
                        try db?.upsertBotRun(BotRunRecord(botId: bot.id, triggerReason: reason, worktreeId: bot.worktreeId, status: .queued, summary: bot.preamble, startedAt: now))
                    }
                    var next = bot
                    next.lastRunAt = now
                    if bot.scheduleKind == .heartbeat { next.lastHeartbeatAt = now }
                    next.nextRunAt = Self.computeNextRun(for: next, from: now)
                    try db?.upsertBot(next)
                    reload()
                } catch { lastError = error.localizedDescription }
            }

            switch bot.scheduleKind {
            case .manual:
                continue
            case .interval, .cron:
                if let due = bot.nextRunAt, due <= now {
                    start(bot.scheduleKind.rawValue)
                }
            case .heartbeat:
                let lastBeat = bot.lastHeartbeatAt ?? bot.createdAt
                if now.timeIntervalSince(lastBeat) >= TimeInterval(max(30, bot.heartbeatSeconds)) {
                    start("heartbeat")
                }
            }
        }
    }

    func syncActiveRuns(chat: ChatStore?) {
        guard let db else { return }
        var changed = false

        for var run in runs where run.status == .running || run.status == .needsUser {
            // The helper is the sole writer until it commits the result and mailbox entry.
            if backgroundIDs.contains(run.id) { continue }
            // 1. Live Diff stat if running in a worktree
            if let wtId = run.worktreeId, let workspaces, let stat = try? workspaces.diffStat(selector: "id:\(wtId)") {
                if stat.filesChanged != run.changedFileCount || stat.additions != run.additions || stat.deletions != run.deletions {
                    run.changedFileCount = stat.filesChanged
                    run.additions = stat.additions
                    run.deletions = stat.deletions
                    changed = true
                }
            }

            // 2. Internal Orkyn Chat completion / Needs-You gating
            if let convId = run.conversationId, let chat {
                if let approval = chat.approval(for: convId) {
                    if !bridgedApprovalIds.contains(approval.id) {
                        bridgedApprovalIds.insert(approval.id)
                        let botName = bots.first(where: { $0.id == run.botId })?.name ?? "Bot"
                        let gate = MailboxMessage(
                            id: approval.mailboxID,
                            runId: run.id,
                            worktreeId: run.worktreeId,
                            fromName: botName,
                            kind: .approval,
                            title: "\(botName) 请求操作权限",
                            body: approval.summary
                        )
                        try? db.addMailboxMessage(gate)
                        FleetOrchestrator.shared.reload()
                    }
                    if run.status != .needsUser {
                        run.status = .needsUser
                        changed = true
                    }
                } else if !chat.running.contains(convId), run.status == .running || run.status == .needsUser {
                    let conv = chat.conversations.first { $0.id == convId }
                    let lastText = conv?.messages.last(where: { $0.role == "assistant" && !$0.text.isEmpty })?.text ?? ""
                    if !lastText.isEmpty {
                        finalizeRun(&run, botId: run.botId, success: true, output: lastText, db: db)
                        changed = true
                    }
                }
            }

            // 3. External CLI PTY worker check
            if let handle = run.terminalHandle, let session = TerminalManager.shared.session(handle: handle) {
                let tail = session.info.running ? FleetOrchestrator.cleanTail(session.fullText())
                    : FleetOrchestrator.cleanTail(session.fullText(), lines: 64, limit: 8192)
                if !tail.isEmpty && tail != run.summary {
                    run.summary = tail
                    changed = true
                }
                if !session.info.running {
                    let ok = (session.info.exitCode ?? 0) == 0
                    finalizeRun(&run, botId: run.botId, success: ok, output: tail.isEmpty ? "exit \(session.info.exitCode ?? 0)" : tail, db: db)
                    changed = true
                }
            }

            if changed {
                try? db.upsertBotRun(run)
            }
        }

        if changed { reload() }
    }

    // MARK: - Adopt Child Worktree Merge

    @discardableResult
    func adoptRun(_ run: BotRunRecord, removeAfterMerge: Bool = true, chat: ChatStore? = nil) -> MergeOutcome? {
        guard let workspaces, let wtId = run.worktreeId else { return nil }
        guard let childWT = try? workspaces.resolveWorktree("id:\(wtId)"),
              let parentId = childWT.parentWorktreeId else {
            lastError = "仅从独立分支创建的 Bot 运行才需要合并到父工作区"
            return nil
        }

        do {
            let botName = bots.first(where: { $0.id == run.botId })?.name ?? "Bot"
            let outcome = try workspaces.mergeWorktree(
                sourceSelector: "id:\(childWT.id)",
                targetSelector: "id:\(parentId)",
                commitMessage: "Adopt Bot [\(botName)]: \(run.triggerReason)",
                removeSourceAfterMerge: removeAfterMerge
            )
            _ = try? workspaces.setWorktree(selector: "id:\(parentId)", status: .done, unread: true)
            reload()
            WorkbenchState.shared.reload(chat: chat)
            lastError = nil
            return outcome
        } catch {
            _ = try? workspaces.setWorktree(selector: "id:\(childWT.id)", status: .blocked, unread: true)
            lastError = error.localizedDescription
            return nil
        }
    }

    // MARK: - Helpers

    private func finalizeRun(_ run: inout BotRunRecord, botId: String, success: Bool, output: String, db: ToolulaDatabase) {
        run.status = success ? .completed : .failed
        let summary = ToolulaDatabase.botSummary(output)
        run.summary = String(summary.prefix(320))
        run.finishedAt = Date()
        var rest: String?
        do {
            try db.db.transaction {
                try db.upsertBotRun(run)
                rest = try db.restAfterFailures(run)
                if success { try db.recordProposals(parent: run.id, output: output) }
            }
        } catch { lastError = error.localizedDescription; return }

        if let wtId = run.worktreeId, let workspaces {
            _ = try? workspaces.setWorktree(selector: "id:\(wtId)", status: success ? .inReview : .blocked, unread: true)
        }

        // Persist concise note into Bot's Memory Journal
        if let bot = try? db.getBot(selector: botId) {
            let stamp = Self.logTimestamp(Date())
            let entry = "[\(stamp) \(run.triggerReason)] \(String(summary.prefix(180)))"
            do {
                try db.db.transaction { try db.appendBotJournal(botID: bot.id, run: run.id, entry: entry) }
            } catch { lastError = error.localizedDescription }

            let mail = MailboxMessage(
                runId: run.id,
                worktreeId: run.worktreeId,
                fromName: bot.name,
                kind: success ? .result : .needsYou,
                title: success ? "Bot「\(bot.name)」完成任务（\(run.changedFileCount) 处变更）" : rest ?? "Bot「\(bot.name)」执行异常",
                body: String(summary.prefix(400)),
                resolved: success
            )
            try? db.addMailboxMessage(mail)
            FleetOrchestrator.shared.reload()
            ConnectorDispatcher.notifyBotRun(
                bot: bot,
                status: run.status.rawValue,
                reason: run.triggerReason,
                summary: run.summary,
                changedFiles: run.changedFileCount
            )
            DaemonBridge.shared.broadcastSSE(event: "bot.completed", data: [
                "botId": .string(bot.id),
                "botName": .string(bot.name),
                "runId": .string(run.id),
                "status": .string(run.status.rawValue)
            ])
        }
    }

    private func buildPrompt(for bot: BotRecord, context: String, triggerReason: String, promptOverride: String?) -> String {
        var sections: [String] = []
        sections.append("你是 Orkyn Bot「\(bot.name)」（角色：\(bot.role)）。触发来源：\(triggerReason)。")
        if !bot.preamble.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            sections.append("职责规范：\n\(bot.preamble)")
        }
        if !context.isEmpty { sections.append(context) }
        if !bot.memoryJournal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            sections.append("近期运行记忆日志：\n\(bot.memoryJournal)")
        }
        if let promptOverride, !promptOverride.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            sections.append("本次触发指令：\n\(promptOverride)")
        } else {
            sections.append("请按职责检查当前工作区并在完成后汇报简明摘要。")
        }
        return sections.joined(separator: "\n\n")
    }

    static func computeNextRun(for bot: BotRecord, from date: Date = Date()) -> Date? {
        guard bot.enabled else { return nil }
        switch bot.scheduleKind {
        case .manual:
            return nil
        case .interval:
            return date.addingTimeInterval(TimeInterval(max(1, bot.intervalMinutes) * 60))
        case .cron:
            return CronExpressionMatcher(expression: bot.cronExpression)?.nextFireDate(after: date)
                ?? date.addingTimeInterval(3600)
        case .heartbeat:
            return date.addingTimeInterval(TimeInterval(max(30, bot.heartbeatSeconds)))
        }
    }

    private static func compactTimestamp() -> String {
        let fmt = DateFormatter()
        fmt.dateFormat = "MMdd-HHmm"
        return fmt.string(from: Date())
    }

    private static func logTimestamp(_ date: Date) -> String {
        let fmt = DateFormatter()
        fmt.dateFormat = "MM-dd HH:mm"
        return fmt.string(from: date)
    }
}
