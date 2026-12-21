import SwiftUI
import ToolulaCore

/// Bot controls, gateway events and durable background jobs.
struct BotsBoardView: View {
    @ObservedObject var workbench: WorkbenchState
    @ObservedObject var bots = BotOrchestrator.shared
    @ObservedObject var fleet = FleetOrchestrator.shared
    @ObservedObject var models = ModelManager.shared
    @ObservedObject var daemon = DaemonBridge.shared
    @EnvironmentObject var chat: ChatStore

    @Environment(\.openWindow) private var openWindow
    @State private var showCreateSheet = false
    @State private var showPod = false
    @State private var podStart: PodSpecies?
    @State private var editingBot: BotRecord?
    @State private var teamBot: BotRecord?
    @State private var journalBot: BotRecord?
    @State private var showGitHub = false
    @State private var showChat = false
    @State private var quotaBot: BotRecord?
    @State private var albumBot: BotRecord?

    var body: some View {
        ScrollViewReader { reader in
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                headerSection
                daemonGatewayBar

                if let err = daemon.lastError ?? bots.lastError, !err.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(PelorusTheme.amber)
                        Text(verbatim: err)
                            .font(.callout)
                            .foregroundStyle(PelorusTheme.subtle)
                        Spacer()
                        Button("关闭") { daemon.lastError = nil; bots.lastError = nil }
                            .buttonStyle(.plain)
                            .font(.caption)
                    }
                    .padding(12)
                    .pelorusCard(elevated: true, cornerRadius: 10)
                }

                // Active Bots Grid
                if bots.bots.isEmpty {
                    emptyBotsNotice
                } else {
                    botsGridSection
                }

                // Recent Bot Runs & Adoptable Branches
                if !bots.runs.isEmpty {
                    recentRunsSection
                }

