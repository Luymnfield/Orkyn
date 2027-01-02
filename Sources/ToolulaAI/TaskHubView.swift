import SwiftUI
import ToolulaCore

/// Single-glance multi-agent task hub across projects: who is working, where it is stuck, and what to click next.
struct TaskHubView: View {
    @ObservedObject var workbench: WorkbenchState
    @ObservedObject private var fleet = FleetOrchestrator.shared
    @ObservedObject private var github = GitHubMonitor.shared
    @ObservedObject private var positions = PositionCenter.shared
    @EnvironmentObject var app: AppState
    @EnvironmentObject var automations: AutomationStore

    @State private var planning = false

    enum Mode: String, CaseIterable, Identifiable {
        case tasks, monitor, timeline, archived
        var id: String { rawValue }
        var title: String {
            switch self {
            case .tasks: return String(localized: "任务")
            case .monitor: return String(localized: "监控")
            case .archived: return String(localized: "已归档")
            case .timeline: return String(localized: "时间线")
            }
        }
    }

    @AppStorage("taskArchives") private var archive = Data()
    @State private var picking = false
    @State private var picked: Set<String> = []
    @State private var request: BatchRequest?
    @State private var mode: Mode = .tasks
    @State private var timelineCategory: TaskTimelineEvent.Category? = nil
    @State private var timelineSnapshot = TaskTimelineSnapshot(events: [], remaining: [])
    @State private var candidateCount = 0
    @State private var showCandidates = false
    @State private var showMemoryEditor = false

    @State private var filter: TaskHubFilter = .all
    @State private var kind: TaskHubKind = .all
    @State private var projectId: String? = nil
    @State private var query = ""
    @Environment(\.taskHub) private var snapshot
    @State private var actionError: String?
    @State private var selection: TaskHubItem.Source?

    private var activeProjectId: String? {
        if let projectId { return projectId }
        if workbench.projects.count == 1 { return workbench.projects.first?.id }
        return nil
    }

