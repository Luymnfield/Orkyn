import SwiftUI
import ToolulaCore

/// Multi-Agent Fleet Dispatch & Racing Board blending into Orkyn's warm Claude/Obsidian surface.
struct FleetBoardView: View {
    @ObservedObject var workbench: WorkbenchState
    @ObservedObject var fleet = FleetOrchestrator.shared
    @ObservedObject var models = ModelManager.shared
    @EnvironmentObject var chat: ChatStore

    @State private var automatic = true
    @State private var promptInput = ""
    @State private var strategy: FleetStrategy = .raceBranches
    @State private var specs: [FleetWorkerSpec] = [
        FleetWorkerSpec(role: "方案 A", runner: .pelorusLocal),
        FleetWorkerSpec(role: "方案 B", runner: .pelorusLocal)
    ]
    @State private var replyDrafts: [String: String] = [:]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                headerSection
                Picker("分工方式", selection: $automatic) {
                    Text("主管规划").tag(true)
                    Text("手动分工").tag(false)
                }
                .labelsHidden().pickerStyle(.segmented).frame(maxWidth: 250)
                if automatic {
                    FleetPlannerView(workbench: workbench, fleet: fleet)
                        .id(workbench.selectedWorktreeId)
                } else {
                    dispatchComposerCard
                }

                let openMail = fleet.mailbox.filter { !$0.resolved }
                if !openMail.isEmpty {
                    needsYouBanner(openMail)
                }