                // Inbound Webhook / Connector Event Log
                if !daemon.recentEvents.isEmpty {
                    connectorEventsSection
                }
            }
            .padding(32)
            .frame(maxWidth: 960)
            .frame(maxWidth: .infinity)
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
            BotEditorSheet(
                existing: nil,
                projects: workbench.projects,
                selectedWorktree: workbench.selectedWorktree,
                defaultModel: models.chatModel
            ) { created in
                _ = bots.saveBot(created)
                showCreateSheet = false
            } onCancel: {
                showCreateSheet = false
            }
        }
        .sheet(item: $editingBot) { bot in
            BotEditorSheet(
                existing: bot,
                projects: workbench.projects,
                selectedWorktree: workbench.selectedWorktree,
                defaultModel: models.chatModel
            ) { updated in
                _ = bots.saveBot(updated)
                editingBot = nil
            } onCancel: {
                editingBot = nil
            }
        }
        .sheet(item: $teamBot) { bot in
            BotDelegationSheet(bot: bot, bots: bots)
        }
        .sheet(isPresented: $showGitHub) {
            GitHubTriggersSheet(bots: bots, gateway: daemon.descriptor?.baseURLString)
        }
        .sheet(isPresented: $showChat) {
            ChatTriggersSheet(bots: bots, platform: CommandLine.arguments.contains("--discord") ? .discord
                              : CommandLine.arguments.contains("--linear") ? .linear : .slack)
        }
        .sheet(item: $quotaBot) { bot in QuotaKeeperSheet(bot: bot, bots: bots) }
        .sheet(item: $albumBot) { bot in AlbumSheet(bot: bot, bots: bots) }
        .sheet(item: $journalBot) { bot in
            BotMemorySheet(bot: bot) {
                journalBot = nil
            }
        }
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
                podStart = CommandLine.arguments.contains("--pod-orca") ? .orca : nil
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
            if SelfTest.isActive, CommandLine.arguments.contains("--pod-quota"),
               let home = ProcessInfo.processInfo.environment["TOOLULA_TEST_HOME"] {
                // A stand-in login with the id of the sample account readings; it holds no credentials.
                let login = URL(fileURLWithPath: home)
                    .appendingPathComponent("orca-support/codex-accounts/76d2f27b-08f4-477c-af84-8c633d3db85a/home")
                try? FileManager.default.createDirectory(at: login, withIntermediateDirectories: true)
                try? "{}".write(to: login.appendingPathComponent("auth.json"), atomically: true, encoding: .utf8)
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

    // MARK: - Header

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 8) {
                    Label("Bots", systemImage: "circle.hexagongrid")
                        .font(TypeScale.caption.weight(.medium))
                        .foregroundStyle(PelorusTheme.subtle)
                    Text("任务中心")
                        .font(TypeScale.display)
                        .foregroundStyle(PelorusTheme.ink)
                        .accessibilityAddTraits(.isHeader)
                }
                Spacer(minLength: 0)
                if workbench.selectedWorktree != nil {
                    Button("返回工作区") { workbench.showBotsBoard = false }
                        .buttonStyle(.plain)
                        .foregroundStyle(PelorusTheme.subtle)
                        .font(.callout)
                }
                Button { openWindow(id: "market") } label: {
                    Label("插件市场", systemImage: "puzzlepiece.extension")
                }
                Button { podStart = nil; showPod = true } label: {
                    Label("新建 Bot", systemImage: "plus")
                        .font(.callout.weight(.semibold))
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .foregroundStyle(PelorusTheme.onAccent)
                        .background(PelorusTheme.accent, in: RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)
            }
            HStack(spacing: 16) {
                metric("正在运行", bots.runs.filter { $0.status == .running }.count, color: PelorusTheme.live)
                metric("排队中", bots.runs.filter { $0.status == .queued && bots.backgroundIDs.contains($0.id) }.count)
                metric("待确认", bots.runs.filter { $0.status == .needsUser || ($0.status == .queued && !bots.backgroundIDs.contains($0.id)) }.count, color: PelorusTheme.amber)
                Spacer(minLength: 0)
                ViewThatFits(in: .horizontal) {
                    Label("\(bots.activeBotCount) 个 Bot 已启用", systemImage: "circle.hexagongrid")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(PelorusTheme.subtle)
                    Color.clear.frame(width: 0, height: 0)
                }
            }
        }
        .padding(.horizontal, 2)
    }

    private func metric(_ title: LocalizedStringKey, _ count: Int, color: Color = PelorusTheme.ink) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(verbatim: String(count))
                .font(.title3.monospacedDigit().weight(.semibold))
                .foregroundStyle(count == 0 ? PelorusTheme.subtle : color)
            Text(title).font(.callout).foregroundStyle(PelorusTheme.subtle)
        }
        .accessibilityElement(children: .combine)
    }

    private var daemonGatewayBar: some View {
        HStack(spacing: 12) {
            Circle()
                .fill(daemon.isRunning ? PelorusTheme.live : Color.secondary.opacity(0.4))
                .frame(width: 7, height: 7)

            VStack(alignment: .leading, spacing: 1) {
                Text(daemon.isRunning ? "本地守护进程与 Webhook 网关在线" : "守护进程未启动")
                    .font(.caption.weight(.semibold))
                if let desc = daemon.descriptor {
                    Text(verbatim: "\(desc.baseURLString) · /v1/webhooks/:kind · /v1/events (SSE)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(PelorusTheme.subtle)
                        .lineLimit(1)
                } else {
                    Text("可通过 toolula serve 或下方按钮启动 HTTP / SSE 与 GitHub/Slack Webhook 监听")
                        .font(.caption2)
                        .foregroundStyle(PelorusTheme.subtle)
                }
            }

            Spacer(minLength: 8)

            Button("GitHub 触发") { showGitHub = true }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            Button("消息触发") { showChat = true }.help(Text("Slack、Discord 与 Linear"))
                .buttonStyle(.bordered)
                .controlSize(.mini)

            if daemon.isRunning {
                Button("复制端点") {
                    daemon.copyEndpointURL()
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)

                Button("发送测试事件") {
                    let binding = bots.selectedBot?.connectors.first { $0.enabled && !$0.isOutbound }
                    daemon.sendTestConnectorEvent(kind: binding?.kind ?? .webhook, target: binding?.target ?? "", summary: "Test trigger from Bots board")
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)

                Button("停止") {
                    daemon.stop()
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            } else {
                Button("启动网关") {
                    daemon.startIfNeeded()
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .pelorusCard(elevated: true, cornerRadius: 10)
    }

    private var connectorEventsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("近期接入事件 (\(daemon.recentEvents.count))")
                .font(.caption.weight(.semibold))
                .foregroundStyle(PelorusTheme.subtle)
            VStack(spacing: 6) {
                ForEach(daemon.recentEvents.prefix(5)) { ev in
                    HStack(spacing: 8) {
                        Text(verbatim: ev.kind.rawValue)
                            .font(.caption2.monospaced().weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(PelorusTheme.surfaceMuted, in: Capsule())
                        Text(verbatim: ev.eventName)
                            .font(.caption.weight(.medium))
                        Text(verbatim: ev.summary)
                            .font(.caption)
                            .foregroundStyle(PelorusTheme.subtle)
                            .lineLimit(1)
                        Spacer()
                        Text(verbatim: "\(ev.matchedBotIds.count) matched")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(ev.matchedBotIds.isEmpty ? AnyShapeStyle(.tertiary) : AnyShapeStyle(PelorusTheme.live))
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .pelorusCard(elevated: true, cornerRadius: 10)
                }
            }
        }
    }

    // MARK: - Bot Roster Grid

    private var botsGridSection: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 340), spacing: 12)], spacing: 12) {
            ForEach(bots.bots) { bot in
                BotCard(
                    bot: bot,
                    isRunning: bots.runs.contains { $0.botId == bot.id && ($0.status == .running || $0.status == .needsUser) },
                    projectName: workbench.projects.first(where: { $0.id == bot.projectId })?.name,
                    localNote: localNote(bot),
                    onOpenPod: {
                        if bot.species == .octopus { quotaBot = bot } else { albumBot = bot }
                    },
                    onRunNow: {
                        _ = bots.triggerBot(bot, reason: "manual", chat: chat)
                    },
                    onBackground: { bots.runInBackground(bot) },
                    onHeartbeat: {
                        _ = bots.triggerBot(bot, reason: "heartbeat", chat: chat)
                    },
                    onToggleEnabled: {
                        bots.toggleEnabled(bot)
                    },
                    onEdit: {
                        editingBot = bot
                    },
                    onTeam: { teamBot = bot },
                    onViewJournal: {
                        journalBot = bot
                    },
                    onDelete: {
                        bots.deleteBot(bot)
                    }
                )
            }
        }
    }

    /// The one-line status a local member shows instead of runner and project.
    private func localNote(_ bot: BotRecord) -> String? {
        switch bot.species {
        case .octopus:
            guard bot.enabled else { return String(localized: "已暂停，任务不再等待") }
            let held = bots.quotaHolds.count
            if held > 0 { return String(localized: "\(held) 个定时任务在等额度") }
            let policy = bots.podSettings(QuotaPolicy.self, for: bot) ?? .standard
            let limits = String(localized: "上限 5 小时 \(Int(policy.sessionLimit))% · 每周 \(Int(policy.weeklyLimit))%")
            return policy.switchAccounts ? limits + " · " + String(localized: "可换号") : limits
        case .manta:
            let folder = bots.podSettings(AlbumSettings.self, for: bot)?.folder ?? ""
            return folder.isEmpty ? String(localized: "还没有选择文件夹") : (folder as NSString).abbreviatingWithTildeInPath
        default: return nil
        }
    }

    // MARK: - Recent Runs

    private var recentRunsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("近期 Bot 运行记录")
                .font(.caption.weight(.semibold))
                .foregroundStyle(PelorusTheme.subtle)

            let recent = bots.runs.filter { $0.finishedAt != nil }.prefix(8).map(\.id)
            ForEach(bots.runs.filter { $0.finishedAt == nil || recent.contains($0.id) || $0.id == bots.focusedRunID }) { run in
                let bot = bots.bots.first(where: { $0.id == run.botId })
                let botName = bot?.name ?? "Bot"
                let link = bots.delegations.first { $0.id == run.id }
                BotRunRow(
                    botName: link.map { $0.source + " → " + botName } ?? botName,
                    link: link,
                    onReport: {
                        let source = link?.sourceID ?? run.botId
                        teamBot = bots.bots.first { $0.id == source }
                    },
                    hasReport: link != nil || bots.delegations.contains { $0.parent == run.id },
                    run: run,
                    isBackground: bots.backgroundIDs.contains(run.id),
                    waiting: bots.waitingCreditIDs.contains(run.id),
                    held: bots.quotaHolds[run.id],
                    canStart: bot?.enabled == true,
                    supportsBackground: bot?.runner.executableName != nil && bot?.projectId != nil,
                    onBackground: { bots.approveBackground(run) },
                    onCancel: { bots.cancelBackground(run) },
                    onRetry: { bots.retryBackground(run) },
                    onStart: { bots.startQueuedRun(run, chat: chat) },
                    onOpenWorkspace: {
                        if let wtId = run.worktreeId {
                            workbench.selectedWorktreeId = wtId
                            workbench.showBotsBoard = false
                        }
                    },
                    onAdopt: {
                        _ = bots.adoptRun(run, removeAfterMerge: true, chat: chat)
                    }
                )
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(run.id == bots.focusedRunID ? PelorusTheme.accent : .clear))
                .id(run.id)
            }
        }
    }

    // MARK: - Empty Notice with One-Click Templates

    private var currentProject: ProjectRecord? {
        workbench.selectedWorktree.flatMap { wt in workbench.projects.first { $0.id == wt.projectId } } ?? workbench.projects.first
    }

    private var emptyBotsNotice: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("组建你的鲸群").font(TypeScale.title)
                Text("每位成员负责一件事，在隔离的工作区里干活，结果先交给你确认。")
                    .font(.callout).foregroundStyle(PelorusTheme.subtle)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 300), spacing: 12)], spacing: 12) {
                ForEach(PodMember.roster) { member in
                    Button { podStart = member.species; showPod = true } label: { PodMemberCard(member: member) }
                        .buttonStyle(.plain).disabled(!member.ready)
                }
            }
            Button("自定义 Bot") { showCreateSheet = true }
                .buttonStyle(.plain).foregroundStyle(PelorusTheme.accentText)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Bot Card

