import SwiftUI
import ToolulaCore

@MainActor
enum FleetSupervisor {
    static func propose(goal: String, model: String, parentId: String, provider: NativeAgent,
                        generate: ((String, String, String) async throws -> String)? = nil) async throws -> FleetPlan {
        let prompt = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty, !model.isEmpty else { throw FleetPlanError.malformed }
        let output: String
        let usage: FleetUsage?
        if let generate {
            output = try await generate(model, FleetProposal.instructions, prompt)
            usage = nil
        } else {
            (output, usage) = try await request(model, FleetProposal.instructions, prompt)
        }
        try Task.checkCancellation()
        var plan = FleetPlan(parentId: parentId, goal: prompt, model: model,
                         proposal: try FleetProposal.parse(output), provider: provider, autoAdvance: true)
        plan.planningUsage = usage
        plan.checks = FleetCheckPolicy()
        return plan
    }

    private static func request(_ model: String, _ instructions: String, _ goal: String) async throws -> (String, FleetUsage) {
        let response = try await LLMClient.stream(model: model, messages: [
            ["role": "system", "content": instructions], ["role": "user", "content": goal]
        ], tools: nil, reasoning: "none", useDraft: false, maxTokens: 3200) { _, _ in }
        guard response.toolCalls.isEmpty, response.finishReason != "length" else { throw FleetPlanError.malformed }
        return (response.content, FleetUsage(tokens: response.stats.map { $0.promptTokens + $0.genTokens },
            bytes: instructions.utf8.count + goal.utf8.count + response.content.utf8.count))
    }
}