                if let err = fleet.lastError, !err.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(PelorusTheme.amber)
                        Text(verbatim: err)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("关闭") { fleet.lastError = nil }
                            .buttonStyle(.plain)
                            .font(.caption)
                    }
                    .padding(12)
                    .pelorusCard(elevated: true, cornerRadius: 10)
                }

                if !fleet.runs.isEmpty {
                    runsSection
                } else if !automatic {
                    emptyFleetNotice
                }
            }
            .padding(32)
            .frame(maxWidth: 960)
            .frame(maxWidth: .infinity)
        }
        .background(PelorusTheme.canvas)
        .task {
            while !Task.isCancelled {
                fleet.syncActiveWorkers(chat: chat)
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    // MARK: - Header

    private var headerSection: some View {
        HStack(alignment: .center, spacing: 16) {
            PelorusMark(size: 36)
            VStack(alignment: .leading, spacing: 2) {
                Text("多 Agent 分配台")
                    .font(PelorusTheme.editorialFont(size: 26, weight: .semibold))
                Text("描述目标，先审阅分工，再让 Agent 在独立分支上协作。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                workbench.showTaskBoard = true
            } label: {
                Label("任务看板", systemImage: "checklist")
            }
            .buttonStyle(.studioSoft)
            .controlSize(.small)
            if workbench.selectedWorktree != nil {
                Button("返回工作区") {
                    workbench.showFleetBoard = false
                }
                .buttonStyle(.studioSoft)
                .controlSize(.small)
            }
        }
    }

    // MARK: - Multi-Agent Dispatch Launcher

    private var dispatchComposerCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            ZStack(alignment: .topLeading) {
                if promptInput.isEmpty {
                    Text("描述要并行派发的任务或重构目标…")
                        .font(.body)
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 6)
                }
                TextEditor(text: $promptInput)
                    .font(.body)
                    .scrollContentBackground(.hidden)
                    .frame(minHeight: 54, maxHeight: 120)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // Worker Spec Chips
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text("执行队列 (\(specs.count))")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)

                    Spacer()

                    Picker("策略", selection: $strategy) {
                        Text("多路对比 (Race)").tag(FleetStrategy.raceBranches)
                        Text("并行分工 (Parallel)").tag(FleetStrategy.parallelTasks)
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 250)
                    .labelsHidden()
                    .accessibilityLabel(Text("派发策略"))
                }

                FlowWorkerChips(specs: $specs, discoveredCLIs: fleet.discoveredCLIs, models: models)
                if strategy == .parallelTasks {
                    ForEach($specs) { $spec in
                        HStack {
                            Text(verbatim: spec.role).lineLimit(1).frame(width: 100, alignment: .leading)
                            TextField("具体分工", text: $spec.taskOverride, axis: .vertical)
                        }.font(.callout)
                    }
                }

                HStack(spacing: 12) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            Button {
                                specs.append(FleetWorkerSpec(role: "Worker-\(specs.count + 1)", runner: .pelorusLocal))
                            } label: {
                                Label("添加 Orkyn AI", systemImage: "plus")
                                    .font(.caption)
                                    .lineLimit(1)
                            }
                            .buttonStyle(.studioSoft)
                            .controlSize(.small)
                            .fixedSize()

                            ForEach(fleet.discoveredCLIs) { cli in
                                Button {
                                    specs.append(FleetWorkerSpec(role: cli.kind.displayName, runner: cli.kind))
                                } label: {
                                    HStack(spacing: 4) {
                                        Circle()
                                            .fill(cli.installed ? PelorusTheme.live : Color.secondary.opacity(0.4))
                                            .frame(width: 6, height: 6)
                                        Text(verbatim: "+ \(cli.kind.displayName)")
                                            .font(.caption)
                                            .lineLimit(1)
                                    }
                                }
                                .buttonStyle(.studioSoft)
                                .controlSize(.small)
                                .fixedSize()
                                .disabled(!cli.installed)
                                .help(cli.installed ? Text(verbatim: cli.path ?? "") : Text("未在本机 PATH 检测到 \(cli.kind.executableName ?? "")"))
                            }
                        }
                    }

                    let canDispatch = workbench.selectedWorktree != nil
                        && !promptInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        && !specs.isEmpty

                    Button {
                        if let wt = workbench.selectedWorktree {
                            _ = fleet.dispatch(
                                title: "",
                                prompt: promptInput,
                                parent: wt,
                                strategy: strategy,
                                specs: specs,
                                chat: chat
                            )
                            promptInput = ""
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.triangle.branch")
                            Text("派发并隔离运行")
                                .lineLimit(1)
                        }
                        .font(.callout.weight(.medium))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 6)
                        .foregroundStyle(canDispatch ? PelorusTheme.sendForeground : .secondary)
                        .background(canDispatch ? PelorusTheme.sendFill : PelorusTheme.surfaceMuted, in: Capsule())
                        .fixedSize()
                    }
                    .buttonStyle(.plain)
                    .disabled(!canDispatch)
                }
            }
        }
        .padding(16)
        .background(PelorusTheme.surface, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(PelorusTheme.border))
        .shadow(color: .black.opacity(0.045), radius: 10, y: 2)
    }

    // MARK: - Needs You Gate Banner

    private func needsYouBanner(_ items: [MailboxMessage]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Circle().fill(PelorusTheme.accent).frame(width: 8, height: 8)
                Text("需要你确认 (\(items.count))")
                    .font(.headline)
            }

            ForEach(items) { item in
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(verbatim: item.fromName)
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .background(PelorusTheme.accent.opacity(0.14), in: Capsule())
                            .foregroundStyle(PelorusTheme.accentText)
                        Text(verbatim: item.title)
                            .font(.callout.weight(.medium))
                        Spacer()
                        Text(item.createdAt, style: .relative)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }

                    if !item.body.isEmpty {
                        Text(verbatim: item.body)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(3)
                            .textSelection(.enabled)
                    }

                    HStack(spacing: 8) {
                        TextField("输入回复或指示…", text: Binding(
                            get: { replyDrafts[item.id] ?? "" },
                            set: { replyDrafts[item.id] = $0 }
                        ))
                        .softField()
                        .font(.caption)

                        Button("允许") {
                            let text = replyDrafts[item.id] ?? ""
                            fleet.resolveMailbox(item, approve: true, replyText: text, chat: chat)
                            replyDrafts[item.id] = nil
                        }
                        .buttonStyle(.pelorusPrimary)
                        .tint(PelorusTheme.accent)
                        .controlSize(.small)

                        Button("拒绝") {
                            fleet.resolveMailbox(item, approve: false, replyText: "", chat: chat)
                            replyDrafts[item.id] = nil
                        }
                        .buttonStyle(.studioSoft)
                        .controlSize(.small)

                        if let wtId = item.worktreeId {
                            Button("前往工作区") {
                                workbench.selectedWorktreeId = wtId
                                workbench.showFleetBoard = false
                            }
                            .buttonStyle(.plain)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(12)
                .pelorusCard(elevated: true, cornerRadius: 10)
            }
        }
        .padding(16)
        .background(PelorusTheme.accent.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(PelorusTheme.accent.opacity(0.25)))
    }

    // MARK: - Runs & Worker Comparison Grid

    private var runsSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            if fleet.runs.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(fleet.runs) { run in
                            let selected = fleet.selectedRun?.id == run.id
                            Button {
                                fleet.selectedRunId = run.id
                            } label: {
                                HStack(spacing: 6) {
                                    Text(verbatim: run.title)
                                        .font(.caption.weight(selected ? .semibold : .regular))
                                        .lineLimit(1)
                                    Text(verbatim: "\(fleet.workers(for: run.id).count)")
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 4)
                                .background(selected ? PelorusTheme.surface : PelorusTheme.surfaceMuted, in: Capsule())
                                .overlay(Capsule().stroke(selected ? PelorusTheme.borderStrong : PelorusTheme.border))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            if let run = fleet.selectedRun {
                let runWorkers = fleet.workers(for: run.id)
                let totalFiles = runWorkers.reduce(0) { $0 + $1.changedFileCount }
                let totalAdd = runWorkers.reduce(0) { $0 + $1.additions }
                let totalDel = runWorkers.reduce(0) { $0 + $1.deletions }

                HStack(spacing: 12) {
                    Text(verbatim: run.title)
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)
                    Text(run.strategy == .raceBranches ? "Race 对比" : "并行分工")
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(PelorusTheme.surfaceMuted, in: Capsule())
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(verbatim: "\(runWorkers.count) workers · \(totalFiles) files  +\(totalAdd) -\(totalDel)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Text(run.createdAt, style: .relative)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 2)

                if let plan = fleet.plans[run.id] {
                    ActiveFleetPlan(plan: plan, workers: runWorkers, fleet: fleet)
                }

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 320), spacing: 12)], spacing: 12) {
                    ForEach(runWorkers) { worker in
                        WorkerCard(
                            worker: worker,
                            check: fleet.checks[worker.id],
                            checkpoint: fleet.checkpoints[worker.id],
                            meter: fleet.meters[worker.runId],
                            retryCheck: { fleet.retryCheck(worker) },
                            onOpenWorkspace: {
                                workbench.selectedWorktreeId = worker.worktreeId
                                workbench.showFleetBoard = false
                            },
                            onInspectDiff: {
                                workbench.selectedWorktreeId = worker.worktreeId
                                workbench.showFleetBoard = false
                                workbench.openInspector(.changes)
                            },
                            onCancel: { fleet.cancel(worker) },
                            onAdopt: {
                                _ = fleet.adoptWorker(worker, removeAfterMerge: false, chat: chat)
                            },
                            onDiscard: {
                                fleet.discardWorker(worker, chat: chat)
                            }
                        )
                    }
                }
            }
        }
    }

    private var emptyFleetNotice: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("还没有多路派发记录")
                .font(.callout.weight(.medium))
            Text("在上方填写任务并点击「派发并隔离运行」，Orkyn 会自动为每个 Agent 创建独立 Git Child Worktree、对话或 CLI 终端，并汇总 Diff 与审核。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .pelorusCard(elevated: true, cornerRadius: 10)
    }
}