private struct BotCard: View {
    let bot: BotRecord
    let isRunning: Bool
    let projectName: String?
    var localNote: String?
    var onOpenPod: () -> Void = {}
    let onRunNow: () -> Void
    let onBackground: () -> Void
    let onHeartbeat: () -> Void
    let onToggleEnabled: () -> Void
    let onEdit: () -> Void
    let onTeam: () -> Void
    let onViewJournal: () -> Void
    let onDelete: () -> Void

    private var member: PodMember? { PodMember.member(bot.species) }

    private var scheduleBadge: String {
        switch bot.scheduleKind {
        case .manual: return "手动"
        case .interval: return "每 \(bot.intervalMinutes)m"
        case .cron: return bot.cronExpression
        case .heartbeat: return "心跳 \(bot.heartbeatSeconds)s"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                if let species = bot.species {
                    PodSeal(species: species, size: 28, muted: !bot.enabled)
                        .overlay(alignment: .bottomTrailing) {
                            if isRunning { StatusDot(color: PelorusTheme.live, size: 7, pulsing: true).offset(x: 2, y: 2) }
                        }
                } else {
                    StatusDot(color: isRunning ? PelorusTheme.live : PelorusTheme.subtle.opacity(bot.enabled ? 0.6 : 0.28),
                              size: 8, pulsing: isRunning)
                }

                Text(verbatim: bot.name)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)

                Group {
                    if let member = PodMember.member(bot.species) { Text(member.creature) } else { Text(verbatim: bot.role) }
                }
                    .font(.caption2)
                    .foregroundStyle(PelorusTheme.subtle)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(PelorusTheme.surfaceMuted, in: Capsule())
                    .lineLimit(1)

                Spacer()

                Toggle("", isOn: Binding(get: { bot.enabled }, set: { _ in onToggleEnabled() }))
                    .toggleStyle(.switch)
                    .tint(PelorusTheme.accent)
                    .controlSize(.mini)
                    .labelsHidden()
                    .accessibilityLabel(Text("启用或暂停 Bot"))
            }