    var body: some View {
        let snap = TaskArchive.partition(snapshot, data: archive, archived: mode == .archived)
        let filtered = snap.filtered(filter: filter, kind: kind, projectId: projectId, query: query)

        let selected = filtered.first { $0.source == selection }
        GeometryReader { proxy in
            let narrow = proxy.size.width < 1020
            let compact = proxy.size.width < 880 || selected != nil
            ZStack(alignment: .trailing) {
                board(snap, filtered, compact: compact)
                    .padding(.trailing, selected != nil && !narrow ? 350 : 0)
                    .accessibilityHidden(narrow && selected != nil)
                    .allowsHitTesting(!narrow || selected == nil)
                if let selected {
                    TaskInspector(item: selected, close: { selection = nil }, perform: perform)
                        .id(selected.id)
                        .frame(width: narrow ? proxy.size.width : 350)
                        .overlay(alignment: .leading) { PelorusTheme.border.frame(width: 1) }
                }
            }
        }
        .onChange(of: filtered.map(\.id)) { _, visible in
            picked.formIntersection(visible)
            if let selection, !filtered.contains(where: { $0.source == selection }) { self.selection = nil }
        }
        .task {
            while !Task.isCancelled {
                positions.reload()
                try? await Task.sleep(for: .seconds(positions.working.isEmpty ? 15 : 4))
            }
        }
        .onAppear {
            fleet.reload()
            github.reloadRepairs()
            reloadTimelineAndCandidates()
            #if TOOLULA_SELFTEST
            if SelfTest.isActive {
                let args = CommandLine.arguments
                if args.contains("--task-hub-monitor") { mode = .monitor }
                if args.contains("--task-hub-batch") { picking = true; picked = Set(snap.items.map(\.id)) }
                if args.contains("--task-hub-timeline") { mode = .timeline }
                if args.contains("--task-hub-detail") { selection = snap.items.first { $0.bucket == .running }?.source }
                if args.contains("--task-hub-worker") { selection = snap.items.first { $0.kind == .fleet }?.source }
                if args.contains("--memory-candidates") { showCandidates = true }
            }
            #endif
        }
        .onChange(of: workbench.activeAgents.count) { _, _ in reloadTimelineAndCandidates() }
        .onChange(of: fleet.workers.count) { _, _ in reloadTimelineAndCandidates() }
        .onChange(of: projectId) { _, _ in reloadTimelineAndCandidates() }
        .onChange(of: mode) { _, next in
            selection = nil; picking = false; picked.removeAll()
            if next == .timeline { reloadTimelineAndCandidates() }
            if next == .archived { filter = .all }
        }
        .sheet(item: $request) { batch in
            VStack(alignment: .leading, spacing: 14) {
                HStack { Text(batch.operation.title).font(.headline); Text(verbatim: "× \(batch.entries.count)") }
                if batch.operation == .retry { Text("将重新提交失败的请求或重新执行验收检查，可能产生费用。") }
                if batch.operation == .pause { Text("暂停本地执行并保留工作区。已发出的远程请求可能继续计费。") }
                if batch.skipped > 0 { Text("跳过不适用的任务").foregroundStyle(.secondary) + Text(verbatim: " · \(batch.skipped)") }
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(batch.entries.map(\.0)) { item in
                            Text(verbatim: item.title + " · " + item.who).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }.frame(maxHeight: 180)
                HStack {
                    Spacer()
                    Button("取消") { request = nil }.keyboardShortcut(.cancelAction)
                    Button(batch.operation.title) {
                        guard let db = CoreBridge.shared.database else { return }
                        let failures = batch.execute(database: db, archive: &archive)
                        actionError = failures.isEmpty ? nil : failures.joined(separator: "\n")
                        request = nil; picked.removeAll()
                        workbench.reloadReviews(); fleet.reload()
                    }.buttonStyle(.pelorusPrimary)
                }
            }.padding(22).frame(width: 440)
        }
        .sheet(isPresented: $showCandidates) {
            if let pid = activeProjectId, let db = CoreBridge.shared.database {
                ProjectMemoryCandidatesSheet(projectId: pid, db: db) { _ in
                    reloadTimelineAndCandidates()
                }
            }
        }
        .sheet(isPresented: $showMemoryEditor) {
            if let pid = activeProjectId, let db = CoreBridge.shared.database {
                ProjectMemoryEditor(projectId: pid, db: db).id(pid)
            }
        }
    }

