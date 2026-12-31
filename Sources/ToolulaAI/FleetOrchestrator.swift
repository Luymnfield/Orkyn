import Foundation
import SwiftUI
import ToolulaCore

/// Worker recipe configured inside the Orkyn Fleet Dispatch launcher.
struct FleetWorkerSpec: Identifiable, Hashable {
    var id = UUID()
    var role: String
    var runner: AgentRunnerKind
    var modelId: String = ""
    var taskOverride: String = ""
    var customCommand: String = ""
}

/// Coordinates multi-agent parallel execution across isolated Child Worktrees,
/// hosting both internal Orkyn AI agents and external CLI harnesses (`claude`, `codex`, `gemini`, `aider`) via PTY,
/// with persistent SQLite Fleet state, diff metrics, Needs-You mailbox gating, and one-click Adopt/Discard.
@MainActor
final class FleetOrchestrator: ObservableObject {
    static let shared = FleetOrchestrator()

    @Published var runs: [FleetRunRecord] = []
    @Published var workers: [FleetWorkerRecord] = []
    @Published var mailbox: [MailboxMessage] = []
    @Published var discoveredCLIs: [CLIAgentBinary] = []
    @Published var selectedRunId: String?
    @Published var lastError: String?
    @Published var plans: [String: FleetPlan] = [:]
    @Published var dispatching = false
    @Published var progress: [String: AgentProgress] = [:]
    @Published var checkpoints: [String: FleetCheckpoint] = [:]
    @Published var checks: [String: FleetCheck] = [:]
    @Published var meters: [String: FleetMeter] = [:]
    @Published var recoveries: [String: [FleetRecoveryRecord]] = [:]
    private var reviewing = false

    func setBudget(_ budget: FleetBudget, for plan: FleetPlan) {
        guard let db else { return }
        do {
            try db.setBudget(budget, for: plan)
            reload()
            if meters[plan.id]?.paused == false {
                try AgentRuntime(store: db).resumeQueue()
                advance(plan.id)
            }
        } catch { lastError = error.localizedDescription }
    }

    func retryCheck(_ worker: FleetWorkerRecord) {
        do {
            try db?.recheck(worker.id)
            try db?.startFleetChecks()
            reload()
        } catch { lastError = error.localizedDescription }
    }

    func reviewPending() async {
        guard !reviewing, let workspaces, let db else { return }
        reviewing = true
        defer { reviewing = false }
        do {
            try db.startFleetChecks()
            while let request = try await Task.detached(operation: { try workspaces.nextFleetReview() }).value {
                checks[request.check.workerId] = request.check
                let verdict: Result<FleetVerdict, Error>
                var usage = FleetUsage(tokens: nil, bytes: request.prompt.utf8.count)
                do { verdict = .success(try await FleetReviewer.evaluate(request) { usage = $0 }) }
                catch { verdict = .failure(error) }
                try await Task.detached { [usage] in try workspaces.finishFleetReview(request, result: verdict, usage: usage) }.value
                checks = try db.latestChecks()
            }
        } catch { lastError = error.localizedDescription }
    }
    @Published var advanceErrors: [String: String] = [:]

    func setBackup(_ provider: NativeAgent?, for plan: FleetPlan) {
        setBackupChain(provider.map { [$0] } ?? [], for: plan)
    }

    func setBackupChain(_ chain: [NativeAgent], for plan: FleetPlan) {
        do {
            try db?.setFleetBackupChain(chain, for: plan)
            reload()
        } catch { lastError = error.localizedDescription }
    }

    func setAutomatic(_ enabled: Bool, for plan: FleetPlan) {
        do {
            try db?.setAutomatic(enabled, for: plan)
            reload()
            if enabled { advance(plan.id) }
        } catch { lastError = error.localizedDescription }
    }

    private func advance(_ id: String) {
        guard let workspaces else { return }
        Task {
            do {
                try await Task.detached { try workspaces.resumeFleet(runId: id) }.value
                reload()
                if storeOverride == nil { WorkbenchState.shared.reload() }
            } catch { lastError = error.localizedDescription }
        }
    }

    func launch(_ plan: FleetPlan, tasks: [Int]) async -> Bool {
        guard !dispatching, let workspaces else { return false }
        dispatching = true
        defer { dispatching = false }
        do {
            try await Task.detached { try workspaces.dispatchPlan(plan, expected: tasks) }.value
            selectedRunId = plan.id
            lastError = nil
            reload()
            WorkbenchState.shared.reload()
            return true
        } catch {
            lastError = error.localizedDescription
            return false
        }
    }