            if let member, member.local {
                HStack(spacing: 6) {
                    LocalBadge()
                    Text(verbatim: "·").foregroundStyle(.tertiary)
                    Label { Text(member.rhythm) } icon: { Image(systemName: "clock") }
                    if let localNote {
                        Text(verbatim: "·").foregroundStyle(.tertiary)
                        Text(verbatim: localNote).lineLimit(1).truncationMode(.middle)
                    }
                }
                .font(.caption2)
                .foregroundStyle(PelorusTheme.subtle)
            } else {
            HStack(spacing: 6) {
                Label(bot.runner.displayName, systemImage: "cpu")
                    .font(.caption2)
                    .foregroundStyle(PelorusTheme.subtle)
                Text(verbatim: "·")
                    .foregroundStyle(.tertiary)
                Group {
                    // Pod members keep their readable rhythm until the schedule is edited.
                    if let member, member.schedule == bot.scheduleKind,
                       bot.scheduleKind == .manual || member.cron == bot.cronExpression {
                        Label { Text(member.rhythm) } icon: { Image(systemName: "clock") }
                    } else {
                        Label(scheduleBadge, systemImage: bot.scheduleKind == .heartbeat ? "waveform.path.ecg" : "clock")
                    }
                }
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(PelorusTheme.subtle)
                if let projectName {
                    Text(verbatim: "·")
                        .foregroundStyle(.tertiary)
                    Text(verbatim: projectName)
                        .font(.caption2)
                        .foregroundStyle(PelorusTheme.subtle)
                        .lineLimit(1)
                }
            }
            }

