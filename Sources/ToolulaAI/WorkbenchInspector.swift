import SwiftUI
import ToolulaCore

/// Claude Desktop × Orca right utility drawer:
/// opens either as a serene action launcher (Changes, Browser, Files, Terminal, Runtime) or the active drawer panel.
struct WorkbenchInspector: View {
    @ObservedObject var workbench: WorkbenchState
    @ObservedObject var fleet = FleetOrchestrator.shared
    @EnvironmentObject var chat: ChatStore
    @ObservedObject var models = ModelManager.shared
    @ObservedObject var sysInfo = SystemInfo.shared
    @ObservedObject var broker = MemoryBroker.shared
    @ObservedObject var memory = MemoryStore.shared
    @ObservedObject var skills = SkillStore.shared
    @ObservedObject var usageBridge = ModelUsageBridge.shared
    @ObservedObject var daemon = DaemonBridge.shared

    @State private var commentDraft = ""
    @State private var projectNotesText = ""

    var body: some View {
        VStack(spacing: 0) {
            inspectorHeader
            if workbench.inspectorPanel == .usage {
                Divider().hidden().overlay(PelorusTheme.border)
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        usageSection(workbench.selectedWorktree)
                    }
                    .padding(16)
                }
                .onAppear {
                    if usageBridge.snapshot == nil && !usageBridge.isScanning {
                        usageBridge.refresh(force: false)
                    }
                }
            } else if let wt = workbench.selectedWorktree {
                if let active = workbench.inspectorPanel {
                    Divider().hidden().overlay(PelorusTheme.border)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            switch active {
                            case .fleet:
                                fleetDrawerSection
                            case .changes:
                                changesSection(wt)
                            case .browser:
                                browserSection(wt)
                            case .files:
                                filesSection(wt)
                            case .terminal:
                                terminalSection(wt)
                            case .usage:
                                usageSection(wt)
                            case .runtime:
                                runtimeSection(wt)
                            case .context:
                                contextSection(wt)
                            }
                        }
                        .padding(16)
                    }
                    .onAppear { syncDrafts(wt) }
                    .onChange(of: wt.id) { _, _ in syncDrafts(wt) }
                } else {
                    utilityLauncher(wt)
                }
            } else {
                Spacer()
                Text("未选择工作区")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
            }
        }
        .ignoresSafeArea(.container, edges: .top)
        .frame(minWidth: 216, idealWidth: 240, maxWidth: 320)
        .background(PelorusTheme.canvas)
    }

    // MARK: - Aligned 44pt Header

    private var inspectorHeader: some View {
        let quickTabs: [WorkbenchState.InspectorTab] = [.changes, .files, .terminal, .browser, .usage, .context]
        return GeometryReader { proxy in
            let count = max(1, Int((proxy.size.width - 92) / 30))
            let visible = WorkspaceLayout.inspectorItems(quickTabs, selected: workbench.inspectorPanel, capacity: count)
            HStack(spacing: 4) {
                ForEach(visible) { tab in
                    let isSelected = workbench.inspectorPanel == tab
                    Button {
                        withAnimation(.easeOut(duration: 0.12)) {
                            workbench.inspectorPanel = (isSelected ? nil : tab)
                        }
                    } label: {
                        Image(systemName: tab.icon)
                            .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                            .foregroundStyle(isSelected ? .primary : .secondary)
                            .frame(width: 26, height: 24)
                            .background(isSelected ? PelorusTheme.navSelected : .clear, in: RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                    .accessibilityLabel(Text(tab.rawValue.locKey))
                    .help(Text(tab.rawValue.locKey))
                }

                Menu {
                    ForEach(WorkbenchState.InspectorTab.allCases) { tab in
                        Button {
                            workbench.openInspector(tab)
                        } label: {
                            Label(tab.rawValue.locKey, systemImage: tab.icon)
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 24)
                }
                .menuStyle(.borderlessButton).tint(PelorusTheme.ink)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel(Text("打开检查器面板"))
                .help(Text("打开检查器面板"))

                Spacer(minLength: 4)

                Button { workbench.toggleInspector() } label: {
                    Image(systemName: "sidebar.right")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .accessibilityLabel(Text("隐藏右侧检查器"))
                .help(Text("隐藏右侧检查器"))
            }
            .padding(.horizontal, 12)
            .frame(height: 32)
        }
        .frame(height: 32)
        .padding(.bottom, 6)
    }

    // MARK: - Glanceable Workspace Cockpit & Utility Launcher

    private func utilityLauncher(_ wt: WorktreeRecord) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            // 1. Active Worktree Summary Card
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: wt.isMain ? "house" : "arrow.triangle.branch")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(PelorusTheme.accentText)
                    Text(verbatim: wt.branch ?? wt.displayName ?? wt.name)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                    Spacer()
                    Menu {
                        ForEach(WorkspaceStatus.allCases, id: \.self) { st in
                            Button(st.displayTitle) { workbench.setWorktreeStatus(wt, status: st) }
                        }
                    } label: {
                        Text(verbatim: wt.status.displayTitle)
                            .font(.system(size: 10, weight: .medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(PelorusTheme.surfaceMuted, in: Capsule())
                            .foregroundStyle(.secondary)
                    }
                    .menuStyle(.borderlessButton).tint(PelorusTheme.ink)
                    .fixedSize()
                }

                HStack(spacing: 8) {
                    Text(workbench.changedFiles.isEmpty ? "工作区干净" : "\(workbench.changedFiles.count) 个文件有改动")
                        .font(.caption2)
                        .foregroundStyle(workbench.changedFiles.isEmpty ? Color.secondary : PelorusTheme.accentText)
                    if let port = workbench.listeningPorts.first {
                        Text(verbatim: "· :\(port.port)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(PelorusTheme.live)
                    }
                }

                if wt.parentWorktreeId != nil {
                    HStack(spacing: 6) {
                        Button("查看 Diff") {
                            workbench.openInspector(.changes)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)

                        Button("采纳合并") {
                            if let outcome = try? CoreBridge.shared.workspaces?.mergeWorktree(
                                sourceSelector: "id:\(wt.id)",
                                targetSelector: nil,
                                commitMessage: "Adopt \(wt.displayName ?? wt.name)",
                                removeSourceAfterMerge: false
                            ) {
                                workbench.setWorktreeStatus(wt, status: .done)
                                workbench.selectedWorktreeId = outcome.targetWorktreeId
                                workbench.reload(chat: chat)
                            }
                        }
                        .buttonStyle(.pelorusPrimary)
                        .tint(PelorusTheme.accent)
                        .controlSize(.mini)
                    }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .pelorusCard(elevated: true, cornerRadius: 10)
            .padding(.horizontal, 12)
            .padding(.top, 8)

            // 2. Live Needs-You Gate Alert (only when blockers wait)
            if fleet.unresolvedMailboxCount > 0 {
                Button {
                    workbench.showFleetBoard = true
                } label: {
                    HStack(spacing: 8) {
                        Circle().fill(PelorusTheme.accent).frame(width: 7, height: 7)
                        Text("等待确认 (\(String(fleet.unresolvedMailboxCount)))")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                        Spacer()
                        Image(systemName: "arrow.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(PelorusTheme.accentText)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(PelorusTheme.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(PelorusTheme.accent.opacity(0.30)))
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 12)
            }

            // 3. Inspection & Tools List
            VStack(alignment: .leading, spacing: 2) {
                ForEach(WorkbenchState.InspectorTab.launcherItems) { tab in
                    LauncherRow(
                        icon: tab.icon,
                        title: tab.rawValue.locKey,
                        shortcut: tab.shortcutHint,
                        badge: launcherBadge(for: tab)
                    ) {
                        workbench.openInspector(tab)
                    }
                }
            }
            .padding(.horizontal, 12)

            Spacer(minLength: 8)

            // 4. Compact Engine & Memory Strip
            Divider().hidden().overlay(PelorusTheme.border)
            Button {
                workbench.openInspector(.usage)
            } label: {
                HStack(spacing: 8) {
                    Circle()
                        .fill(models.online ? PelorusTheme.live : .secondary)
                        .frame(width: 7, height: 7)
                    Text(verbatim: models.localChatModels.first(where: { $0.id == models.chatModel })?.displayName ?? "Orkyn AI")
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                    Spacer()
                    Text(verbatim: "⇧⌘M")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .accessibilityLabel(Text("模型与内存"))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func launcherBadge(for tab: WorkbenchState.InspectorTab) -> String? {
        switch tab {
        case .fleet:
            let c = fleet.activeWorkersCount + fleet.unresolvedMailboxCount
            return c > 0 ? "\(c)" : nil
        case .changes:
            return workbench.changedFiles.isEmpty ? nil : "\(workbench.changedFiles.count)"
        case .terminal:
            return workbench.terminals.isEmpty ? nil : "\(workbench.terminals.count)"
        case .runtime:
            return workbench.listeningPorts.isEmpty ? nil : "\(workbench.listeningPorts.count)"
        default:
            return nil
        }
    }

    @ViewBuilder
    private var fleetDrawerSection: some View {
        HStack {
            Text("分配台与收件箱")
                .font(PelorusTheme.editorialFont(size: 16, weight: .semibold))
            Spacer()
            Button("打开总面板") {
                workbench.showFleetBoard = true
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }

        let openMail = fleet.mailbox.filter { !$0.resolved }
        if !openMail.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("需要确认 (\(openMail.count))")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(PelorusTheme.accentText)
                ForEach(openMail) { msg in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(verbatim: "\(msg.fromName)：\(msg.title)")
                            .font(.callout.weight(.medium))
                        Text(verbatim: msg.body)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(3)
                        HStack(spacing: 6) {
                            Button("允许") { fleet.resolveMailbox(msg, approve: true, chat: chat) }
                                .buttonStyle(.pelorusPrimary)
                                .tint(PelorusTheme.accent)
                                .controlSize(.mini)
                            Button("拒绝") { fleet.resolveMailbox(msg, approve: false, chat: chat) }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .pelorusCard(elevated: true, cornerRadius: 10)
                }
            }
        }

        VStack(alignment: .leading, spacing: 6) {
            Text("并行 Workers (\(fleet.workers.count))")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            if fleet.workers.isEmpty {
                Text("暂无运行中的多 Agent 任务")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .pelorusCard(elevated: true, cornerRadius: 10)
            } else {
                ForEach(fleet.workers.prefix(12)) { w in
                    Button {
                        workbench.selectedWorktreeId = w.worktreeId
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: "\(w.role) · \(w.runner.displayName)")
                                    .font(.caption.weight(.medium))
                                Text(verbatim: "+\(w.additions) -\(w.deletions) · \(w.changedFileCount) files")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(verbatim: w.status.rawValue)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .padding(8)
                        .pelorusCard(elevated: true, cornerRadius: 10)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func syncDrafts(_ wt: WorktreeRecord) {
        commentDraft = wt.comment ?? ""
        let directory = URL(fileURLWithPath: wt.path)
        projectNotesText = ["ORKYN.md", "PELORUS.md", "TOOLULA.md"].lazy.compactMap {
            try? String(contentsOf: directory.appendingPathComponent($0), encoding: .utf8)
        }.first ?? ""
    }

    // MARK: - Changes (⇧⌘D)

    @ViewBuilder
    private func changesSection(_ wt: WorktreeRecord) -> some View {
        HStack {
            Text("更改")
                .font(PelorusTheme.editorialFont(size: 16, weight: .semibold))
            Spacer()
            Button {
                workbench.gitRevision = UUID()
                workbench.refreshRuntimeMetrics()
            } label: { Image(systemName: "arrow.clockwise").font(.caption) }
                .buttonStyle(.plain).accessibilityLabel(Text("刷新变更"))
        }

        if workbench.projects.first(where: { $0.id == wt.projectId })?.kind == .git {
            GitChangesView(tree: wt, workbench: workbench).id(wt.id)
            Button { workbench.openGitHub() } label: {
                HStack {
                    Label("GitHub", systemImage: "point.3.connected.trianglepath.dotted")
                    Spacer()
                    Text(verbatim: "PR · Issues · CI").font(.caption).foregroundStyle(.secondary)
                    Image(systemName: "chevron.right").font(.caption2)
                }.padding(8).background(PelorusTheme.surface, in: RoundedRectangle(cornerRadius: 10))
            }.buttonStyle(.plain)
        }

        VStack(alignment: .leading, spacing: Space.s) {
            HStack {
                Text("工作区信息").font(TypeScale.caption.weight(.semibold)).foregroundStyle(PelorusTheme.subtle)
                Spacer()
                Picker("状态", selection: Binding(
                    get: { wt.status },
                    set: { workbench.setWorktreeStatus(wt, status: $0) }
                )) {
                    ForEach(WorkspaceStatus.allCases, id: \.self) { st in
                        Text(verbatim: st.displayTitle).tag(st)
                    }
                }
                .labelsHidden().fixedSize().controlSize(.small)
            }
            TextField("记录当前进度或待办…", text: $commentDraft, axis: .vertical)
                .lineLimit(1...4)
                .textFieldStyle(.plain)
                .font(.callout)
                .padding(Space.s)
                .background(PelorusTheme.canvas, in: RoundedRectangle(cornerRadius: Radius.control))
                .onSubmit { workbench.setWorktreeComment(wt, comment: commentDraft) }
        }
        .padding(Space.m)
        .pelorusCard(elevated: false)

    }

    // MARK: - Browser (⇧⌘B)

    @ViewBuilder
    private func browserSection(_ wt: WorktreeRecord) -> some View {
        HStack {
            Text("浏览器")
                .font(PelorusTheme.editorialFont(size: 16, weight: .semibold))
            Spacer()
            Button("新建标签打开") {
                workbench.openBrowserTab()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }

        VStack(alignment: .leading, spacing: 6) {
            Text("本地监听服务 (\(workbench.listeningPorts.count))")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            if workbench.listeningPorts.isEmpty {
                Text("暂未检测到本地服务端口")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .pelorusCard(elevated: true, cornerRadius: 10)
            } else {
                ForEach(workbench.listeningPorts) { port in
                    Button {
                        workbench.openBrowserTab(url: "http://127.0.0.1:\(port.port)")
                    } label: {
                        HStack {
                            Image(systemName: "globe").font(.caption).foregroundStyle(PelorusTheme.accentText)
                            Text(verbatim: ":\(port.port)  \(port.processName)").font(.caption.monospaced())
                            Spacer()
                            Text("打开").font(.caption2).foregroundStyle(.secondary)
                        }
                        .padding(8)
                        .pelorusCard(elevated: true, cornerRadius: 10)
                    }
                    .buttonStyle(.plain)
                }
            }
        }

        VStack(alignment: .leading, spacing: 6) {
            Text("隔离配置文件 (\(workbench.browserProfiles.count))")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            ForEach(workbench.browserProfiles) { profile in
                Button {
                    workbench.openBrowserTab(profileId: profile.id)
                } label: {
                    HStack {
                        Image(systemName: "person.crop.circle").foregroundStyle(.secondary)
                        Text(verbatim: profile.name).font(.callout)
                        Spacer()
                        Image(systemName: "arrow.up.right").font(.caption2).foregroundStyle(.tertiary)
                    }
                    .padding(8)
                    .pelorusCard(elevated: true, cornerRadius: 10)
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - Files & Project Notes (⇧⌘F)

    @ViewBuilder
    private func filesSection(_ wt: WorktreeRecord) -> some View {
        WorktreeExplorer(worktree: wt, workbench: workbench).id(wt.id)
        DisclosureGroup("项目约定与记忆") {
            contextSection(wt)
        }
        .font(.callout)
    }

    // MARK: - Terminal (⌘J)

    @ViewBuilder
    private func terminalSection(_ wt: WorktreeRecord) -> some View {
        HStack {
            Text("终端")
                .font(PelorusTheme.editorialFont(size: 16, weight: .semibold))
            Spacer()
            Button {
                workbench.openNewTerminal()
            } label: {
                Label("新建终端", systemImage: "plus")
                    .font(.caption)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }

        if let first = workbench.terminals.first {
            TerminalPaneView(handle: first.handle, worktree: wt, workbench: workbench)
                .frame(height: 320)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(PelorusTheme.border))
        } else {
            Text("当前没有运行中的终端")
                .font(.caption)
                .foregroundStyle(.secondary)
        }

        runtimeSection(wt)
    }

    // MARK: - Orca model usage + Local Memory (⇧⌘M)

    @ViewBuilder
    private func usageSection(_ wt: WorktreeRecord?) -> some View {
        let data = usageBridge.snapshot
        let hasActiveLimit = data?.rateLimits.contains(where: \.active) ?? false

        // Header: Clean full-width title row + controls row so badges/interval never clip at 240pt
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("Orca model usage")
                    .font(PelorusTheme.editorialFont(size: 15, weight: .semibold))
                    .lineLimit(1)
                Spacer(minLength: 4)
                HStack(spacing: 4) {
                    Circle()
                        .fill(hasActiveLimit ? PelorusTheme.danger : (usageBridge.isScanning ? PelorusTheme.accent : PelorusTheme.live))
                        .frame(width: 6, height: 6)
                    Text(hasActiveLimit ? "Rate Limited" : (usageBridge.isScanning ? "Scanning" : "Live"))
                        .font(.caption2.weight(.semibold))
                        .fixedSize()
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(PelorusTheme.surfaceMuted, in: Capsule())
                .fixedSize()
            }

            HStack(spacing: 6) {
                if let data {
                    Text(verbatim: "\(ModelUsageBridge.formatRelative(epochMs: data.scannedAt)) · \(data.scanDurationMs)ms")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    Text("扫描本机 Agent 会话日志")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Button {
                    usageBridge.setIncludeCache(!usageBridge.includeCacheInTotal)
                } label: {
                    Text(usageBridge.includeCacheInTotal ? "含缓存" : "纯输入输出")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(PelorusTheme.surfaceMuted, in: Capsule())
                        .fixedSize()
                }
                .buttonStyle(.plain)
                .help(Text("切换是否将 Cache Read / Cache Creation 计入总 Token"))

                Menu {
                    ForEach([(0, "Manual"), (15, "15s"), (30, "30s"), (60, "60s"), (300, "5m")], id: \.0) { sec, label in
                        Button {
                            usageBridge.setRefreshInterval(sec)
                        } label: {
                            HStack {
                                Text(label)
                                if usageBridge.refreshIntervalSec == sec {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(usageIntervalLabel(usageBridge.refreshIntervalSec))
                            .font(.caption2.monospacedDigit())
                        Image(systemName: "chevron.down")
                            .font(.system(size: 10))
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .background(PelorusTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: 6))
                }
                .menuStyle(.borderlessButton).tint(PelorusTheme.ink)
                .fixedSize()
                .accessibilityLabel(Text("自动刷新周期"))

                Button {
                    usageBridge.refresh(force: true)
                    workbench.refreshRuntimeMetrics()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .disabled(usageBridge.isScanning)
                .accessibilityLabel(Text("刷新模型用量"))
                .help(Text("刷新模型用量"))
            }
        }

        if let err = usageBridge.errorMessage, !err.isEmpty {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(PelorusTheme.amber)
                Text(verbatim: err)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .pelorusCard(elevated: true, cornerRadius: 10)
        }

        // Active Rate-Limit Banner
        if let activeLimit = data?.rateLimits.first(where: \.active) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.octagon.fill")
                        .font(.caption)
                        .foregroundStyle(PelorusTheme.danger)
                    Text(verbatim: activeLimit.agentLabel)
                        .font(.caption.weight(.semibold))
                    Spacer()
                    if let resets = activeLimit.resetsAt {
                        Text(verbatim: "Resets \(ModelUsageBridge.formatClock(epochMs: resets))")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                Text(verbatim: activeLimit.message)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(PelorusTheme.danger.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(PelorusTheme.danger.opacity(0.22), lineWidth: 1))
        }

        // Headline 5h + Today Cards
        if let data {
            let withCache = usageBridge.includeCacheInTotal
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                MetricCard(
                    title: "Last 5h",
                    value: ModelUsageBridge.formatCompact(data.totals.last5h.tokens.total(includingCache: withCache)),
                    subtitle: "\(data.totals.last5h.requests) req · \(data.totals.last5h.sessions) sess"
                )
                MetricCard(
                    title: "Today",
                    value: ModelUsageBridge.formatCompact(data.totals.today.tokens.total(includingCache: withCache)),
                    subtitle: "\(data.totals.today.requests) req · \(data.totals.today.sessions) sess"
                )
            }

            // Segmented Tabs: Models | Agents | Limits & Links
            HStack(spacing: 4) {
                ForEach(ModelUsageBridge.UsageSubTab.allCases) { tab in
                    let active = usageBridge.activeSubTab == tab
                    Button {
                        usageBridge.activeSubTab = tab
                    } label: {
                        Text(verbatim: tab.rawValue)
                            .font(.caption2.weight(active ? .semibold : .regular))
                            .foregroundStyle(active ? .primary : .secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 4)
                            .background(active ? PelorusTheme.surface : .clear, in: RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(4)
            .background(PelorusTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: 10))

            switch usageBridge.activeSubTab {
            case .models:
                modelsUsageTab(data)
            case .agents:
                agentsUsageTab(data)
            case .limits:
                limitsUsageTab(data)
            }
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Text(usageBridge.isScanning ? "正在扫描本机会话日志..." : "暂无模型用量记录")
                    .font(.caption.weight(.medium))
                Text("支持 Claude Code、Orca / Antigravity、Gemini CLI 与 Codex 本地日志统计。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .pelorusCard(elevated: true, cornerRadius: 10)

            pluginAdapterCard
        }

        // Compact Orkyn Native Hardware & Resident Models
        VStack(alignment: .leading, spacing: 6) {
            Text("本机内存与常驻模型")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            HStack(spacing: 8) {
                MetricCard(
                    title: "统一内存",
                    value: "\(Int(sysInfo.usedGB.rounded())) GB",
                    subtitle: "共 \(Int(sysInfo.totalGB.rounded())) GB"
                )
                MetricCard(
                    title: "常驻模型",
                    value: "\(broker.residents.count)",
                    subtitle: models.online ? "引擎在线" : "引擎待机"
                )
            }

            if broker.residents.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: models.model(models.chatModel)?.displayName ?? models.chatModel)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                    Text(models.online ? "已就绪 · 等待请求" : "按需自动加载")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .pelorusCard(elevated: true, cornerRadius: 10)
            } else {
                ForEach(broker.residents) { res in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: res.name)
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                            Text(verbatim: res.kind)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(verbatim: String(format: "%.1f GB", res.gb))
                            .font(.caption2.monospacedDigit().weight(.medium))
                    }
                    .padding(8)
                    .pelorusCard(elevated: true, cornerRadius: 10)
                }
            }
        }
    }

    private func usageIntervalLabel(_ sec: Int) -> String {
        switch sec {
        case 0: return "Manual"
        case 300: return "5m"
        default: return "\(sec)s"
        }
    }

    @ViewBuilder
    private func modelsUsageTab(_ data: UsageSnapshot) -> some View {
        let rows = usageBridge.sortedModels
        let withCache = usageBridge.includeCacheInTotal

        if rows.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("近 5 小时或今日尚无模型用量")
                    .font(.caption.weight(.medium))
                Text("使用 Claude Code、Codex、Gemini 或 Antigravity 后将自动汇总。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .pelorusCard(elevated: true, cornerRadius: 10)
        } else {
            // Sort strip
            HStack(spacing: 6) {
                Text("Model")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                ForEach([
                    (ModelUsageBridge.ModelSortField.tokens5h, "5h"),
                    (.tokensToday, "Today"),
                    (.model, "A-Z")
                ], id: \.0) { field, label in
                    let active = usageBridge.sortField == field
                    Button {
                        if usageBridge.sortField == field {
                            usageBridge.sortAscending.toggle()
                        } else {
                            usageBridge.sortField = field
                            usageBridge.sortAscending = (field == .model)
                        }
                    } label: {
                        HStack(spacing: 2) {
                            Text(verbatim: label)
                            if active {
                                Image(systemName: usageBridge.sortAscending ? "arrow.up" : "arrow.down")
                                    .font(.system(size: 10))
                            }
                        }
                        .font(.caption2)
                        .foregroundStyle(active ? .primary : .secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 4)

            VStack(spacing: 4) {
                ForEach(rows) { entry in
                    let selected = usageBridge.selectedModelKey == entry.key
                    VStack(alignment: .leading, spacing: 6) {
                        Button {
                            usageBridge.selectedModelKey = selected ? nil : entry.key
                        } label: {
                            HStack(spacing: 6) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(verbatim: entry.model)
                                        .font(.caption.weight(.medium))
                                        .lineLimit(1)
                                    Text(verbatim: entry.agentLabel)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 4)
                                VStack(alignment: .trailing, spacing: 2) {
                                    Text(verbatim: ModelUsageBridge.formatCompact(entry.last5h.tokens.total(includingCache: withCache)))
                                        .font(.caption.monospacedDigit().weight(.medium))
                                    Text(verbatim: "Today \(ModelUsageBridge.formatCompact(entry.today.tokens.total(includingCache: withCache)))")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .buttonStyle(.plain)

                        if selected {
                            Divider().hidden().overlay(PelorusTheme.border)
                            let t = entry.today.tokens
                            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 4) {
                                tokenDetailRow("Input", t.input)
                                tokenDetailRow("Output", t.output)
                                tokenDetailRow("Cache Read", t.cacheRead)
                                tokenDetailRow("Cache Create", t.cacheCreation)
                            }
                        }
                    }
                    .padding(8)
                    .pelorusCard(elevated: true, cornerRadius: 10)
                }
            }
        }
    }

    @ViewBuilder
    private func tokenDetailRow(_ label: String, _ value: Int) -> some View {
        HStack {
            Text(verbatim: label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Spacer()
            Text(verbatim: ModelUsageBridge.formatExact(value))
                .font(.caption2.monospacedDigit().weight(.medium))
        }
    }

    @ViewBuilder
    private func agentsUsageTab(_ data: UsageSnapshot) -> some View {
        let withCache = usageBridge.includeCacheInTotal
        VStack(spacing: 6) {
            ForEach(data.agents) { agent in
                let badge = agentStatusBadge(agent)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(verbatim: agent.label)
                            .font(.caption.weight(.semibold))
                        Spacer()
                        Text(verbatim: badge.text)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(badge.color)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(badge.color.opacity(0.12), in: Capsule())
                    }
                    HStack(spacing: 8) {
                        Text(verbatim: "5h \(ModelUsageBridge.formatCompact(agent.last5h.tokens.total(includingCache: withCache)))")
                        Text(verbatim: "Today \(ModelUsageBridge.formatCompact(agent.today.tokens.total(includingCache: withCache)))")
                        Spacer()
                        Text(verbatim: "\(agent.totalSessionsSeen) sess")
                    }
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)

                    if let note = agent.note {
                        Text(verbatim: note)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
                .padding(8)
                .pelorusCard(elevated: true, cornerRadius: 10)
            }
        }
    }

    private func agentStatusBadge(_ agent: AgentSourceSummary) -> (text: String, color: Color) {
        if agent.activeRateLimit != nil { return ("Rate Limited", PelorusTheme.danger) }
        if !agent.available { return ("Not found", .secondary) }
        if agent.activeSessions > 0 || agent.last5h.requests > 0 { return ("Active", PelorusTheme.live) }
        if agent.today.requests > 0 { return ("Today", PelorusTheme.accentText) }
        return ("Idle", .secondary)
    }

    @ViewBuilder
    private func limitsUsageTab(_ data: UsageSnapshot) -> some View {
        // Quota Readings
        if !data.quotaReadings.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("Quota Readings")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                ForEach(data.quotaReadings) { q in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(verbatim: q.label)
                                .font(.caption2.weight(.medium))
                            Spacer()
                            Text(verbatim: "\(Int(q.usedPercent.rounded()))%")
                                .font(.caption2.monospacedDigit().weight(.semibold))
                        }
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                RoundedRectangle(cornerRadius: 2).fill(PelorusTheme.surfaceMuted)
                                RoundedRectangle(cornerRadius: 2)
                                    .fill(q.usedPercent >= 90 ? PelorusTheme.danger : (q.usedPercent >= 75 ? PelorusTheme.amber : PelorusTheme.accent))
                                    .frame(width: max(4, geo.size.width * min(1, max(0, q.usedPercent / 100.0))))
                            }
                        }
                        .frame(height: 4)
                        if let resets = q.resetsAt {
                            Text(verbatim: "Resets \(ModelUsageBridge.formatClock(epochMs: resets))")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .padding(8)
                    .pelorusCard(elevated: true, cornerRadius: 10)
                }
            }
        }

        // Orca Session Stats
        if let stats = data.orcaStats {
            VStack(alignment: .leading, spacing: 4) {
                Text("Orca Session Stats")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                HStack {
                    Text("Agents Spawned").font(.caption2).foregroundStyle(.secondary)
                    Spacer()
                    Text(verbatim: ModelUsageBridge.formatExact(stats.totalAgentsSpawned))
                        .font(.caption2.monospacedDigit().weight(.medium))
                }
                HStack {
                    Text("Agent Runtime").font(.caption2).foregroundStyle(.secondary)
                    Spacer()
                    Text(verbatim: ModelUsageBridge.formatDurationMs(stats.totalAgentTimeMs))
                        .font(.caption2.monospacedDigit().weight(.medium))
                }
            }
            .padding(8)
            .pelorusCard(elevated: true, cornerRadius: 10)
        }

        // Official Usage Links
        VStack(alignment: .leading, spacing: 6) {
            Text("Official Usage Pages")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            FlowUsageLinksRow()
        }
        .padding(8)
        .pelorusCard(elevated: true, cornerRadius: 10)

        pluginAdapterCard
    }

    @ViewBuilder
    private var pluginAdapterCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "puzzlepiece.extension")
                    .font(.caption)
                    .foregroundStyle(PelorusTheme.accentText)
                Text("Orca Plugin · model-usage")
                    .font(.caption.weight(.semibold))
                Spacer()
                Text(usageBridge.usingPluginWorker ? "Worker" : (usageBridge.installedPlugin == nil ? "Built-in" : "Paused"))
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(usageBridge.usingPluginWorker ? PelorusTheme.live : .secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(PelorusTheme.surfaceMuted, in: Capsule())
            }

            if let plugin = usageBridge.installedPlugin {
                Text(verbatim: "v\(plugin.manifest.version) · \(usageBridge.hasNodeRuntime ? "Node Worker Ready" : "Native Fallback")")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    Button(plugin.enabled ? "停用插件" : "启用插件") {
                        usageBridge.togglePluginEnabled()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)

                    Button("移除") {
                        usageBridge.removeInstalledPlugin()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            } else {
                Text("当前通过内置兼容扫描器提供一致统计，也可直接从 GitHub 安装官方 Worker 插件。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Button {
                    usageBridge.installOfficialPlugin()
                } label: {
                    if usageBridge.isInstallingPlugin {
                        Text("正在安装...")
                    } else {
                        Text("安装 orca-model-usage")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(usageBridge.isInstallingPlugin)
            }
        }
        .padding(8)
        .pelorusCard(elevated: true, cornerRadius: 10)
    }

    // MARK: - Runtime & Context Helpers

    @ViewBuilder
    private func runtimeSection(_ wt: WorktreeRecord) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("本地守护进程 (Daemon)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Circle()
                    .fill(daemon.isRunning ? PelorusTheme.live : .secondary)
                    .frame(width: 6, height: 6)
                Text(daemon.isRunning ? "Live" : "Offline")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 4) {
                if let desc = daemon.descriptor {
                    Text(verbatim: desc.baseURLString)
                        .font(.caption.monospaced().weight(.medium))
                    Text(verbatim: "SSE clients: \(daemon.sseClientCount) · Events: \(daemon.recentEvents.count)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } else {
                    Text("HTTP/SSE 服务未运行")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 6) {
                    if daemon.isRunning {
                        Button("复制地址") { daemon.copyEndpointURL() }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        Button("停止") { daemon.stop() }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                    } else {
                        Button("启动") { daemon.startIfNeeded() }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                    }
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .pelorusCard(elevated: true, cornerRadius: 10)
        }

        VStack(alignment: .leading, spacing: 6) {
            Text("终端 (\(workbench.terminals.count))")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            ForEach(workbench.terminals) { term in
                Button {
                    workbench.openTab(WorkspaceTab(title: term.title, kind: .terminal(handle: term.handle)))
                } label: {
                    HStack {
                        Circle().fill(term.running ? PelorusTheme.live : .secondary).frame(width: 6, height: 6)
                        Text(verbatim: term.title).font(.caption.monospaced())
                        Spacer()
                        Text(verbatim: "pid \(term.pid)").font(.caption2).foregroundStyle(.tertiary)
                    }
                    .padding(8)
                    .pelorusCard(elevated: true, cornerRadius: 10)
                }
                .buttonStyle(.plain)
            }
        }
    }

    @ViewBuilder
    private func contextSection(_ wt: WorktreeRecord) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("项目约定 (ORKYN.md)")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            TextEditor(text: $projectNotesText)
                .font(.caption.monospaced())
                .scrollContentBackground(.hidden)
                .frame(height: 120)
                .padding(6)
                .pelorusCard(elevated: true, cornerRadius: 10)
            Button("保存约定") {
                let url = URL(fileURLWithPath: wt.path).appendingPathComponent("ORKYN.md")
                try? projectNotesText.write(to: url, atomically: true, encoding: .utf8)
            }
            .controlSize(.small)
        }

        VStack(alignment: .leading, spacing: 4) {
            Text("长期记忆：\(memory.items.count) 条")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            ForEach(memory.items.prefix(4)) { item in
                Text(verbatim: "• \(item.text)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }

        VStack(alignment: .leading, spacing: 4) {
            Text("已启用技能：\(skills.skills.filter(\.enabled).count) 个")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            ForEach(skills.skills.filter(\.enabled).prefix(5)) { skill in
                Text(verbatim: "/\(skill.name)")
                    .font(.caption.monospaced())
                    .foregroundStyle(PelorusTheme.accentText)
            }
        }
    }
}

private struct LauncherRow: View {
    let icon: String
    let title: LocalizedStringKey
    let shortcut: String
    var badge: String? = nil
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                    .frame(width: 20)
                Text(title)
                    .font(.callout)
                    .foregroundStyle(.primary)
                if let badge {
                    Text(verbatim: badge)
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(PelorusTheme.accentText)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(PelorusTheme.accent.opacity(0.12), in: Capsule())
                }
                Spacer()
                if !shortcut.isEmpty {
                    Text(verbatim: shortcut)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(hover ? PelorusTheme.surfaceMuted : .clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .onHover { hover = $0 }
    }
}

private struct MetricCard: View {
    let title: LocalizedStringKey
    let value: String
    let subtitle: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(verbatim: value)
                .font(.title3.weight(.semibold))
                .monospacedDigit()
            Text(verbatim: subtitle)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .pelorusCard(elevated: true, cornerRadius: 10)
    }
}

private struct FlowUsageLinksRow: View {
    private let links: [(String, String)] = [
        ("Claude Usage", "https://claude.ai/settings/usage"),
        ("OpenAI / Codex", "https://chatgpt.com/codex/settings/usage"),
        ("Google AI Studio", "https://aistudio.google.com/usage")
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(links, id: \.1) { title, urlString in
                Button {
                    if let url = URL(string: urlString) {
                        NSWorkspace.shared.open(url)
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.up.right.square")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Text(verbatim: title)
                            .font(.caption2.weight(.medium))
                        Spacer()
                    }
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }
}
