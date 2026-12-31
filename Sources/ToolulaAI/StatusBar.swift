import SwiftUI
import ToolulaCore

/// Window-wide footer: quota used per connected coding tool on the left, background activity on the right.
/// Items appear only when they carry information.
struct StatusBar: View {
    @ObservedObject var workbench: WorkbenchState
    @EnvironmentObject var chat: ChatStore
    @EnvironmentObject var automations: AutomationStore
    @EnvironmentObject var app: AppState
    @ObservedObject private var usage = ModelUsageBridge.shared
    @ObservedObject private var models = ModelManager.shared
    @ObservedObject private var bots = BotOrchestrator.shared
    @ObservedObject private var fleet = FleetOrchestrator.shared
    @ObservedObject private var daemon = DaemonBridge.shared
    @ObservedObject private var github = GitHubMonitor.shared
    @ObservedObject private var positions = PositionCenter.shared

    struct Tool: Identifiable {
        let id: UsageAgentKind
        let name: String
        let session: QuotaReading?
        let weekly: QuotaReading?
        let tokensToday: Int
    }

    private static let names: [UsageAgentKind: String] = [
        .claude: "Claude", .codex: "Codex", .antigravity: "Antigravity", .gemini: "Gemini"
    ]

    /// Connected tools in a fixed order. A tool with neither local logs nor a quota reading stays hidden.
    private var tools: [Tool] { Self.tools(for: usage) }

    static func tools(for usage: ModelUsageBridge) -> [Tool] {
        guard let snapshot = usage.snapshot else { return [] }
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        return UsageAgentKind.allCases.compactMap { kind in
            let readings = snapshot.quotaReadings.filter {
                $0.key.contains("|\(kind.rawValue)|") && ($0.resetsAt.map { $0 > now } ?? true)
            }
            let session = readings.first { $0.key.hasSuffix("session") || $0.key.hasSuffix("5h") }
            let weekly = readings.first { $0.key.hasSuffix("weekly") }
            let summary = snapshot.agents.first { $0.agent == kind }
            guard summary?.available == true || session != nil || weekly != nil else { return nil }
            let today = summary?.today.tokens.total(includingCache: usage.includeCacheInTotal) ?? 0
            return Tool(id: kind, name: Self.names[kind] ?? kind.displayName, session: session, weekly: weekly, tokensToday: today)
        }
    }

    private var running: Int {
        bots.runs.filter { $0.status == .running }.count + workbench.activeAgents.count
    }

    private var pending: Int {
        chat.approvals.count + (automations.approval == nil ? 0 : 1) + bots.pendingRequests.count + bots.unpublishedReplies
            + fleet.pendingRequests.count + workbench.agentReviews.count + github.pendingRepairs.count
    }

    var body: some View {
        HStack(spacing: Space.m) {
            if !tools.isEmpty {
                Button { app.openSettings(.codex) } label: { Image(systemName: "person.crop.circle").font(.body) }
                    .buttonStyle(.plain).help(Text("AI 账号")).accessibilityLabel(Text("AI 账号"))
                ForEach(tools) { UsageChip(tool: $0) { openUsage() } }
            }
            if !tools.isEmpty { PelorusTheme.border.frame(width: 1, height: 12) }
            localModel
            Button { usage.refresh(force: true) } label: {
                Image(systemName: "arrow.clockwise")
                    .rotationEffect(.degrees(usage.isScanning ? 360 : 0))
                    .animation(usage.isScanning ? .linear(duration: 1).repeatForever(autoreverses: false) : .default,
                               value: usage.isScanning)
            }
            .buttonStyle(.plain).focusEffectDisabled().foregroundStyle(PelorusTheme.tertiary)
            .accessibilityLabel(Text("刷新用量")).help(Text("刷新用量"))

            Spacer(minLength: Space.s)

            PhoneShareNotice()
            AgentUpdateNotice()
            if positions.autonomyPaused {
                Button {
                    app.closeSettings()
                    app.section = .workspace
                    workbench.showPositions = true
                    workbench.showBotsBoard = true
                } label: {
                    Label("自治已暂停", systemImage: "pause.circle.fill").foregroundStyle(PelorusTheme.amber)
                }
                .buttonStyle(.plain).focusEffectDisabled().help(Text("前往岗位页恢复自治"))
            }
            if running > 0 {
                Button {
                    app.closeSettings()
                    app.section = .workspace
                    workbench.showTaskBoard = true
                } label: {
                    Label { Text("\(String(running)) 个运行中") } icon: { StatusDot(color: PelorusTheme.live, size: 6, pulsing: true) }
                        .foregroundStyle(PelorusTheme.subtle)
                }
                .buttonStyle(.plain).focusEffectDisabled().help(Text("打开任务看板"))
            }
            if pending > 0 {
                Button { app.showRequests = true } label: {
                    Label("待处理 \(pending)", systemImage: "tray.full").foregroundStyle(PelorusTheme.amber)
                }
                .buttonStyle(.plain).focusEffectDisabled().help(Text("打开待处理"))
            }
            if daemon.isRunning {
                Label { Text("网关") } icon: { StatusDot(color: PelorusTheme.live, size: 6) }
                    .foregroundStyle(PelorusTheme.tertiary)
                    .help(Text("本地守护进程与 Webhook 网关在线"))
            }
        }
        .font(TypeScale.caption.weight(.medium))
        .labelStyle(StatusLabelStyle())
        .padding(.horizontal, Space.m)
        .frame(height: 28)
        .frame(maxWidth: .infinity)
        .background(PelorusTheme.sidebar)
        .overlay(alignment: .top) { Rectangle().fill(PelorusTheme.border).frame(height: 1) }
        .onAppear { if usage.snapshot == nil { usage.refresh() } }
    }