            Group {
                if let member, member.preamble == bot.preamble { Text(member.duty) } else { Text(verbatim: bot.preamble) }
            }
                .font(.caption)
                .foregroundStyle(PelorusTheme.subtle)
                .lineLimit(2)
                .frame(maxWidth: .infinity, minHeight: 34, alignment: .topLeading)

            if !bot.connectors.isEmpty {
                HStack(spacing: 4) {
                    ForEach(bot.connectors) { conn in
                        let target = conn.isOutbound ? (URL(string: conn.target)?.host ?? "Webhook") : conn.target
                        Text(verbatim: "\(conn.kind.rawValue): \(target)")
                            .font(.caption2)
                            .foregroundStyle(PelorusTheme.subtle)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(PelorusTheme.surfaceMuted, in: Capsule())
                    }
                }
            }

            Divider().hidden().overlay(PelorusTheme.border)

            if let member, member.local {
                HStack(spacing: 6) {
                    Button(member.species == .octopus ? "额度与日志" : "整理相册", action: onOpenPod)
                        .buttonStyle(.bordered)
                        .foregroundStyle(PelorusTheme.accentText)
                        .controlSize(.small)
                    Spacer()
                    Menu {
                        Button("删除 Bot", role: .destructive, action: onDelete)
                    } label: {
                        Image(systemName: "ellipsis.circle").foregroundStyle(PelorusTheme.subtle)
                    }
                    .menuStyle(.borderlessButton).tint(PelorusTheme.ink)
                    .fixedSize()
                    .accessibilityLabel(Text("更多 Bot 操作"))
                }
            } else {
            HStack(spacing: 6) {
                Button("立即运行", action: onRunNow)
                    .buttonStyle(.bordered)
                    .foregroundStyle(PelorusTheme.accentText)
                    .controlSize(.small)

                if bot.runner.executableName != nil && bot.projectId != nil {
                    Button("后台运行", action: onBackground)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(!bot.enabled)
                        .help("退出 Orkyn 后仍会继续执行")
                } else {
                    Button("心跳", action: onHeartbeat)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }

                Button("记忆", action: onViewJournal)
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                Spacer()

                Menu {
                    Button("任务委派", action: onTeam)
                    Button("编辑配置", action: onEdit)
                    if bot.runner.executableName != nil && bot.projectId != nil {
                        Button("心跳", action: onHeartbeat)
                    }
                    Divider()
                    Button("删除 Bot", role: .destructive, action: onDelete)
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .foregroundStyle(PelorusTheme.subtle)
                }
                .menuStyle(.borderlessButton).tint(PelorusTheme.ink)
                .fixedSize()
                .accessibilityLabel(Text("更多 Bot 操作"))
            }
            }
        }
        .padding(16)
        .pelorusCard(elevated: true, cornerRadius: 10)
    }
}