    func cancel(_ worker: FleetWorkerRecord) {
        guard let db, let id = worker.nativeSessionID else { return }
        do { try AgentRuntime(store: db).cancel(id); reload() }
        catch { lastError = error.localizedDescription }
    }

    private var storeOverride: ToolulaDatabase?
    private var managerOverride: WorkspaceManager?
    private var pollTimer: Timer?
    private var bridgedApprovalIds: Set<UUID> = []

    private var db: ToolulaDatabase? { storeOverride ?? CoreBridge.shared.database }
    private var workspaces: WorkspaceManager? { managerOverride ?? CoreBridge.shared.workspaces }

    init(database: ToolulaDatabase? = nil, workspaceManager: WorkspaceManager? = nil, autoPoll: Bool = true) {
        self.storeOverride = database
        self.managerOverride = workspaceManager
        reload()
        refreshInstalledCLIs()
        if autoPoll {
            pollTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.syncActiveWorkers(chat: nil)
                    await self?.reviewPending()
                }
            }
        }
    }

    var pendingRequests: [MailboxMessage] {
        mailbox.filter { !$0.resolved && ($0.kind == .needsYou || $0.kind == .handoff) }
    }

    var unresolvedMailboxCount: Int {
        mailbox.filter { !$0.resolved }.count
    }

    var activeWorkersCount: Int {
        workers.filter { $0.status == .running || $0.status == .queued || $0.status == .needsUser }.count
    }

    var selectedRun: FleetRunRecord? {
        if let selectedRunId, let found = runs.first(where: { $0.id == selectedRunId }) { return found }
        return runs.first
    }

    func workers(for runId: String) -> [FleetWorkerRecord] {
        workers.filter { $0.runId == runId }
    }

    func mailbox(for runId: String) -> [MailboxMessage] {
        mailbox.filter { $0.runId == runId }
    }

    func refreshInstalledCLIs() {
        discoveredCLIs = CLIAgentDiscovery.discoverInstalled()
    }

    func reload() {
        guard let db else { return }
        do {
            try db.syncFleetSessions()
            advanceErrors = try db.fleetAdvanceErrors()
            checks = try db.latestChecks()
            progress = try db.latestFleetProgress()
            checkpoints = try db.latestFleetCheckpoints()
            recoveries = try db.latestFleetRecoveries()
            runs = try db.listFleetRuns()
            plans = try Dictionary(uniqueKeysWithValues: runs.compactMap { run in
                try db.fleetPlan(runId: run.id).map { (run.id, $0) }
            })
            meters = try plans.mapValues { try db.fleetMeter($0) }
            workers = try db.listFleetWorkers()
            mailbox = try db.listMailboxMessages()
            if !plans.isEmpty && storeOverride == nil { WorkbenchState.shared.refreshFleetState() }
            if selectedRunId == nil || !runs.contains(where: { $0.id == selectedRunId }) {
                selectedRunId = runs.first?.id
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    // MARK: - Dispatch / Spawn Parallel Workers

    @discardableResult
    func dispatch(
        title: String,
        prompt: String,
        parent: WorktreeRecord,
        strategy: FleetStrategy,
        specs: [FleetWorkerSpec],
        chat: ChatStore? = nil,
        launchExecution: Bool = true
    ) -> FleetRunRecord? {
        guard let db, let workspaces else { return nil }
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPrompt.isEmpty, !specs.isEmpty else { return nil }

        let runTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? String(trimmedPrompt.prefix(36)).replacingOccurrences(of: "\n", with: " ")
            : title
        let run = FleetRunRecord(
            title: runTitle,
            prompt: trimmedPrompt,
            projectId: parent.projectId,
            parentWorktreeId: parent.id,
            strategy: strategy,
            status: .running
        )

        do {
            try db.upsertFleetRun(run)
            let existingCLIs = Dictionary(uniqueKeysWithValues: CLIAgentDiscovery.discoverInstalled().map { ($0.kind, $0.path) })

            for (idx, spec) in specs.enumerated() {
                let roleClean = spec.role.trimmingCharacters(in: .whitespacesAndNewlines)
                let role = roleClean.isEmpty ? "\(spec.runner.displayName)-\(idx + 1)" : roleClean
                let childSlug = "fleet-\(spec.runner.rawValue)-\(role)"
                let childWT = try workspaces.createWorktree(
                    name: childSlug,
                    projectSelector: "id:\(parent.projectId)",
                    parentSelector: "id:\(parent.id)",
                    comment: "Fleet: \(role) (\(spec.runner.displayName))"
                )
                _ = try? workspaces.setWorktree(selector: "id:\(childWT.id)", status: .working, unread: false)

                let effectivePrompt: String
                if strategy == .parallelTasks && !spec.taskOverride.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    effectivePrompt = "\(trimmedPrompt)\n\n你的分工（\(role)）：\n\(spec.taskOverride)"
                } else {
                    effectivePrompt = trimmedPrompt
                }

                var worker = FleetWorkerRecord(
                    runId: run.id,
                    name: childWT.name,
                    role: role,
                    runner: spec.runner,
                    modelId: spec.modelId.isEmpty ? ModelManager.shared.chatModel : spec.modelId,
                    worktreeId: childWT.id,
                    branch: childWT.branch,
                    status: launchExecution ? .running : .queued,
                    summary: "已在隔离分支 \(childWT.branch ?? childWT.name) 启动 \(spec.runner.displayName)…"
                )

                if launchExecution {
                    if spec.runner == .pelorusLocal {
                        if let chat {
                            var conv = Conversation(model: worker.modelId)
                            conv.title = "[\(role)] \(runTitle)"
                            conv.workDir = childWT.path
                            conv.agent = true
                            chat.conversations.insert(conv, at: 0)
                            chat.save()
                            worker.conversationId = conv.id
                            chat.send(effectivePrompt, to: conv.id)
                            attachTabToWorktree(worktreeId: childWT.id, tab: WorkspaceTab(title: role, kind: .chat(conversationId: conv.id)))
                        }
                    } else {
                        let cmd = CLIAgentDiscovery.launchCommand(
                            kind: spec.runner,
                            binaryPath: existingCLIs[spec.runner] ?? nil,
                            prompt: effectivePrompt,
                            customTemplate: spec.customCommand
                        )
                        if let session = try? TerminalManager.shared.createSession(
                            worktreeId: childWT.id,
                            workDir: childWT.path,
                            title: "\(spec.runner.displayName): \(role)",
                            command: cmd
                        ) {
                            worker.terminalHandle = session.handle
                            attachTabToWorktree(
                                worktreeId: childWT.id,
                                tab: WorkspaceTab(title: "\(spec.runner.displayName)", kind: .terminal(handle: session.handle))
                            )
                        } else {
                            worker.status = .failed
                            worker.summary = "无法启动终端会话"
                        }
                    }
                }

                try db.upsertFleetWorker(worker)
            }

            let kickoff = MailboxMessage(
                runId: run.id,
                fromName: "Orkyn 分配台",
                kind: .status,
                title: "已并行派发 \(specs.count) 个隔离分支任务",
                body: trimmedPrompt,
                resolved: true
            )
            try db.addMailboxMessage(kickoff)
            selectedRunId = run.id
            reload()
            WorkbenchState.shared.reload(chat: chat)
            lastError = nil
            return run
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    func attachTabToWorktree(worktreeId: String, tab: WorkspaceTab) {
        let wb = WorkbenchState.shared
        var node = wb.layouts[worktreeId] ?? .emptyLeaf()
        node = node.updatingLeaf(node.firstLeafId) { id, tabs, _ in
            var next = tabs
            if !next.contains(where: { $0.id == tab.id }) {
                next.append(tab)
            }
            return .leaf(id: id, tabs: next, activeTabId: tab.id)
        }
        wb.layouts[worktreeId] = node
        try? db?.saveLayout(node, forWorktreeId: worktreeId)
    }

    // MARK: - Live Sync (Diff Stats + Needs-You Approval Bridging)

    func syncActiveWorkers(chat: ChatStore?) {
        guard let db, let workspaces else { return }
        if !plans.isEmpty {
            do {
                try db.syncFleetSessions()
                let observations = try db.latestFleetProgress()
                if observations != progress { progress = observations }
                let updates = try db.latestFleetCheckpoints()
                if updates != checkpoints { checkpoints = updates }
                let hops = try db.latestFleetRecoveries()
                if hops != recoveries { recoveries = hops }
                let latest = try db.latestChecks()
                if latest != checks { checks = latest }
                let current = try db.listFleetWorkers()
                let messages = try db.listMailboxMessages()
                let errors = try db.fleetAdvanceErrors()
                let latestPlans = try plans.mapValues { try db.fleetPlan(runId: $0.id) ?? $0 }
                if latestPlans != plans { plans = latestPlans }
                let usage = try latestPlans.mapValues { try db.fleetMeter($0) }
                if usage != meters { meters = usage }
                if current != workers || errors != advanceErrors {
                    let newTrees = Set(current.map(\.worktreeId)) != Set(workers.map(\.worktreeId))
                    reload()
                    if newTrees && storeOverride == nil { WorkbenchState.shared.reload() }
                } else if messages != mailbox { mailbox = messages }
            } catch { lastError = error.localizedDescription }
        }
        var changed = false
        let list = workers

        for i in list.indices {
            var w = list[i]
            guard w.status == .running || w.status == .needsUser || w.status == .inReview else { continue }

            let original = w
            // 1. Live git diff stats
            if let stat = try? workspaces.diffStat(selector: "id:\(w.worktreeId)") {
                if stat.filesChanged != w.changedFileCount || stat.additions != w.additions || stat.deletions != w.deletions {
                    w.changedFileCount = stat.filesChanged
                    w.additions = stat.additions
                    w.deletions = stat.deletions
                    changed = true
                }
            }

            // 2. Internal Orkyn AI status + approval bridging
            if w.runner == .pelorusLocal, let convId = w.conversationId, let chat {
                if let approval = chat.approval(for: convId) {
                    if !bridgedApprovalIds.contains(approval.id) {
                        bridgedApprovalIds.insert(approval.id)
                        let gate = MailboxMessage(
                            id: approval.mailboxID,
                            runId: w.runId,
                            workerId: w.id,
                            worktreeId: w.worktreeId,
                            fromName: w.role,
                            kind: .approval,
                            title: "需要确认操作权限",
                            body: approval.summary
                        )
                        try? db.addMailboxMessage(gate)
                    }
                    if w.status != .needsUser {
                        w.status = .needsUser
                        w.summary = "等待你确认工具操作"
                        _ = try? workspaces.setWorktree(selector: "id:\(w.worktreeId)", status: .blocked, unread: true)
                        changed = true
                    }
                } else if !chat.running.contains(convId), w.status == .running || w.status == .needsUser {
                    let conv = chat.conversations.first { $0.id == convId }
                    let lastText = conv?.messages.last(where: { $0.role == "assistant" && !$0.text.isEmpty })?.text ?? ""
                    if !lastText.isEmpty {
                        w.summary = String(lastText.prefix(240))
                        w.status = .inReview
                        _ = try? workspaces.setWorktree(selector: "id:\(w.worktreeId)", status: .inReview, unread: true)
                        let doneMail = MailboxMessage(
                            runId: w.runId,
                            workerId: w.id,
                            worktreeId: w.worktreeId,
                            fromName: w.role,
                            kind: .result,
                            title: "\(w.role) 已完成并进入待审",
                            body: String(lastText.prefix(400)),
                            resolved: true
                        )
                        try? db.addMailboxMessage(doneMail)
                        changed = true
                    }
                }
            }

            // 3. External CLI PTY worker status
            if let handle = w.terminalHandle, let session = TerminalManager.shared.session(handle: handle) {
                let tail = Self.cleanTail(session.fullText())
                if !tail.isEmpty && tail != w.summary {
                    w.summary = tail
                    changed = true
                }
                if !session.info.running && (w.status == .running || w.status == .needsUser) {
                    let code = session.info.exitCode ?? 0
                    w.status = (code == 0) ? .inReview : .failed
                    _ = try? workspaces.setWorktree(selector: "id:\(w.worktreeId)", status: code == 0 ? .inReview : .blocked, unread: true)
                    let msg = MailboxMessage(
                        runId: w.runId,
                        workerId: w.id,
                        worktreeId: w.worktreeId,
                        fromName: w.role,
                        kind: code == 0 ? .result : .needsYou,
                        title: code == 0 ? "\(w.role) 执行完毕，可对比合并" : "\(w.role) 异常退出 (code \(code))",
                        body: tail.isEmpty ? "退出码 \(code)" : tail,
                        resolved: code == 0
                    )
                    try? db.addMailboxMessage(msg)
                    changed = true
                }
            }

            if w != original {
                w.updatedAt = Date()
                if w.nativeSessionID != nil {
                    // Another process may have just merged or cancelled this task.
                    try? db.updateFleetDiff(w)
                } else {
                    try? db.upsertFleetWorker(w)
                }
            }
        }

        if changed {
            reload()
            WorkbenchState.shared.refreshRuntimeMetrics()
        }
    }

    // MARK: - Adopt / Merge, Discard, and Needs-You Resolution

    @discardableResult
    func adoptWorker(_ worker: FleetWorkerRecord, removeAfterMerge: Bool = false, chat: ChatStore? = nil) -> MergeOutcome? {
        guard let db, let workspaces else { return nil }
        guard !EditorRegistry.shared.hasDraft(in: worker.worktreeId),
              !runs.contains(where: { $0.id == worker.runId && EditorRegistry.shared.hasDraft(in: $0.parentWorktreeId) })
        else {
            lastError = String(localized: "工作区中有未保存的文件，请先保存或关闭文件。")
            return nil
        }
        stopWorkerExecution(worker, chat: chat)
        do {
            let outcome = try workspaces.adoptFleetWorker(worker, message: "Orkyn Fleet: adopt \(worker.role)",
                                                            remove: removeAfterMerge)
            if worker.nativeSessionID == nil {
                let notice = MailboxMessage(
                    runId: worker.runId, workerId: worker.id, worktreeId: worker.worktreeId,
                    fromName: "Orkyn 分配台", kind: .result, title: "已采纳并合并「\(worker.role)」",
                    body: "\(outcome.sourceBranch) -> \(outcome.targetBranch)", resolved: true
                )
                try db.addMailboxMessage(notice)
            } else {
                advance(worker.runId)
            }
            reload()
            WorkbenchState.shared.reload(chat: chat)
            lastError = nil
            return outcome
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    func discardWorker(_ worker: FleetWorkerRecord, chat: ChatStore? = nil) {
        guard let db, let workspaces else { return }
        guard EditorRegistry.shared.closeTree(worker.worktreeId) else {
            lastError = String(localized: "工作区中有未保存的文件，请先保存或关闭文件。")
            return
        }
        stopWorkerExecution(worker, chat: chat)
        do {
            try workspaces.checkFleetWorker(worker, merging: false)
            try workspaces.removeWorktree(selector: "id:\(worker.worktreeId)", force: true)
            var updated = worker
            updated.status = .discarded
            updated.updatedAt = Date()
            try db.upsertFleetWorker(updated)
            reload()
            WorkbenchState.shared.reload(chat: chat)
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    func postNeedsYou(runId: String, workerId: String? = nil, worktreeId: String? = nil, from: String, title: String, body: String) {
        guard let db else { return }
        let msg = MailboxMessage(
            runId: runId,
            workerId: workerId,
            worktreeId: worktreeId,
            fromName: from,
            kind: .needsYou,
            title: title,
            body: body
        )
        try? db.addMailboxMessage(msg)
        reload()
    }

    func resolveMailbox(_ item: MailboxMessage, approve: Bool, replyText: String = "", chat: ChatStore? = nil) {
        guard let db else { return }
        if item.kind == .approval {
            guard let chat, let request = chat.approvals.first(where: { $0.mailboxID == item.id }) else {
                try? db.resolveMailboxMessage(id: item.id, resolution: "expired")
                reload()
                return
            }
            chat.answerApproval(request.id, approve)
        } else if let worker = workers.first(where: { $0.id == item.workerId }) {
            let reply = replyText.trimmingCharacters(in: .whitespacesAndNewlines)
            if let handle = worker.terminalHandle, let session = TerminalManager.shared.session(handle: handle), session.info.running {
                session.write(reply.isEmpty ? (approve ? "y" : "n") : reply, enter: true)
            } else if worker.runner == .pelorusLocal, let convId = worker.conversationId, let chat, !reply.isEmpty {
                chat.send(reply, to: convId)
            }
        } else if let botRun = BotOrchestrator.shared.runs.first(where: { $0.id == item.runId }) {
            let reply = replyText.trimmingCharacters(in: .whitespacesAndNewlines)
            if let handle = botRun.terminalHandle, let session = TerminalManager.shared.session(handle: handle), session.info.running {
                session.write(reply.isEmpty ? (approve ? "y" : "n") : reply, enter: true)
            } else if let convId = botRun.conversationId, let chat {
                if !reply.isEmpty {
                    chat.send(reply, to: convId)
                }
            }
        }
        let note = replyText.isEmpty ? (approve ? "approved" : "rejected") : replyText
        try? db.resolveMailboxMessage(id: item.id, resolution: note)
        reload()
    }

    private func stopWorkerExecution(_ worker: FleetWorkerRecord, chat: ChatStore?) {
        if worker.runner == .pelorusLocal, let convId = worker.conversationId {
            chat?.stop(convId)
        }
        if let handle = worker.terminalHandle {
            TerminalManager.shared.closeSession(handle: handle)
        }
    }

    nonisolated static func cleanTail(_ raw: String, lines count: Int = 6, limit: Int = 260) -> String {
        var s = raw.replacingOccurrences(of: "\r\n", with: "\n")
        s = s.replacingOccurrences(of: #"\x1B\][^\x07\x1B]*(?:\x07|\x1B\\)"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\x1B\[[0-9;?]*[ -/]*[@-~]"#, with: "", options: .regularExpression)
        let lines = s.split(separator: "\n", omittingEmptySubsequences: true).suffix(count)
        return String(lines.joined(separator: "\n").suffix(limit))
    }
}