    private var localModel: some View {
        Button { openUsage() } label: {
            Label { Text("本地") } icon: {
                StatusDot(color: models.online ? PelorusTheme.live : PelorusTheme.tertiary, size: 6)
            }
            .foregroundStyle(models.online ? PelorusTheme.subtle : PelorusTheme.tertiary)
        }
        .buttonStyle(.plain).focusEffectDisabled()
        .help(models.online ? Text("本地 AI 在线。点按查看模型用量") : Text("本地 AI 离线。点按查看模型用量"))
        .accessibilityLabel(models.online ? Text("本地 AI 在线") : Text("本地 AI 离线"))
    }

    private func openUsage() {
        app.closeSettings()
        app.section = .workspace
        workbench.openInspector(.usage)
    }
}

private struct StatusLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) { configuration.icon; configuration.title }
    }
}

/// Used percentage of the 5h window. Details for both windows appear on hover.
private struct UsageChip: View {
    let tool: StatusBar.Tool
    let open: () -> Void
    @State private var hovering = false
    @State private var details = false

    static func color(_ percent: Double?) -> Color {
        guard let percent else { return PelorusTheme.tertiary }
        return percent >= 90 ? PelorusTheme.danger : percent >= 75 ? PelorusTheme.amber : PelorusTheme.subtle
    }

    var body: some View {
        Button(action: open) {
            HStack(spacing: 4) {
                ProviderMark(name: tool.name, size: 14)
                Text(verbatim: tool.session.map { "\(Int($0.usedPercent.rounded()))%" } ?? tool.name)
                    .monospacedDigit()
                    .foregroundStyle(Self.color(tool.session?.usedPercent))
            }
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(PelorusTheme.ink.opacity(hovering ? 0.07 : 0), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain).focusEffectDisabled()
        .onHover { inside in
            hovering = inside
            Task {
                try? await Task.sleep(for: .milliseconds(inside ? 350 : 150))
                if hovering == inside { details = inside }
            }
        }
        .popover(isPresented: $details, arrowEdge: .top) { card.padding(Space.m).frame(width: 240) }
        .accessibilityLabel(Text(verbatim: "\(tool.name) \(tool.session.map { "\(Int($0.usedPercent.rounded()))%" } ?? "--")"))
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            Text(verbatim: tool.name).font(TypeScale.section)
            window("5 小时", tool.session)
            window("每周", tool.weekly)
            HStack {
                Text("今日 Token").foregroundStyle(PelorusTheme.subtle)
                Spacer()
                Text(verbatim: ModelUsageBridge.formatCompact(tool.tokensToday)).monospacedDigit()
            }
            .font(.callout)
            if tool.session == nil && tool.weekly == nil {
                Text("暂无额度数据。Codex 读取本机会话日志，Claude 需要配置状态栏。")
                    .font(TypeScale.caption).foregroundStyle(PelorusTheme.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private func window(_ title: LocalizedStringKey, _ reading: QuotaReading?) -> some View {
        if let reading {
            VStack(alignment: .leading, spacing: Space.xs) {
                HStack {
                    Text(title).foregroundStyle(PelorusTheme.subtle)
                    Spacer()
                    Text(verbatim: "\(Int(reading.usedPercent.rounded()))%").monospacedDigit()
                        .foregroundStyle(Self.color(reading.usedPercent))
                }
                ProgressView(value: min(1, max(0, reading.usedPercent / 100)))
                    .tint(reading.usedPercent < 75 ? PelorusTheme.accent : Self.color(reading.usedPercent))
                if let resets = reading.resetsAt {
                    Text("重置于 \(ModelUsageBridge.formatClock(epochMs: resets))")
                        .font(TypeScale.caption).foregroundStyle(PelorusTheme.tertiary)
                }
            }
            .font(.callout)
        }
    }
}