// MARK: - Bot Run Row

private struct BotRunRow: View {
    let botName: String
    let link: BotDelegation?
    let onReport: () -> Void
    let hasReport: Bool
    let run: BotRunRecord
    let isBackground: Bool
    let waiting: Bool
    var held: QuotaHold?
    let canStart: Bool
    let supportsBackground: Bool
    let onBackground: () -> Void
    let onCancel: () -> Void
    let onRetry: () -> Void
    let onStart: () -> Void
    let onOpenWorkspace: () -> Void
    let onAdopt: () -> Void

    private var statusColor: Color {
        switch run.status {
        case .queued: return isBackground ? PelorusTheme.subtle : PelorusTheme.amber
        case .running: return PelorusTheme.live
        case .needsUser: return PelorusTheme.amber
        case .completed: return PelorusTheme.live
        case .failed: return PelorusTheme.danger
        case .cancelled: return PelorusTheme.tertiary
        }
    }

    private var statusTitle: LocalizedStringKey {
        switch run.status {
        case .running: return "正在运行"
        case .queued:
            if let held { return "等额度 · \(held.label) \(Int(held.used.rounded()))%" }
            return waiting ? "等待 Claude 余额恢复" : isBackground ? "排队中" : "待确认"
        case .needsUser: return "待确认"
        case .completed: return "已完成"
        case .failed: return "执行失败"
        case .cancelled: return "已取消"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                StatusDot(color: statusColor, pulsing: run.status == .running)
                Text(verbatim: botName)
                    .font(.callout.weight(.semibold))
                Text(statusTitle).font(.caption.weight(.semibold)).foregroundStyle(PelorusTheme.ink)
                if isBackground {
                    Label("后台", systemImage: "moon.stars").font(.caption2).foregroundStyle(PelorusTheme.accentText)
                }
                Text(verbatim: run.triggerReason)
                    .font(.caption2)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(PelorusTheme.surfaceMuted, in: Capsule())
                    .foregroundStyle(PelorusTheme.subtle)
                if let branch = run.branch {
                    Text(verbatim: branch)
                        .font(.caption2.monospaced())
                        .foregroundStyle(PelorusTheme.subtle)
                        .lineLimit(1)
                }
                Spacer()
                Text(verbatim: "\(run.changedFileCount) files  +\(run.additions) -\(run.deletions)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(run.changedFileCount > 0 ? PelorusTheme.accentText : .secondary)
                Text(run.startedAt, style: .relative)
                    .font(.caption2)
                    .foregroundStyle(PelorusTheme.subtle)
            }

            if !run.summary.isEmpty {
                Text(verbatim: run.summary)
                    .font(.caption)
                    .foregroundStyle(PelorusTheme.subtle)
                    .lineLimit(run.status == .queued ? nil : 2)
            }

            HStack(spacing: 8) {
                if hasReport {
                    Button("委派汇总", action: onReport).controlSize(.small)
                }
                if isBackground && (run.status == .queued || run.status == .running) {
                    Button("取消任务", role: .destructive, action: onCancel).controlSize(.small)
                } else if isBackground && link?.superseded != true && (run.status == .failed || run.status == .cancelled) {
                    Button("重试", action: onRetry).controlSize(.small).disabled(!canStart)
                } else if run.status == .queued {
                    if supportsBackground {
                        Button("后台运行", action: onBackground).controlSize(.small).disabled(!canStart)
                    }
                    if link == nil {
                        Button("立即运行", action: onStart)
                            .buttonStyle(.pelorusPrimary)
                            .controlSize(.mini)
                            .disabled(!canStart)
                    }
                }
                if run.worktreeId != nil {
                    Button("打开工作区", action: onOpenWorkspace)
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    if run.changedFileCount > 0 && run.status == .completed {
                        Button("采纳合并", action: onAdopt)
                            .buttonStyle(.pelorusPrimary)
                            .tint(PelorusTheme.accent)
                            .controlSize(.mini)
                    }
                }
            }
        }
        .padding(12)
        .pelorusCard(elevated: true, cornerRadius: 10)
    }
}