private struct FlowWorkerChips: View {
    @Binding var specs: [FleetWorkerSpec]
    let discoveredCLIs: [CLIAgentBinary]
    @ObservedObject var models: ModelManager

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach($specs) { $spec in
                    HStack(spacing: 6) {
                        TextField("角色", text: $spec.role)
                            .textFieldStyle(.plain)
                            .font(.caption.weight(.medium))
                            .frame(minWidth: 32)
                            .fixedSize(horizontal: true, vertical: false)

                        Text(verbatim: "·")
                            .foregroundStyle(.tertiary)

                        Text(verbatim: spec.runner.displayName)
                            .font(.caption2)
                            .foregroundStyle(.secondary)

                        if specs.count > 1 {
                            Button {
                                specs.removeAll { $0.id == spec.id }
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(Text("移除执行器"))
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)
                    .background(PelorusTheme.surfaceMuted, in: Capsule())
                    .overlay(Capsule().stroke(PelorusTheme.border))
                }
            }
        }
    }
}

private struct WorkerCard: View {
    let worker: FleetWorkerRecord
    let check: FleetCheck?
    let checkpoint: FleetCheckpoint?
    let meter: FleetMeter?
    let retryCheck: () -> Void
    let onOpenWorkspace: () -> Void
    let onInspectDiff: () -> Void
    let onCancel: () -> Void
    let onAdopt: () -> Void
    let onDiscard: () -> Void
    @State private var confirmDiscard = false