    private func board(_ snap: TaskHubSnapshot, _ filtered: [TaskHubItem], compact: Bool) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header(compact: compact)
                if positions.autonomyPaused {
                    autonomyPausedBanner
                }
                if let actionError {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(PelorusTheme.amber)
                        Text(verbatim: actionError)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("关闭") { self.actionError = nil }
                            .buttonStyle(.plain)
                            .font(.caption)
                    }
                    .padding(12)
                    .pelorusCard(elevated: true, cornerRadius: 10)
                }
                summaryStrip(snap)
                if mode == .tasks && filter == .all && kind == .all && projectId == nil && query.isEmpty {
                    TaskCenterView()
                }
                filterBar(compact: compact)
                if picking { batchBar(filtered) }
                if mode == .timeline {
                    timelineSection
                } else if mode == .monitor {
                    AgentMonitor(items: filtered, active: workbench.activeAgents) { selection = $0.source }
                } else if filtered.isEmpty {
                    emptyState(totalCount: snap.items.count)
                } else {
                    groupedList(filtered)
                }
            }
            .padding(compact ? 16 : 28)
            .frame(maxWidth: 1020)
            .frame(maxWidth: .infinity)
        }
        .background(PelorusTheme.canvas)
    }

    private func header(compact: Bool) -> some View {
        let layout = compact ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12)) : AnyLayout(HStackLayout(spacing: 14))
        return layout {
            HStack(spacing: 12) {
                PelorusMark(size: 34)
                VStack(alignment: .leading, spacing: 2) {
                    Text("任务")
                        .font(PelorusTheme.editorialFont(size: 26, weight: .semibold))
                    Text("跨项目一眼看清谁在做、卡在哪里，以及下一步操作。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            HStack(spacing: 8) {
                if activeProjectId != nil, candidateCount > 0 {
                    Button {
                        showCandidates = true
                    } label: {
                        Label("记忆候选 (\(String(candidateCount)))", systemImage: "sparkles")
                    }
                    .buttonStyle(.studioSoft)
                    .controlSize(.small)
                }
                if let pid = activeProjectId {
                    ProjectMemoryButton(projectId: pid)
                        .buttonStyle(.studioSoft)
                        .controlSize(.small)
                }
                if snapshot.pendingCount > 0 {
                    Button {
                        app.showRequests = true
                    } label: {
                        Label("待处理 (\(String(snapshot.pendingCount)))", systemImage: "tray.full")
                    }
                    .buttonStyle(.studioSoft)
                    .controlSize(.small)
                }
                Menu {
                    Button("单个助手") {
                        if workbench.selectedWorktree != nil || workbench.pickAndAddProject() { workbench.start() }
                    }
                    Button("多助手分工") { workbench.board = .fleet }
                    Button("AI 总管") { planning = true }
                    Button("分配给 AI 团队") { app.openTeam() }
                    Divider()
                    Button("新建自动化") {
                        app.section = .automation
                        automations.add()
                    }
                } label: {
                    Label("新建任务", systemImage: "plus")
                }.menuStyle(.button).buttonStyle(.pelorusPrimary)
                    .sheet(isPresented: $planning) { TeamPlanner() }
            }
        }
    }

    private var autonomyPausedBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "pause.circle.fill")
                .foregroundStyle(PelorusTheme.amber)
            VStack(alignment: .leading, spacing: 2) {
                Text("全局自治已暂停")
                    .font(.callout.weight(.semibold))
                Text("后台自动任务与故障自动接管已停止，恢复后继续调度。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("前往恢复") {
                workbench.board = .team(.positions)
            }
            .buttonStyle(.studioSoft)
            .controlSize(.small)
        }
        .padding(14)
        .background(PelorusTheme.amber.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(PelorusTheme.amber.opacity(0.32)))
    }

    private func summaryStrip(_ snap: TaskHubSnapshot) -> some View {
        let needsYou = summaryCard(.needsYou, count: snap.counts[.needsYou, default: 0], hint: "审批 · 故障 · 冲突", dot: PelorusTheme.amber, pulse: false)
        let waiting = summaryCard(.waiting, count: snap.counts[.waiting, default: 0], hint: "余额 · 排队 · 前置", dot: .secondary, pulse: false)
        let running = summaryCard(.running, count: snap.counts[.running, default: 0], hint: "正在执行的任务", dot: PelorusTheme.live, pulse: true)
        let done = summaryCard(.done, count: snap.counts[.done, default: 0], hint: "待验收 · 已合并", dot: PelorusTheme.accentText, pulse: false)
        // Always a full row of four, or two rows of two.
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) { needsYou; waiting; running; done }
            VStack(spacing: 10) {
                HStack(spacing: 10) { needsYou; waiting }
                HStack(spacing: 10) { running; done }
            }
        }
    }

    private func summaryCard(_ target: TaskHubFilter, count: Int, hint: LocalizedStringKey, dot: Color, pulse: Bool) -> some View {
        let selected = filter == target
        return Button {
            filter = selected ? .all : target
            if mode == .timeline { mode = .tasks }
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    StatusDot(color: count > 0 ? dot : .secondary.opacity(0.35), size: 7, pulsing: pulse && count > 0)
                    Text(verbatim: target.title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(selected ? PelorusTheme.accentText : .secondary)
                    Spacer()
                }
                Text(verbatim: "\(count)")
                    .font(.system(size: 26, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(PelorusTheme.ink)
                Text(hint)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(14)
            .frame(minWidth: 150, maxWidth: .infinity, alignment: .leading)
            .background(selected ? PelorusTheme.accent.opacity(0.08) : PelorusTheme.surface, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(selected ? PelorusTheme.accent : PelorusTheme.border, lineWidth: selected ? 1.5 : 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func filterBar(compact: Bool) -> some View {
        HStack(spacing: 10) {
            Picker("视图", selection: $mode) {
                ForEach(Mode.allCases) { option in
                    Text(verbatim: option.title).tag(option)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .frame(maxWidth: 250)

            if mode != .timeline {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("搜索任务、角色、助手或分支…", text: $query)
                        .textFieldStyle(.plain)
                        .font(.callout)
                    if !query.isEmpty {
                        Button { query = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text("清空搜索"))
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(PelorusTheme.surface, in: RoundedRectangle(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).stroke(PelorusTheme.border))
            } else {
                Picker("事件分类", selection: $timelineCategory) {
                    Text("全部事件").tag(nil as TaskTimelineEvent.Category?)
                    Text("接管与中断").tag(Optional(TaskTimelineEvent.Category.handoff))
                    Text("进度与交接").tag(Optional(TaskTimelineEvent.Category.progress))
                    Text("验收与记忆").tag(Optional(TaskTimelineEvent.Category.quality))
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(maxWidth: 320)
                Spacer()
            }

            if workbench.projects.count > 1 {
                Picker("项目", selection: $projectId) {
                    Text("全部项目").tag(nil as String?)
                    ForEach(workbench.projects) { project in
                        Text(verbatim: project.name).tag(Optional(project.id))
                    }
                }
                .labelsHidden()
                .controlSize(.small)
                .frame(maxWidth: 160)
            }

            if mode != .timeline {
                if mode != .monitor {
                    Button(picking ? "完成" : "多选") {
                        picking.toggle(); picked.removeAll(); selection = nil
                    }.buttonStyle(.studioSoft).controlSize(.small)
                }
                let types = Picker("类型", selection: $kind) {
                    ForEach(TaskHubKind.allCases) { option in
                        Text(verbatim: option.title).tag(option)
                    }
                }.labelsHidden()
                types.pickerStyle(.menu).frame(maxWidth: 96)

                if filter != .all || kind != .all || projectId != nil || !query.isEmpty {
                    Button("重置") {
                        filter = .all
                        kind = .all
                        projectId = nil
                        query = ""
                    }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .foregroundStyle(PelorusTheme.accentText)
                }
            } else {
                Button { reloadTimelineAndCandidates() } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.studioSoft)
                .controlSize(.small)
                .accessibilityLabel(Text("刷新时间线"))
                .help(Text("刷新时间线"))
            }
        }
    }

    private var timelineSection: some View {
        let events = timelineSnapshot.events.filter { event in
            if let timelineCategory, event.category != timelineCategory { return false }
            return true
        }
        return VStack(alignment: .leading, spacing: 14) {
            if !timelineSnapshot.remaining.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("尚未完成的计划")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                    VStack(spacing: 8) {
                        ForEach(timelineSnapshot.remaining) { item in
                            HStack(spacing: 10) {
                                Text(verbatim: item.title)
                                    .font(.callout.weight(.semibold))
                                    .lineLimit(1)
                                Text(verbatim: "\(item.doneCount)/\(item.totalCount)")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(PelorusTheme.accentText)
                                Text(verbatim: "剩余：" + item.pendingRoles.joined(separator: " · "))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                Spacer()
                                Button("打开分配台") {
                                    if fleet.runs.contains(where: { $0.id == item.runId }) {
                                        fleet.selectedRunId = item.runId
                                    }
                                    workbench.board = .fleet
                                }
                                .buttonStyle(.studioSoft)
                                .controlSize(.small)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                            .background(PelorusTheme.surface, in: RoundedRectangle(cornerRadius: 10))
                            .overlay(RoundedRectangle(cornerRadius: 10).stroke(PelorusTheme.border))
                        }
                    }
                }
            }

            if events.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "clock.arrow.circlepath").font(.title2).foregroundStyle(.secondary)
                    Text("暂无时间线记录").font(.callout.weight(.medium))
                    Text("计划启动、进度变化、故障接管、交接记录和验收结果会按时间顺序汇总在这里。")
                        .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                .padding(32)
                .frame(maxWidth: .infinity)
                .background(PelorusTheme.surface, in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(PelorusTheme.border))
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(events.enumerated()), id: \.element.id) { index, event in
                        if index > 0 {
                            PaneLine().padding(.leading, 42)
                        }
                        TimelineEventRow(event: event) { target in openTimelineTarget(target) }
                    }
                }
                .background(PelorusTheme.surface, in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(PelorusTheme.border))
            }
        }
    }

    private func openTimelineTarget(_ target: TaskTimelineEvent.Target) {
        switch target {
        case .session(let treeId, let provider, let sid):
            workbench.navigate(.session(treeId, provider, sid), app: app)
        case .fleet(let runId):
            if fleet.runs.contains(where: { $0.id == runId }) { fleet.selectedRunId = runId }
            workbench.board = .fleet
        case .bot(let runId):
            workbench.navigate(.bot(runId), app: app)
        case .workspace(let treeId):
            workbench.navigate(.checkout(treeId), app: app)
        case .memory(let pid):
            projectId = pid
            showMemoryEditor = true
        case .requests:
            app.showRequests = true
        }
    }

    private func batchBar(_ items: [TaskHubItem]) -> some View {
        let chosen = items.filter { picked.contains($0.id) }
        let operations: [BatchOperation] = mode == .archived ? [.unarchive] : [.pause, .resume, .retry, .archive]
        return HStack {
            Button(chosen.count == items.count ? "取消全选" : "全选") {
                picked = chosen.count == items.count ? [] : Set(items.map(\.id))
            }
            Text(verbatim: "\(chosen.count) / \(items.count)").monospacedDigit().foregroundStyle(.secondary)
            Spacer()
            ForEach(operations) { operation in
                let batch = BatchRequest(operation, items: chosen, active: workbench.activeAgents, fleet: fleet)
                Button { request = batch } label: {
                    HStack { Text(operation.title); Text(verbatim: "\(batch.entries.count)").monospacedDigit() }
                }.disabled(batch.entries.isEmpty)
            }
        }.buttonStyle(.studioSoft).controlSize(.small)
    }

    private func groupedList(_ items: [TaskHubItem]) -> some View {
        let groups: [(TaskHubFilter, Color)] = [
            (.needsYou, PelorusTheme.amber),
            (.running, PelorusTheme.live),
            (.waiting, .secondary),
            (.done, PelorusTheme.accentText)
        ]
        return VStack(alignment: .leading, spacing: 18) {
            ForEach(groups, id: \.0.id) { bucket, color in
                let rows = items.filter { $0.bucket == bucket }
                if !rows.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 6) {
                            Circle().fill(color).frame(width: 7, height: 7)
                            Text(verbatim: bucket.title)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Text(verbatim: "\(rows.count)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.tertiary)
                            Spacer()
                        }
                        .padding(.horizontal, 4)

                        VStack(spacing: 0) {
                            ForEach(Array(rows.enumerated()), id: \.element.id) { index, item in
                                HStack(spacing: 0) {
                                    if picking {
                                        Toggle(item.title, isOn: Binding(get: { picked.contains(item.id) }, set: { on in
                                            if on { picked.insert(item.id) } else { picked.remove(item.id) }
                                        })).toggleStyle(.checkbox).labelsHidden().padding(.leading, 14)
                                    }
                                    TaskHubRow(item: item, perform: perform) {
                                        if picking {
                                            if !picked.insert(item.id).inserted { picked.remove(item.id) }
                                        } else { selection = item.source }
                                    }
                                }
                                .background { Rectangle().fill(selection == item.source || picked.contains(item.id) ? PelorusTheme.accent.opacity(0.09) : .clear) }
                                .overlay(alignment: .top) { if index > 0 { PaneLine().padding(.leading, 40) } }
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                        .background(PelorusTheme.surface, in: RoundedRectangle(cornerRadius: 12))
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(PelorusTheme.border))
                    }
                }
            }
        }
    }

    private func emptyState(totalCount: Int) -> some View {
        VStack(spacing: 10) {
            Image(systemName: totalCount == 0 ? "checklist" : "magnifyingglass")
                .font(.title2)
                .foregroundStyle(.secondary)
            Text(totalCount == 0 ? "暂无项目或团队任务" : "没有匹配筛选条件的任务")
                .font(.callout.weight(.medium))
            Text(totalCount == 0 ? "新建任务，选择一个助手、多个助手或 AI 团队成员。" : "清空搜索词或切换筛选条件即可查看全部任务。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
            if totalCount == 0 {
                Button("多助手分工") { workbench.board = .fleet }
                    .buttonStyle(.pelorusPrimary)
                    .controlSize(.small)
                    .padding(.top, 4)
            } else {
                Button("重置筛选") {
                    filter = .all
                    kind = .all
                    projectId = nil
                    query = ""
                }
                .buttonStyle(.studioSoft)
                .controlSize(.small)
                .padding(.top, 4)
            }
        }
        .padding(36)
        .frame(maxWidth: .infinity)
        .background(PelorusTheme.surface, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(PelorusTheme.border))
    }

    private func perform(_ action: TaskHubAction) {
        switch action.kind {
        case .openRequests:
            app.showRequests = true
        case .manageClaude:
            app.openSettings(.claude)
        case .openPositions(let id):
            positions.selected = id
            workbench.board = .team(.positions)
        case .openFleet(let runId):
            if fleet.runs.contains(where: { $0.id == runId }) { fleet.selectedRunId = runId }
            workbench.board = .fleet
        case .openSession(let treeId, let provider, let sessionId):
            workbench.navigate(.session(treeId, provider, sessionId), app: app)
        case .openBot(let runId):
            workbench.navigate(.bot(runId), app: app)
        case .openWorkspace(let treeId):
            workbench.navigate(.checkout(treeId), app: app)
        case .openDiff(let treeId):
            workbench.navigate(.checkout(treeId), app: app)
            workbench.openInspector(.changes)
        case .cancelSession(let sessionId):
            if let db = CoreBridge.shared.database {
                do { try AgentRuntime(store: db).cancel(sessionId); actionError = nil; workbench.reload() }
                catch { actionError = error.localizedDescription }
            }
        case .cancelFleetWorker(let workerId):
            if let worker = fleet.workers.first(where: { $0.id == workerId }) {
                fleet.cancel(worker)
            }
        case .retryCheck(let workerId):
            if let worker = fleet.workers.first(where: { $0.id == workerId }) {
                fleet.retryCheck(worker)
            }
        }
    }

    private func reloadTimelineAndCandidates() {
        guard let db = CoreBridge.shared.database else { return }
        timelineSnapshot = (try? db.taskTimeline(projectId: projectId)) ?? TaskTimelineSnapshot(events: [], remaining: [])
        if let pid = activeProjectId {
            candidateCount = (try? db.memoryCandidates(projectId: pid).count) ?? 0
        } else {
            candidateCount = 0
        }
    }
}

private struct TimelineEventRow: View {
    let event: TaskTimelineEvent
    let onOpen: (TaskTimelineEvent.Target) -> Void

    private var color: Color {
        switch event.tone {
        case .attention: return PelorusTheme.amber
        case .waiting: return .secondary
        case .live: return PelorusTheme.live
        case .done: return PelorusTheme.accentText
        case .info: return .secondary
        }
    }

    private var icon: String {
        switch event.kind {
        case .plan: return "list.bullet.indent"
        case .progress: return "clock.arrow.circlepath"
        case .recovery: return "arrow.triangle.swap"
        case .checkpoint: return "flag"
        case .check: return "checkmark.shield"
        case .merged: return "arrow.triangle.merge"
        case .note: return "bubble.left.and.bubble.right"
        case .memory: return "book.closed"
        case .bot: return "cpu"
        case .repair: return "wrench.and.screwdriver"
        }
    }

    private var label: String {
        switch event.kind {
        case .plan: return String(localized: "计划")
        case .progress: return String(localized: "进度")
        case .recovery: return String(localized: "接管")
        case .checkpoint: return String(localized: "交接")
        case .check: return String(localized: "验收")
        case .merged: return String(localized: "合并")
        case .note: return String(localized: "消息")
        case .memory: return String(localized: "记忆")
        case .bot: return "Bot"
        case .repair: return "PR"
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                Circle().fill(color.opacity(0.12)).frame(width: 26, height: 26)
                Image(systemName: icon).font(.system(size: 11, weight: .medium)).foregroundStyle(color)
            }
            .padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(verbatim: label)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .foregroundStyle(color)
                        .background(color.opacity(0.12), in: Capsule())
                        .fixedSize()
                    Text(verbatim: event.title)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(event.date, style: .relative)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                if !event.detail.isEmpty {
                    Text(verbatim: event.detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let target = event.target {
                Button("查看") { onOpen(target) }
                    .buttonStyle(.studioSoft)
                    .controlSize(.small)
                    .fixedSize()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

private struct TaskHubRow: View {
    let item: TaskHubItem
    let perform: (TaskHubAction) -> Void
    let inspect: () -> Void

    private var toneColor: Color {
        switch item.tone {
        case .attention: return PelorusTheme.amber
        case .waiting: return .secondary
        case .live: return PelorusTheme.live
        case .review: return PelorusTheme.accentText
        case .done: return PelorusTheme.live
        case .muted: return .secondary
        }
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            ZStack {
                Circle()
                    .fill(toneColor.opacity(0.12))
                    .frame(width: 28, height: 28)
                Image(systemName: item.icon)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(toneColor)
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(verbatim: item.title)
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)
                    Text(verbatim: item.statusLabel)
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .foregroundStyle(toneColor)
                        .background(toneColor.opacity(0.12), in: Capsule())
                        .fixedSize()
                    if let badge = item.badgeText {
                        Text(verbatim: badge)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(PelorusTheme.surfaceMuted, in: Capsule())
                            .fixedSize()
                    }
                    if item.chain.count > 1 {
                        Text(verbatim: item.chain.map(\.name).joined(separator: " → "))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Spacer(minLength: 4)
                }
                HStack(spacing: 6) {
                    Text(verbatim: item.who)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    if !item.context.isEmpty {
                        Text(verbatim: "·")
                            .foregroundStyle(.tertiary)
                        Text(verbatim: item.context)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    if let updatedAt = item.updatedAt {
                        Text(verbatim: "·")
                            .foregroundStyle(.tertiary)
                        Text(updatedAt, style: .relative)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
                if !item.detail.isEmpty && item.detail != item.title {
                    Text(verbatim: item.detail)
                        .font(.caption)
                        .foregroundStyle(item.tone == .attention ? PelorusTheme.ink.opacity(0.85) : .secondary)
                        .lineLimit(1)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: inspect)

            Button(action: inspect) {
                Image(systemName: "sidebar.right")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help(Text("任务详情"))
            .accessibilityLabel(Text("任务详情"))

            HStack(spacing: 6) {
                if let secondary = item.secondaryAction {
                    Button { perform(secondary) } label: {
                        Text(verbatim: secondary.title)
                    }
                        .buttonStyle(.studioSoft)
                        .controlSize(.small)
                        .fixedSize()
                }
                if item.primaryAction.prominent {
                    Button { perform(item.primaryAction) } label: {
                        Text(verbatim: item.primaryAction.title)
                    }
                    .buttonStyle(.pelorusPrimary)
                    .controlSize(.small)
                    .fixedSize()
                } else {
                    Button { perform(item.primaryAction) } label: {
                        Text(verbatim: item.primaryAction.title)
                    }
                    .buttonStyle(.studioSoft)
                    .controlSize(.small)
                    .fixedSize()
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }
}