// MARK: - Bot Editor Sheet & Journal Sheet

private struct BotEditorSheet: View {
    let existing: BotRecord?
    let projects: [ProjectRecord]
    let selectedWorktree: WorktreeRecord?
    let defaultModel: String
    let onSave: (BotRecord) -> Void
    let onCancel: () -> Void

    @State private var name: String
    @State private var role: String
    @State private var preamble: String
    @State private var projectId: String?
    @State private var runner: AgentRunnerKind
    @State private var scheduleKind: BotScheduleKind
    @State private var intervalMinutes: Int
    @State private var cronExpression: String
    @State private var heartbeatSeconds: Int
    @State private var workspaceMode: BotWorkspaceMode
    @State private var autoApprove: Bool
    @State private var connectorKind: BotConnectorKind = .github
    @State private var connectorTarget: String = ""

    init(existing: BotRecord?, projects: [ProjectRecord], selectedWorktree: WorktreeRecord?, defaultModel: String, onSave: @escaping (BotRecord) -> Void, onCancel: @escaping () -> Void) {
        self.existing = existing
        self.projects = projects
        self.selectedWorktree = selectedWorktree
        self.defaultModel = defaultModel
        self.onSave = onSave
        self.onCancel = onCancel
        _name = State(initialValue: existing?.name ?? "")
        _role = State(initialValue: existing?.role ?? "Autonomous Agent")
        _preamble = State(initialValue: existing?.preamble ?? "")
        _projectId = State(initialValue: existing?.projectId ?? selectedWorktree?.projectId ?? projects.first?.id)
        _runner = State(initialValue: existing?.runner ?? .pelorusLocal)
        _scheduleKind = State(initialValue: existing?.scheduleKind ?? .cron)
        _intervalMinutes = State(initialValue: existing?.intervalMinutes ?? 60)
        _cronExpression = State(initialValue: existing?.cronExpression ?? "0 9 * * 1-5")
        _heartbeatSeconds = State(initialValue: existing?.heartbeatSeconds ?? 300)
        _workspaceMode = State(initialValue: existing?.workspaceMode ?? .isolatedChildWorktree)
        _autoApprove = State(initialValue: existing?.autoApprove ?? false)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(existing == nil ? "新建持久化 Bot" : "编辑 Bot 配置")
                .font(.headline)

            Form {
                TextField("Bot 名称", text: $name)
                TextField("角色定位", text: $role)
                Picker("目标项目", selection: $projectId) {
                    Text("默认当前项目").tag(String?.none)
                    ForEach(projects) { p in
                        Text(verbatim: p.name).tag(String?.some(p.id))
                    }
                }
                Picker("执行引擎", selection: $runner) {
                    ForEach(AgentRunnerKind.allCases.filter { $0 != .custom }) { kind in
                        Text(verbatim: kind.displayName).tag(kind)
                    }
                }
                Picker("触发策略", selection: $scheduleKind) {
                    Text("Cron 计划").tag(BotScheduleKind.cron)
                    Text("固定间隔").tag(BotScheduleKind.interval)
                    Text("Heartbeat 心跳").tag(BotScheduleKind.heartbeat)
                    Text("只手动触发").tag(BotScheduleKind.manual)
                }
                if scheduleKind == .cron {
                    TextField("Cron 表达式", text: $cronExpression)
                } else if scheduleKind == .interval {
                    Stepper("每 \(intervalMinutes) 分钟", value: $intervalMinutes, in: 5...1440, step: 15)
                } else if scheduleKind == .heartbeat {
                    Stepper("每 \(heartbeatSeconds) 秒巡检", value: $heartbeatSeconds, in: 30...3600, step: 30)
                }
                Picker("Worktree 隔离", selection: $workspaceMode) {
                    Text("每次新建 Child Worktree").tag(BotWorkspaceMode.isolatedChildWorktree)
                    Text("复用绑定工作区").tag(BotWorkspaceMode.boundWorktree)
                    Text("主目录检查").tag(BotWorkspaceMode.mainCheckout)
                }
                Toggle("允许无确认执行文件与终端操作", isOn: $autoApprove)
            }
            .formStyle(.grouped)

            VStack(alignment: .leading, spacing: 6) {
                Text("职责指令 / 人设规范")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(PelorusTheme.subtle)
                TextEditor(text: $preamble)
                    .font(.callout)
                    .frame(height: 82)
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(PelorusTheme.border))
            }