    private var statusTitle: LocalizedStringKey {
        switch worker.status {
        case .queued where meter?.paused == true: return "预算已用完"
        default: return worker.statusTitle
        }
    }

    private var statusColor: Color {
        switch worker.status {
        case .queued: return .secondary
        case .running: return PelorusTheme.amber
        case .needsUser: return PelorusTheme.accent
        case .inReview: return PelorusTheme.accentText
        case .merged: return PelorusTheme.live
        case .discarded: return .secondary
        case .failed: return PelorusTheme.danger
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text(verbatim: worker.role)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                Text(verbatim: worker.runner == .custom && worker.nativeSessionID != nil ? worker.modelId : worker.runner.displayName)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(PelorusTheme.surfaceMuted, in: Capsule())
                Spacer()
                HStack(spacing: 4) {
                    Circle().fill(statusColor).frame(width: 6, height: 6)
                    Text(statusTitle)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(statusColor)
                }
            }

            HStack(spacing: 12) {
                if let branch = worker.branch {
                    Label(branch, systemImage: "arrow.triangle.branch")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Text(verbatim: "\(worker.changedFileCount) files  +\(worker.additions) -\(worker.deletions)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(worker.changedFileCount > 0 ? PelorusTheme.accentText : .secondary)
            }

            if let usage = meter?.workers[worker.id] {
                Text(verbatim: FleetBudgetView.summary(usage))
                    .font(.caption.monospacedDigit()).foregroundStyle(PelorusTheme.accentText)
            }
            Text(verbatim: worker.summary.isEmpty ? "等待输出…" : worker.summary)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(3)
                .frame(maxWidth: .infinity, minHeight: 42, alignment: .topLeading)
                .padding(8)
                .background(PelorusTheme.surfaceMuted.opacity(0.65), in: RoundedRectangle(cornerRadius: 10))

            if let checkpoint, worker.status == .merged || worker.status == .discarded {
                FleetCheckpointRow(entry: checkpoint)
            }
            if let check {
                FleetCheckRow(check: check, retry: worker.status == .inReview ? retryCheck : nil)
            }
            HStack(spacing: 8) {
                Button("打开工作区", action: onOpenWorkspace)
                    .buttonStyle(.studioSoft)
                    .controlSize(.small)

                Button("查看改动", action: onInspectDiff)
                    .buttonStyle(.studioSoft)
                    .controlSize(.small)

                Spacer()

                if worker.nativeSessionID != nil && [.running, .needsUser, .queued].contains(worker.status) {
                    Button("停止任务", action: onCancel).buttonStyle(.studioSoft).controlSize(.small)
                } else if worker.status != .merged && worker.status != .discarded {
                    Button("采纳合并", action: onAdopt)
                        .disabled(worker.nativeSessionID != nil && (worker.status != .inReview || (check != nil && check?.state != .passed)))
                        .buttonStyle(.pelorusPrimary)
                        .tint(PelorusTheme.accent)
                        .controlSize(.small)

                    Button("丢弃", role: .destructive) { confirmDiscard = true }
                            .confirmationDialog("移除工作区并丢弃未提交的修改？", isPresented: $confirmDiscard, titleVisibility: .visible) {
                                Button("丢弃", role: .destructive, action: onDiscard)
                                Button("取消", role: .cancel) {}
                            }
                        .buttonStyle(.plain)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(16)
        .pelorusCard(elevated: true, cornerRadius: 10)
    }
}

extension FleetWorkerRecord {
    var statusTitle: LocalizedStringKey {
        switch status {
        case .queued: return "排队中"
        case .running: return "运行中"
        case .needsUser: return "待确认"
        case .inReview: return "待审查"
        case .merged: return "已合并"
        case .discarded: return "已丢弃"
        case .failed: return "失败"
        }
    }
}