struct FleetPlannerView: View {
    @ObservedObject var workbench: WorkbenchState
    @ObservedObject var fleet: FleetOrchestrator
    @ObservedObject private var models = ModelManager.shared
    @State private var goal = ""
    @State private var chosenModel = ""
    @State private var draft: FleetPlan?
    @State private var editing: FleetPlan?
    @State private var error: String?
    @State private var generation: Task<Void, Never>?
    private var db: ToolulaDatabase? { CoreBridge.shared.database }
    private var model: String { chosenModel.isEmpty ? models.chatModel : chosenModel }
    private var installed: [NativeAgent] { NativeAgent.allCases.filter { $0.executable != nil } }
    private var parent: WorktreeRecord? {
        guard let tree = workbench.selectedWorktree,
              workbench.projects.contains(where: { $0.id == tree.projectId && $0.kind == .git }) else { return nil }
        return tree
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let parent {
                HStack {
                    Label(parent.name + " · " + (parent.branch ?? "HEAD"), systemImage: "arrow.triangle.branch")
                        .lineLimit(1).help(parent.path)
                    Spacer()
                    ProjectMemoryButton(projectId: parent.projectId).buttonStyle(.plain)
                    Picker("主管模型", selection: $chosenModel) {
                        Text(verbatim: models.model(models.chatModel)?.displayName ?? models.chatModel).tag("")
                        ForEach(models.chatModels.filter { $0.id != models.chatModel }) { model in
                            Text(verbatim: model.displayName).tag(model.id)
                        }
                    }.frame(maxWidth: 330).controlSize(.small).disabled(generation != nil)
                }.font(.callout).foregroundStyle(.secondary)
                TextField("描述目标，例如开发一个支持搜索和去重的图片管理系统", text: $goal, axis: .vertical)
                    .lineLimit(2...6).textFieldStyle(.plain).padding(12)
                    .background(PelorusTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: 10))
                    .disabled(generation != nil || fleet.dispatching)
                HStack {
                    if generation != nil {
                        ProgressView().controlSize(.small)
                        Text("正在分析任务和依赖…")
                        Spacer()
                        Button("取消") { cancel() }
                    } else {
                        Text("规划只发送目标，不读取仓库或执行命令。")
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button { generate(parent.id) } label: {
                            Label(draft == nil ? "生成计划" : "重新规划", systemImage: "list.bullet.indent")
                        }
                        .buttonStyle(.studioSoft).disabled(goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || fleet.dispatching)
                    }
                }
                if let draft, generation == nil {
                    PaneLine()
                    HStack {
                        Text(verbatim: draft.proposal.title).font(.headline)
                        Spacer()
                        Button("编辑分工") { editing = draft }
                        Button("移除草稿", role: .destructive) {
                            do { try db?.deleteDraft(draft); self.draft = nil; error = nil }
                            catch { self.error = error.localizedDescription }
                        }
                    }.controlSize(.small)
                    PlanRows(proposal: draft.proposal)
                    FleetBudgetView(plan: draft, meter: FleetMeter(plan: draft)) { budget in
                        var updated = draft
                        updated.budget = budget
                        save(updated)
                    }
                    FleetCheckSettings(plan: draft, path: parent.path, save: save)
                    FleetBackupPicker(plan: draft) { chain in
                        var updated = draft
                        updated.setBackupChain(chain)
                        save(updated)
                    }
                    if draft.proposal.tasks.contains(where: { !$0.dependsOn.isEmpty }) {
                        Toggle("采纳前置改动后，自动启动就绪任务", isOn: Binding(get: { draft.automatic }, set: { enabled in
                            var updated = draft
                            updated.autoAdvance = enabled
                            save(updated)
                        })).toggleStyle(.switch).controlSize(.small)
                    }
                    HStack {
                        Picker("执行器", selection: Binding(get: { draft.provider }, set: { provider in
                            var updated = draft
                            updated.provider = provider
                            updated.setBackupChain(updated.backupChain)
                            save(updated)
                        })) {
                            ForEach(AgentPreferences.offered, id: \.self) { agent in
                                Text(verbatim: agent.name).tag(agent).disabled(!installed.contains(agent))
                            }
                        }.fixedSize()
                        Spacer()
                        if goal.trimmingCharacters(in: .whitespacesAndNewlines) != draft.goal {
                            Text("目标已改变，请重新规划。").font(.caption).foregroundStyle(PelorusTheme.amber)
                        } else if !installed.contains(draft.provider) {
                            Text("请安装可用的命令行 Agent。").font(.caption)
                        } else {
                            let ready = draft.ready([])
                            Button("确认并启动 \(ready.count) 项任务") {
                                Task {
                                    if await fleet.launch(draft, tasks: ready.map(\.id)) {
                                        self.draft = nil
                                        goal = ""
                                        error = nil
                                    }
                                }
                            }.buttonStyle(.pelorusPrimary)
                            .disabled(FleetMeter(plan: draft).paused)
                        }
                    }
                    Text("从当前分支的最近提交创建工作区，不包含未提交的修改。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let error {
                    Text(verbatim: error).foregroundStyle(PelorusTheme.amber).font(.callout).textSelection(.enabled)
                }
            } else {
                Label("请先在侧栏选择 Git 工作区。", systemImage: "arrow.triangle.branch")
                    .foregroundStyle(.secondary)
            }
        }
        .disabled(fleet.dispatching)
        .padding(20).pelorusCard(elevated: true, cornerRadius: 14)
        .onAppear {
            guard let parent else { return }
            do {
                draft = try db?.fleetPlan(parentId: parent.id)
                goal = draft?.goal ?? ""
                if let saved = draft?.model, saved != models.chatModel, models.model(saved) != nil {
                    chosenModel = saved
                }
            } catch { self.error = error.localizedDescription }
        }
        .onDisappear { cancel() }
        .sheet(item: $editing) { plan in
            FleetPlanEditor(plan: plan) { updated in save(updated) }
        }
    }

    private func cancel() {
        generation?.cancel()
        generation = nil
    }

    private func save(_ plan: FleetPlan) {
        do {
            guard let db else { throw FleetPlanError.stale }
            try db.saveDraft(plan, replacing: draft)
            draft = plan
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    private func generate(_ parentId: String) {
        error = nil
        let provider = draft?.provider ?? installed.first ?? .codex
        let selected = model
        generation = Task {
            defer { if !Task.isCancelled { generation = nil } }
            do {
                let plan = try await FleetSupervisor.propose(goal: goal, model: selected, parentId: parentId, provider: provider)
                guard parent?.id == parentId, !Task.isCancelled else { return }
                var updated = plan
                updated.autoAdvance = draft?.automatic ?? true
                save(updated)
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }
}

private struct PlanRows: View {
    let proposal: FleetProposal

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(Array(proposal.waves.enumerated()), id: \.offset) { index, wave in
                HStack(spacing: 8) {
                    Text("第 \(index + 1) 批").font(.caption.weight(.semibold))
                        .foregroundStyle(PelorusTheme.accentText)
                    Rectangle().fill(PelorusTheme.border).frame(height: 1)
                }
                ForEach(wave) { item in
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text(verbatim: "#\(item.id)").font(.caption.monospaced()).foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(verbatim: item.role).font(.callout.weight(.semibold))
                                if !item.dependsOn.isEmpty {
                                    Text(verbatim: "← " + item.dependsOn.map { "#\($0)" }.joined(separator: ", "))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Text(verbatim: item.task).font(.callout)
                            Label { Text(verbatim: item.acceptance) } icon: { Image(systemName: "checkmark.circle") }
                                .font(.caption).foregroundStyle(.secondary)
                        }.fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }.textSelection(.enabled)
    }
}

private struct FleetBackupPicker: View {
    let plan: FleetPlan
    let save: ([NativeAgent]) -> Void

    var body: some View {
        let chain = plan.backupChain
        let remaining = AgentPreferences.offered.filter { $0 != plan.provider && !chain.contains($0) }
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("故障接管")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .fixedSize()
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        Text(verbatim: plan.provider.name)
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(PelorusTheme.surfaceMuted, in: Capsule())
                        ForEach(Array(chain.enumerated()), id: \.element) { index, agent in
                            Image(systemName: "arrow.right")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.tertiary)
                            HStack(spacing: 4) {
                                Text(verbatim: agent.name)
                                    .font(.caption2.weight(.medium))
                                if index > 0 {
                                    Button {
                                        var next = chain
                                        next.swapAt(index, index - 1)
                                        save(next)
                                    } label: {
                                        Image(systemName: "chevron.left")
                                            .font(.system(size: 8, weight: .bold))
                                    }
                                    .buttonStyle(.plain)
                                    .foregroundStyle(.secondary)
                                    .accessibilityLabel(Text("提前备用顺序"))
                                }
                                Button {
                                    save(chain.filter { $0 != agent })
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 8, weight: .bold))
                                }
                                .buttonStyle(.plain)
                                .foregroundStyle(.secondary)
                                .accessibilityLabel(Text("移除备用助手"))
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(PelorusTheme.accent.opacity(0.12), in: Capsule())
                            .foregroundStyle(PelorusTheme.accentText)
                        }
                        if chain.count < FleetPlan.maxBackups && !remaining.isEmpty {
                            Menu {
                                ForEach(remaining, id: \.self) { agent in
                                    Button(agent.name) {
                                        save(chain + [agent])
                                    }
                                    .disabled(agent.executable == nil)
                                }
                                if !chain.isEmpty {
                                    Divider()
                                    Button("关闭自动接管", role: .destructive) { save([]) }
                                }
                            } label: {
                                Label(chain.isEmpty ? "添加备用" : "再加备用", systemImage: "plus")
                                    .font(.caption2.weight(.medium))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(PelorusTheme.surfaceMuted, in: Capsule())
                                    .overlay(Capsule().stroke(PelorusTheme.border))
                            }
                            .menuStyle(.borderlessButton)
                            .menuIndicator(.hidden)
                            .fixedSize()
                        } else if !chain.isEmpty {
                            Button("关闭") { save([]) }
                                .buttonStyle(.plain)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            Text("额度耗尽或执行器意外退出时，按顺序在原工作区自动接手（每个备用助手最多一次），并保留任务上下文和项目记忆。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct ActiveFleetPlan: View {
    let plan: FleetPlan
    let workers: [FleetWorkerRecord]
    @ObservedObject var fleet: FleetOrchestrator
    var body: some View {
        let ready = plan.ready(workers)
        let total = plan.proposal.tasks.count
        let done = workers.filter { $0.status == .merged }.count
        VStack(alignment: .leading, spacing: 12) {
            DisclosureGroup {
                Text(verbatim: plan.goal).padding(.vertical, 8)
                Text(verbatim: plan.provider.name).font(.caption).foregroundStyle(.secondary)
                PlanRows(proposal: plan.proposal)
            } label: {
                Text("主管计划 · 已合并 \(String(done))/\(String(total))").font(.callout.weight(.medium))
            }
            ProgressView(value: Double(done), total: Double(total)).tint(PelorusTheme.accent)
            ForEach(workers) { worker in
                if worker.status != .merged, worker.status != .discarded {
                    if let checkpoint = fleet.checkpoints[worker.id] {
                        FleetCheckpointRow(entry: checkpoint, role: worker.role)
                    }
                    if let progress = fleet.progress[worker.id] {
                        AutomaticProgressRow(item: progress, role: worker.role)
                    }
                }
            }
            let meter = fleet.meters[plan.id] ?? FleetMeter(plan: plan)
            FleetBudgetView(plan: plan, meter: meter) { fleet.setBudget($0, for: plan) }
            if done < total {
                FleetBackupPicker(plan: plan) { fleet.setBackupChain($0, for: plan) }.disabled(fleet.dispatching)
            }
            if workers.count < total {
                Toggle("采纳前置改动后，自动启动就绪任务", isOn: Binding(get: { plan.automatic }, set: {
                    fleet.setAutomatic($0, for: plan)
                })).toggleStyle(.switch).controlSize(.small).disabled(fleet.dispatching)
            }
            if !meter.paused, let error = fleet.advanceErrors[plan.id] {
                HStack {
                    Label("自动推进已暂停", systemImage: "exclamationmark.triangle").foregroundStyle(PelorusTheme.amber)
                    Text(verbatim: error).font(.caption).textSelection(.enabled)
                    Spacer()
                    Button("重试派发") { fleet.setAutomatic(true, for: plan) }
                }
            } else if !ready.isEmpty && !meter.paused {
                HStack {
                    Text(verbatim: ready.map(\.role).joined(separator: " · ")).font(.callout)
                    Spacer()
                    if plan.automatic {
                        ProgressView().controlSize(.small)
                        Text("正在创建工作区…").font(.caption)
                    } else {
                        Button("启动后续任务") { Task { _ = await fleet.launch(plan, tasks: ready.map(\.id)) } }
                            .disabled(fleet.dispatching)
                    }
                }
            } else if workers.contains(where: { $0.status == .discarded }) {
                Text("有任务已丢弃。请重新规划未完成的工作。").font(.caption).foregroundStyle(.secondary)
            } else if workers.contains(where: { $0.status == .failed }) {
                Text("请打开失败任务的工作区，检查改动后继续对话。").font(.caption).foregroundStyle(.secondary)
            } else if workers.count < total && !meter.paused {
                Text("等待前置任务合并。").font(.caption).foregroundStyle(.secondary)
            }
            FleetReportButton(runId: plan.id)
            FleetHandoffLog(items: fleet.mailbox(for: plan.id).filter {
                ($0.kind == .handoff && ($0.id.hasPrefix("note_") || $0.id.hasPrefix("recovery_"))) || ($0.kind == .result && $0.toName == "fleet")
            })
        }.padding(16).pelorusCard(elevated: true, cornerRadius: 10)
    }
}

private struct FleetHandoffLog: View {
    let items: [MailboxMessage]
    @State private var expanded = false

    var body: some View {
        if let latest = items.first {
            PaneLine()
            DisclosureGroup(isExpanded: $expanded) {
                ForEach(items) { item in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(verbatim: heading(item)).fontWeight(.medium)
                            Spacer()
                            Text(item.createdAt, style: .time).foregroundStyle(.secondary)
                        }
                        Text(verbatim: item.body).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }
                    .font(.callout).padding(12).background(PelorusTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: 10))
                    .padding(.top, 6)
                }
            } label: {
                HStack {
                    Label("协作记录 (\(items.count))", systemImage: "bubble.left.and.bubble.right")
                        .font(.callout.weight(.medium)).fixedSize()
                    if !expanded {
                        Text(verbatim: heading(latest) + "  " + latest.body).lineLimit(1).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func heading(_ item: MailboxMessage) -> String {
        item.fromName + (item.kind == .handoff ? " → " : " · Git ") + item.title
    }
}

private struct FleetPlanEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var plan: FleetPlan
    let onSave: (FleetPlan) -> Void
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("编辑分工").font(.headline)
            TextField("计划名称", text: $plan.proposal.title)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ForEach($plan.proposal.tasks) { $item in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(verbatim: "#\(item.id)").monospacedDigit()
                                TextField("角色", text: $item.role)
                            }
                            TextField("具体分工", text: $item.task, axis: .vertical)
                            TextField("验收标准", text: $item.acceptance, axis: .vertical)
                            HStack {
                                Text("前置任务").foregroundStyle(.secondary)
                                ForEach(plan.proposal.tasks.filter { $0.id != item.id }) { other in
                                    Toggle(isOn: Binding(get: { item.dependsOn.contains(other.id) }, set: { on in
                                        item.dependsOn.removeAll { $0 == other.id }
                                        if on { item.dependsOn.append(other.id) }
                                    })) { Text(verbatim: "#\(other.id)") }
                                }
                            }.font(.caption)
                        }
                    }
                }.padding(4)
            }
            if let error { Text(verbatim: error).foregroundStyle(PelorusTheme.amber) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    do {
                        plan.proposal = try plan.proposal.validated()
                        onSave(plan)
                        dismiss()
                    } catch { self.error = error.localizedDescription }
                }.keyboardShortcut(.defaultAction)
            }
        }.padding(20).frame(width: 520, height: 540)
    }
}