            HStack(spacing: 8) {
                Picker("连接器", selection: $connectorKind) {
                    ForEach(BotConnectorKind.allCases) { k in Text(verbatim: k.rawValue).tag(k) }
                }
                .frame(width: 150)
                TextField(connectorKind == .slack || connectorKind == .discord ? "频道 ID 或 Webhook URL"
                          : connectorKind == .github ? "owner/name 或 Webhook URL" : "频道 / 仓库或 Webhook URL",
                          text: $connectorTarget)
                    .textFieldStyle(.roundedBorder)
            }

            HStack {
                Spacer()
                Button("取消", role: .cancel, action: onCancel)
                Button("保存 Bot") {
                    var record = existing ?? BotRecord(
                        name: name,
                        role: role,
                        preamble: preamble,
                        modelId: defaultModel
                    )
                    record.name = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Bot" : name
                    record.role = role
                    record.preamble = preamble
                    if record.projectId != projectId { record.worktreeId = nil }
                    record.projectId = projectId
                    record.runner = runner
                    record.scheduleKind = scheduleKind
                    record.intervalMinutes = intervalMinutes
                    record.cronExpression = cronExpression
                    record.heartbeatSeconds = heartbeatSeconds
                    record.workspaceMode = workspaceMode
                    record.autoApprove = autoApprove
                    let targetTrim = connectorTarget.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !targetTrim.isEmpty {
                        record.connectors.append(BotConnectorBinding(kind: connectorKind, target: targetTrim))
                    }
                    onSave(record)
                }
                .buttonStyle(.pelorusPrimary)
                .tint(PelorusTheme.accent)
                .disabled(preamble.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 500)
    }
}
