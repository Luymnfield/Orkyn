import Foundation
import ToolulaCore

enum TaskHubFilter: String, CaseIterable, Identifiable {
    case all
    case needsYou
    case waiting
    case running
    case done

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: return String(localized: "全部")
        case .needsYou: return String(localized: "需要我")
        case .waiting: return String(localized: "等待中")
        case .running: return String(localized: "进行中")
        case .done: return String(localized: "已完成")
        }
    }
}

enum TaskHubKind: String, CaseIterable, Identifiable {
    case all
    case agent
    case fleet
    case bot
    case repair
    case position

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: return String(localized: "全部类型")
        case .agent: return "Agent"
        case .fleet: return "Fleet"
        case .bot: return "Bot"
        case .position: return String(localized: "岗位")
        case .repair: return "PR"
        }
    }
}

struct TaskHubAction: Equatable {
    enum Kind: Equatable {
        case openRequests
        case manageClaude
        case openPositions(String)
        case openFleet(String)
        case openSession(String, NativeAgent, UUID)
        case openBot(String)
        case openWorkspace(String)
        case openDiff(String)
        case cancelSession(UUID)
        case cancelFleetWorker(String)
        case retryCheck(String)
    }

    let title: String
    let icon: String?
    let prominent: Bool
    let kind: Kind

    init(_ title: String, icon: String? = nil, prominent: Bool = false, kind: Kind) {
        self.title = title
        self.icon = icon
        self.prominent = prominent
        self.kind = kind
    }
}

struct TaskHubItem: Identifiable, Equatable {
    enum Tone: Equatable {
        case attention
        case waiting
        case live
        case review
        case done
        case muted
    }

    enum Source: Equatable {
        case session(String, UUID)
        case worker(String)
        case assignment(String, Int)
        case bot(String)
        case repair(String)
        case position(String)
        case chatApprovals, automationApproval
    }

    let id: String
    let source: Source
    let kind: TaskHubKind
    let bucket: TaskHubFilter
    let priority: Int
    let tone: Tone
    let icon: String
    let title: String
    let who: String
    let context: String
    let projectId: String?
    let statusLabel: String
    let detail: String
    let badgeText: String?
    let chain: [NativeAgent]
    let updatedAt: Date?
    let primaryAction: TaskHubAction
    let secondaryAction: TaskHubAction?
    let searchText: String
    var failedTurn: String?

    var archiveKey: String? {
        guard bucket == .done, tone != .review else { return nil }
        return id + "/" + String(updatedAt?.timeIntervalSince1970 ?? 0)
    }
}

struct TaskHubSnapshot: Equatable {
    let items: [TaskHubItem]
    let counts: [TaskHubFilter: Int]
    let pendingCount: Int
    var attentionCount: Int { counts[.needsYou, default: 0] }
    var runningCount: Int { counts[.running, default: 0] }

    func filtered(filter: TaskHubFilter, kind: TaskHubKind, projectId: String?, query: String) -> [TaskHubItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let terms = trimmed.split(separator: " ").map(String.init)
        return items.filter { item in
            if filter != .all && item.bucket != filter { return false }
            if kind != .all && item.kind != kind { return false }
            if let projectId, item.projectId != projectId { return false }
            if !terms.isEmpty && !terms.allSatisfy({ item.searchText.contains($0) }) { return false }
            return true
        }
    }
}

enum TaskHubBuilder {
    static func build(
        projects: [ProjectRecord],
        worktrees: [WorktreeRecord],
        activeAgents: [AgentRuntime.Active],
        agentReviews: [AgentRuntime.Review],
        sessions: [TaskSession],
        runs: [FleetRunRecord],
        workers: [FleetWorkerRecord],
        plans: [String: FleetPlan],
        meters: [String: FleetMeter],
        checks: [String: FleetCheck],
        checkpoints: [String: FleetCheckpoint],
        progress: [String: AgentProgress],
        recoveries: [String: [FleetRecoveryRecord]] = [:],
        advanceErrors: [String: String],
        bots: [BotRecord],
        botRuns: [BotRunRecord],
        pendingBotIDs: Set<String>,
        waitingBotIDs: Set<String>,
        backgroundBotIDs: Set<String>,
        unpublishedBotRunIDs: Set<String>,
        pendingRepairs: [GitHubRepair],
        chatApprovalCount: Int,
        hasAutomationApproval: Bool,
        fleetRequestCount: Int = 0,
        replyCount: Int? = nil,
        standaloneProgress: [UUID: AgentProgress] = [:],
        archives: Set<String> = [],
        positionWork: [PositionWork] = [],
        savedSessionLimit: Int = 12
    ) -> TaskHubSnapshot {
        let projectNames = Dictionary(uniqueKeysWithValues: projects.map { ($0.id, $0.name) })
        let treeMap = Dictionary(uniqueKeysWithValues: worktrees.map { ($0.id, $0) })
        let runMap = Dictionary(uniqueKeysWithValues: runs.map { ($0.id, $0) })
        let activeMap = Dictionary(uniqueKeysWithValues: activeAgents.map { ($0.id, $0) })
        let reviewMap = Dictionary(grouping: agentReviews, by: \.sessionId)
        let botMap = Dictionary(uniqueKeysWithValues: bots.map { ($0.id, $0) })
        let sessionMap = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0) })

        var items: [TaskHubItem] = []
        var fleetSessionIDs = Set<UUID>()
        var seenSessions = Set<UUID>()

        func locationText(projectId: String?, tree: WorktreeRecord?, branch: String? = nil) -> String {
            let pName = projectId.flatMap { projectNames[$0] }
            let bName = branch ?? tree?.branch ?? tree?.displayName ?? tree?.name
            let parts = [pName, bName].compactMap { value -> String? in
                guard let value, !value.isEmpty else { return nil }
                return value
            }
            if parts.count == 2 && parts[0] == parts[1] { return parts[0] }
            return parts.joined(separator: " · ")
        }

        func oneLine(_ text: String, limit: Int = 140) -> String {
            let compact = text
                .replacingOccurrences(of: "\r\n", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard compact.count > limit else { return compact }
            return String(compact.prefix(limit)) + "…"
        }

        func makeItem(
            id: String,
            source: TaskHubItem.Source,
            kind: TaskHubKind,
            bucket: TaskHubFilter,
            priority: Int,
            tone: TaskHubItem.Tone,
            icon: String,
            title: String,
            who: String,
            context: String,
            projectId: String?,
            statusLabel: String,
            detail: String,
            badgeText: String? = nil,
            chain: [NativeAgent] = [],
            updatedAt: Date? = nil,
            primaryAction: TaskHubAction,
            secondaryAction: TaskHubAction? = nil,
            extraKeywords: String = ""
        ) -> TaskHubItem {
            let search = [title, who, context, statusLabel, detail, badgeText ?? "", extraKeywords]
                .joined(separator: " ")
                .lowercased()
            return TaskHubItem(
                id: id, source: source, kind: kind, bucket: bucket, priority: priority, tone: tone, icon: icon,
                title: title, who: who, context: context, projectId: projectId, statusLabel: statusLabel,
                detail: detail, badgeText: badgeText, chain: chain, updatedAt: updatedAt,
                primaryAction: primaryAction, secondaryAction: secondaryAction, searchText: search
            )
        }

        // 1. Fleet workers (absorb their native sessions & reviews to avoid duplicates).
        let workersByRun = Dictionary(grouping: workers, by: \.runId)
        for worker in workers {
            let run = runMap[worker.runId]
            let plan = plans[worker.runId]
            let tree = treeMap[worker.worktreeId]
            let projectId = run?.projectId ?? tree?.projectId
            let meter = meters[worker.runId]
            let check = checks[worker.id]
            let cp = checkpoints[worker.id]
            let auto = progress[worker.id]
            let budgetPaused = meter?.paused == true && [.queued, .running].contains(worker.status)
            let sessionID = worker.nativeSessionID
            if let sessionID { fleetSessionIDs.insert(sessionID) }
            let live = sessionID.flatMap { activeMap[$0] }
            let pendingReview = sessionID.flatMap { reviewMap[$0]?.first }

            let chain: [NativeAgent] = {
                guard let plan else { return [] }
                let backups = plan.backupChain
                return backups.isEmpty ? [] : [plan.provider] + backups
            }()
            let hops = recoveries[worker.id] ?? []
            let activeHop = hops.last(where: { $0.successor != nil })
            let failedHop = activeHop == nil ? hops.last(where: { $0.error != nil }) : nil

            let runnerName: String = {
                if worker.runner == .custom, !worker.modelId.isEmpty { return worker.modelId }
                return worker.runner.displayName
            }()
            let diffBadge: String? = {
                var parts: [String] = []
                if let activeHop {
                    parts.append(String(localized: "已接管 #\(String(activeHop.hop))"))
                } else if failedHop != nil {
                    parts.append(String(localized: "接管失败"))
                }
                if worker.changedFileCount > 0 {
                    parts.append("\(worker.changedFileCount) files +\(worker.additions) -\(worker.deletions)")
                }
                return parts.isEmpty ? nil : parts.joined(separator: " · ")
            }()

            let bucket: TaskHubFilter
            let priority: Int
            let tone: TaskHubItem.Tone
            let statusLabel: String
            let detail: String
            let primary: TaskHubAction
            var secondary: TaskHubAction? = nil

            let openSessionOrWorkspace: TaskHubAction = {
                if let sid = sessionID, let provider = NativeAgent(rawValue: worker.runner.rawValue) {
                    return TaskHubAction(String(localized: "打开会话"), icon: "arrow.up.right", kind: .openSession(worker.worktreeId, provider, sid))
                }
                return TaskHubAction(String(localized: "打开工作区"), icon: "folder", kind: .openWorkspace(worker.worktreeId))
            }()

            if live?.manuallyPaused == true {
                bucket = .waiting; priority = 2; tone = .waiting
                statusLabel = String(localized: "已暂停")
                detail = String(localized: "已保留轮次，选择任务后可恢复。")
                primary = openSessionOrWorkspace
                secondary = TaskHubAction(String(localized: "停止"), kind: .cancelFleetWorker(worker.id))
            } else if pendingReview != nil || live?.state == .awaitingApproval || worker.status == .needsUser {
                bucket = .needsYou
                priority = 0
                tone = .attention
                statusLabel = String(localized: "等待审批")
                detail = oneLine(pendingReview?.detail ?? cp?.blocker ?? worker.summary)
                primary = TaskHubAction(String(localized: "去审批"), icon: "hand.raised", prominent: true, kind: .openRequests)
                secondary = openSessionOrWorkspace
            } else if budgetPaused {
                bucket = .needsYou
                priority = 1
                tone = .attention
                statusLabel = String(localized: "预算暂停")
                detail = String(localized: "已达预算上限，调整预算后可继续派发。")
                primary = TaskHubAction(String(localized: "调整预算"), icon: "slider.horizontal.3", prominent: true, kind: .openFleet(worker.runId))
                secondary = openSessionOrWorkspace
            } else if live?.state == .waitingCredit {
                bucket = .waiting
                priority = 2
                tone = .waiting
                statusLabel = String(localized: "等待余额")
                detail = String(localized: "等待 Claude 账号余额恢复后继续。")
                primary = TaskHubAction(String(localized: "管理账号"), icon: "person.crop.circle", prominent: true, kind: .manageClaude)
                secondary = openSessionOrWorkspace
            } else if worker.status == .failed || auto?.state == .interrupted {
                bucket = .needsYou
                priority = 1
                tone = .attention
                statusLabel = auto?.state == .interrupted ? String(localized: "已中断") : String(localized: "执行失败")
                detail = oneLine(cp?.blocker ?? (auto?.lastResponse.isEmpty == false ? auto!.lastResponse : worker.summary))
                primary = TaskHubAction(String(localized: "打开核查"), icon: "exclamationmark.triangle", prominent: true, kind: openSessionOrWorkspace.kind)
                secondary = TaskHubAction(String(localized: "分配台"), kind: .openFleet(worker.runId))
            } else if let check, [.conflict, .failed, .changesRequested, .error].contains(check.state), worker.status == .inReview {
                bucket = .needsYou
                priority = 1
                tone = .attention
                statusLabel = checkStateLabel(check.state)
                detail = oneLine(!check.review.isEmpty ? check.review : (!check.detail.isEmpty ? check.detail : check.log))
                primary = TaskHubAction(String(localized: "重试检查"), icon: "arrow.clockwise", prominent: true, kind: .retryCheck(worker.id))
                secondary = TaskHubAction(String(localized: "查看改动"), kind: .openDiff(worker.worktreeId))
            } else if let blocker = cp?.blocker, !blocker.isEmpty, worker.status != .merged, worker.status != .discarded {
                bucket = .needsYou
                priority = 1
                tone = .attention
                statusLabel = String(localized: "有阻塞")
                detail = oneLine(blocker)
                primary = TaskHubAction(String(localized: "打开核查"), icon: "arrow.up.right", prominent: true, kind: openSessionOrWorkspace.kind)
                secondary = TaskHubAction(String(localized: "分配台"), kind: .openFleet(worker.runId))
            } else if worker.status == .running || live?.state == .running || live?.state == .stopping || (check != nil && [.queued, .testing, .awaitingReview, .reviewing, .repairing].contains(check!.state)) {
                bucket = .running
                priority = 3
                tone = .live
                if live?.state == .stopping {
                    statusLabel = String(localized: "正在停止")
                } else if let check, [.testing, .reviewing, .repairing].contains(check.state) {
                    statusLabel = checkStateLabel(check.state)
                } else {
                    statusLabel = String(localized: "运行中")
                }
                detail = oneLine(cp?.next ?? (auto?.lastResponse.isEmpty == false ? auto!.lastResponse : worker.summary))
                primary = openSessionOrWorkspace
                secondary = sessionID != nil
                    ? TaskHubAction(String(localized: "停止"), icon: "stop.circle", kind: .cancelFleetWorker(worker.id))
                    : TaskHubAction(String(localized: "分配台"), kind: .openFleet(worker.runId))
            } else if worker.status == .queued || live?.state == .queued {
                bucket = .waiting
                priority = 4
                tone = .waiting
                statusLabel = String(localized: "排队中")
                detail = live?.waitsForCheckout == true
                    ? String(localized: "等待同一工作区的其他任务完成。")
                    : oneLine(worker.summary)
                primary = openSessionOrWorkspace
                secondary = sessionID != nil
                    ? TaskHubAction(String(localized: "取消"), icon: "xmark.circle", kind: .cancelFleetWorker(worker.id))
                    : TaskHubAction(String(localized: "分配台"), kind: .openFleet(worker.runId))
            } else if worker.status == .inReview {
                bucket = .done
                priority = 5
                tone = .review
                statusLabel = check?.state == .passed ? String(localized: "验收通过") : String(localized: "待验收")
                detail = oneLine(check?.review.isEmpty == false ? check!.review : (cp?.verification ?? worker.summary))
                primary = TaskHubAction(String(localized: "查看改动"), icon: "doc.text.magnifyingglass", prominent: true, kind: .openDiff(worker.worktreeId))
                secondary = TaskHubAction(String(localized: "去采纳"), kind: .openFleet(worker.runId))
            } else if worker.status == .merged {
                bucket = .done
                priority = 6
                tone = .done
                statusLabel = String(localized: "已合并")
                detail = oneLine(cp?.done ?? worker.summary)
                primary = TaskHubAction(String(localized: "分配台"), kind: .openFleet(worker.runId))
            } else {
                bucket = .done
                priority = 7
                tone = .muted
                statusLabel = String(localized: "已丢弃")
                detail = oneLine(worker.summary)
                primary = TaskHubAction(String(localized: "分配台"), kind: .openFleet(worker.runId))
            }

            let runTitle = run?.title ?? "Fleet"
            items.append(makeItem(
                id: "worker-\(worker.id)", source: .worker(worker.id),
                kind: .fleet,
                bucket: bucket,
                priority: priority,
                tone: tone,
                icon: "square.stack.3d.up",
                title: "\(worker.role) · \(runTitle)",
                who: "Fleet · \(runnerName)",
                context: locationText(projectId: projectId, tree: tree, branch: worker.branch),
                projectId: projectId,
                statusLabel: statusLabel,
                detail: detail.isEmpty ? String(localized: "等待输出…") : detail,
                badgeText: diffBadge,
                chain: chain,
                updatedAt: auto?.date ?? cp?.date ?? worker.updatedAt,
                primaryAction: primary,
                secondaryAction: secondary,
                extraKeywords: "\(worker.id) \(worker.runId) \(run?.prompt.prefix(160) ?? "")"
            ))
        }

        // 1b. Unstarted tasks in active Fleet plans (so the user sees what remains).
        for (runId, plan) in plans {
            guard let run = runMap[runId], run.status != .archived else { continue }
            let runWorkers = workersByRun[runId] ?? []
            let started = Set(runWorkers.map(\.id))
            let merged = Set(runWorkers.filter { $0.status == .merged }.map(\.id))
            let meterPaused = meters[runId]?.paused == true
            let advErr = advanceErrors[runId]
            let tree = treeMap[plan.parentId]
            for task in plan.proposal.tasks where !started.contains(plan.workerId(task.id)) {
                let waitingDeps = task.dependsOn.filter { !merged.contains(plan.workerId($0)) }
                let ready = waitingDeps.isEmpty
                let needsAction = ready && (meterPaused || advErr != nil || !plan.automatic)
                let statusLabel: String
                let detail: String
                if !ready {
                    statusLabel = String(localized: "等待前置")
                    detail = String(localized: "等待前置任务合并：\(waitingDeps.map { "#\($0)" }.joined(separator: ", "))")
                } else if meterPaused {
                    statusLabel = String(localized: "预算暂停")
                    detail = String(localized: "已达预算上限，调整后可启动。")
                } else if let advErr {
                    statusLabel = String(localized: "自动推进暂停")
                    detail = oneLine(advErr)
                } else if !plan.automatic {
                    statusLabel = String(localized: "可启动")
                    detail = oneLine(task.task)
                } else {
                    statusLabel = String(localized: "待派发")
                    detail = oneLine(task.task)
                }
                items.append(makeItem(
                    id: "plan-\(runId)-\(task.id)", source: .assignment(runId, task.id),
                    kind: .fleet,
                    bucket: needsAction ? .needsYou : .waiting,
                    priority: needsAction ? 1 : 4,
                    tone: needsAction ? .attention : .waiting,
                    icon: "circle.dashed",
                    title: "#\(task.id) \(task.role) · \(plan.proposal.title)",
                    who: "Fleet · \(plan.provider.name)",
                    context: locationText(projectId: run.projectId, tree: tree),
                    projectId: run.projectId,
                    statusLabel: statusLabel,
                    detail: detail,
                    chain: plan.backupChain.isEmpty ? [] : [plan.provider] + plan.backupChain,
                    updatedAt: run.updatedAt,
                    primaryAction: TaskHubAction(
                        needsAction ? String(localized: "去启动") : String(localized: "分配台"),
                        icon: "arrow.right",
                        prominent: needsAction,
                        kind: .openFleet(runId)
                    )
                ))
            }
        }

        // 2. Standalone active native agent sessions.
        for job in activeAgents where !fleetSessionIDs.contains(job.id) {
            seenSessions.insert(job.id)
            let tree = treeMap[job.worktreeId]
            let review = reviewMap[job.id]?.first
            let session = sessionMap[job.id]
            let title = job.title.isEmpty ? job.provider.name : job.title
            let bucket: TaskHubFilter
            let priority: Int
            let tone: TaskHubItem.Tone
            let statusLabel: String
            let detail: String
            let primary: TaskHubAction
            var secondary: TaskHubAction? = TaskHubAction(String(localized: "打开会话"), icon: "arrow.up.right", kind: .openSession(job.worktreeId, job.provider, job.id))

            if job.manuallyPaused == true {
                bucket = .waiting; priority = 2; tone = .waiting
                statusLabel = String(localized: "已暂停")
                detail = String(localized: "已保留轮次，选择任务后可恢复。")
                primary = secondary!
                secondary = TaskHubAction(String(localized: "停止"), kind: .cancelSession(job.id))
            } else {
                switch job.state {
                case .awaitingApproval:
                    bucket = .needsYou
                    priority = 0
                    tone = .attention
                    statusLabel = String(localized: "等待审批")
                    detail = oneLine(review?.detail ?? String(localized: "等待确认工具操作或执行请求。"))
                    primary = TaskHubAction(String(localized: "去审批"), icon: "hand.raised", prominent: true, kind: .openRequests)
                case .waitingCredit:
                    bucket = .waiting
                    priority = 2
                    tone = .waiting
                    statusLabel = String(localized: "等待余额")
                    detail = String(localized: "等待 Claude 账号余额恢复后继续原任务。")
                    primary = TaskHubAction(String(localized: "管理账号"), icon: "person.crop.circle", prominent: true, kind: .manageClaude)
                case .running:
                    bucket = .running
                    priority = 3
                    tone = .live
                    statusLabel = String(localized: "运行中")
                    detail = session?.issue.map { String(localized: "关联任务 \($0)") } ?? String(localized: "正在后台执行…")
                    primary = secondary!
                    secondary = TaskHubAction(String(localized: "停止"), icon: "stop.circle", kind: .cancelSession(job.id))
                case .stopping:
                    bucket = .running
                    priority = 3
                    tone = .waiting
                    statusLabel = String(localized: "正在停止")
                    detail = String(localized: "正在安全停止当前轮次…")
                    primary = secondary!
                    secondary = nil
                case .queued:
                    bucket = .waiting
                    priority = 4
                    tone = .waiting
                    statusLabel = String(localized: "排队中")
                    if job.waitsForCheckout == true {
                        detail = String(localized: "等待同一工作区的任务结束。")
                    } else if let ahead = job.ahead, ahead > 0 {
                        detail = String(localized: "前方还有 \(String(ahead)) 个任务。")
                    } else {
                        detail = String(localized: "等待可用执行名额。")
                    }
                    primary = secondary!
                    secondary = TaskHubAction(String(localized: "取消"), icon: "xmark.circle", kind: .cancelSession(job.id))
                }
            }
            items.append(makeItem(
                id: "agent-\(job.id)", source: .session(job.worktreeId, job.id),
                kind: .agent,
                bucket: bucket,
                priority: priority,
                tone: tone,
                icon: "chevron.left.forwardslash.chevron.right",
                title: title,
                who: job.provider.name,
                context: locationText(projectId: tree?.projectId, tree: tree),
                projectId: tree?.projectId,
                statusLabel: statusLabel,
                detail: detail,
                badgeText: session?.issue,
                primaryAction: primary,
                secondaryAction: secondary,
                extraKeywords: "\(job.id) \(job.state.rawValue)"
            ))
        }

        // 3. GitHub PR auto-repairs.
        for repair in pendingRepairs {
            let tree = repair.worktreeId.flatMap { treeMap[$0] }
            let checksText = repair.failedChecks.isEmpty
                ? String(localized: "检查失败，批准后在隔离工作区修复。")
                : repair.failedChecks.prefix(2).joined(separator: " · ")
            let statusLabel: String
            let priority: Int
            switch repair.status {
            case .pending: statusLabel = String(localized: "待批准修复"); priority = 0
            case .preparing: statusLabel = String(localized: "准备中"); priority = 3
            case .failed: statusLabel = String(localized: "修复失败"); priority = 1
            default: statusLabel = repair.status.rawValue; priority = 4
            }
            items.append(makeItem(
                id: "repair-\(repair.id)", source: .repair(repair.id),
                kind: .repair,
                bucket: repair.status == .preparing ? .running : .needsYou,
                priority: priority,
                tone: repair.status == .preparing ? .live : .attention,
                icon: "wrench.and.screwdriver",
                title: "PR #\(repair.number) · \(repair.title.isEmpty ? repair.repo : repair.title)",
                who: "PR · \(repair.provider.name)",
                context: "\(repair.repo) · \(repair.headSHA.prefix(8))",
                projectId: tree?.projectId,
                statusLabel: statusLabel,
                detail: oneLine(repair.error ?? checksText),
                primaryAction: TaskHubAction(
                    repair.status == .preparing ? String(localized: "查看详情") : String(localized: "去审批"),
                    icon: "wrench.and.screwdriver",
                    prominent: repair.status != .preparing,
                    kind: .openRequests
                )
            ))
        }

        // 4. Bot runs (active, pending approval, waiting credit, unpublished replies, and recent history).
        for (index, job) in botRuns.enumerated() {
            // Limit history only. Active runs and outstanding actions can outlive many newer runs.
            if index >= 30, !archives.contains("bot-" + job.id + "/" + String(job.startedAt.timeIntervalSince1970)),
               ![.queued, .running, .needsUser].contains(job.status),
               !waitingBotIDs.contains(job.id), !unpublishedBotRunIDs.contains(job.id),
               !pendingBotIDs.contains(job.id) { continue }
            let bot = botMap[job.botId]
            let botName = bot?.name ?? job.botId
            let tree = job.worktreeId.flatMap { treeMap[$0] }
            let projectId = bot?.projectId ?? tree?.projectId
            let title = job.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "\(botName) · \(job.triggerReason)"
                : "\(botName) · \(oneLine(job.summary, limit: 60))"
            let isPending = pendingBotIDs.contains(job.id) || (job.status == .queued && !backgroundBotIDs.contains(job.id))
            let isWaiting = waitingBotIDs.contains(job.id)
            let hasReply = unpublishedBotRunIDs.contains(job.id)

            let bucket: TaskHubFilter
            let priority: Int
            let tone: TaskHubItem.Tone
            let statusLabel: String
            let detail: String
            let primary: TaskHubAction
            var secondary: TaskHubAction? = nil

            if isPending {
                bucket = .needsYou; priority = 0; tone = .attention
                statusLabel = String(localized: "等待审批")
                detail = oneLine(job.triggerReason)
                primary = TaskHubAction(String(localized: "去审批"), icon: "hand.raised", prominent: true, kind: .openRequests)
                secondary = TaskHubAction(String(localized: "查看记录"), kind: .openBot(job.id))
            } else if hasReply {
                bucket = .needsYou; priority = 0; tone = .attention
                statusLabel = String(localized: "回复待确认")
                detail = String(localized: "执行结果已生成回复草稿，等待确认发布。")
                primary = TaskHubAction(String(localized: "去处理"), icon: "arrowshape.turn.up.left", prominent: true, kind: .openRequests)
                secondary = TaskHubAction(String(localized: "查看记录"), kind: .openBot(job.id))
            } else if isWaiting {
                bucket = .waiting; priority = 2; tone = .waiting
                statusLabel = String(localized: "等待余额")
                detail = String(localized: "等待 Claude 余额恢复后自动继续。")
                primary = TaskHubAction(String(localized: "管理账号"), icon: "person.crop.circle", prominent: true, kind: .manageClaude)
                secondary = TaskHubAction(String(localized: "查看记录"), kind: .openBot(job.id))
            } else if job.status == .running {
                bucket = .running; priority = 3; tone = .live
                statusLabel = String(localized: "运行中")
                detail = oneLine(job.triggerReason)
                primary = TaskHubAction(String(localized: "查看记录"), icon: "arrow.up.right", kind: .openBot(job.id))
            } else if job.status == .queued {
                bucket = .waiting; priority = 4; tone = .waiting
                statusLabel = String(localized: "排队中")
                detail = oneLine(job.triggerReason)
                primary = TaskHubAction(String(localized: "查看记录"), kind: .openBot(job.id))
            } else if job.status == .failed || job.status == .needsUser {
                bucket = .needsYou; priority = 1; tone = .attention
                statusLabel = job.status == .failed ? String(localized: "执行失败") : String(localized: "待处理")
                detail = oneLine(job.summary.isEmpty ? job.triggerReason : job.summary)
                primary = TaskHubAction(String(localized: "查看记录"), icon: "exclamationmark.triangle", prominent: true, kind: .openBot(job.id))
            } else {
                bucket = .done
                priority = 6
                tone = job.status == .completed ? .done : .muted
                statusLabel = TaskLink.status(job.status.rawValue)
                detail = oneLine(job.triggerReason)
                primary = TaskHubAction(String(localized: "查看记录"), kind: .openBot(job.id))
            }

            items.append(makeItem(
                id: "bot-\(job.id)", source: .bot(job.id),
                kind: .bot,
                bucket: bucket,
                priority: priority,
                tone: tone,
                icon: "cpu",
                title: title,
                who: "Bot · \(botName)",
                context: locationText(projectId: projectId, tree: tree, branch: job.branch),
                projectId: projectId,
                statusLabel: statusLabel,
                detail: detail,
                updatedAt: job.startedAt,
                primaryAction: primary,
                secondaryAction: secondary,
                extraKeywords: "\(job.id) \(job.status.rawValue)"
            ))
        }

        // 5. Chat & Automation approvals (only when pending).
        if chatApprovalCount > 0 {
            items.append(makeItem(
                id: "chat-approvals", source: .chatApprovals,
                kind: .agent,
                bucket: .needsYou,
                priority: 0,
                tone: .attention,
                icon: "bubble.left",
                title: String(localized: "对话工具操作待确认 (\(String(chatApprovalCount)))"),
                who: String(localized: "对话"),
                context: "",
                projectId: nil,
                statusLabel: String(localized: "等待审批"),
                detail: String(localized: "请确认是否允许对话中的工具调用。"),
                primaryAction: TaskHubAction(String(localized: "去审批"), icon: "hand.raised", prominent: true, kind: .openRequests)
            ))
        }
        if hasAutomationApproval {
            items.append(makeItem(
                id: "automation-approval", source: .automationApproval,
                kind: .bot,
                bucket: .needsYou,
                priority: 0,
                tone: .attention,
                icon: "clock",
                title: String(localized: "定时任务等待确认"),
                who: String(localized: "自动化"),
                context: "",
                projectId: nil,
                statusLabel: String(localized: "等待审批"),
                detail: String(localized: "批准后才会执行此次自动化任务。"),
                primaryAction: TaskHubAction(String(localized: "去审批"), icon: "hand.raised", prominent: true, kind: .openRequests)
            ))
        }

        // The job's private workspace holds its records. Project filters should follow the
        // checkout it was hired for, including when that checkout is a secondary worktree.
        for work in positionWork {
            let tree = work.position.projectPath.flatMap { path in worktrees.first { $0.path == path } }
                ?? treeMap[work.position.worktreeId]
            let bucket: TaskHubFilter = work.review ? .needsYou : work.done ? .done : work.running ? .running : .waiting
            items.append(makeItem(
                id: work.id, source: .position(work.id), kind: .position, bucket: bucket,
                priority: work.review ? 0 : work.done ? 6 : work.running ? 3 : 4,
                tone: work.review ? .attention : work.done ? .done : work.running ? .live : .waiting,
                icon: "person.text.rectangle", title: work.title, who: work.position.name,
                context: locationText(projectId: tree?.projectId, tree: tree), projectId: tree?.projectId,
                statusLabel: work.review ? String(localized: "待确认") : bucket.title,
                detail: oneLine(work.detail), updatedAt: work.updated,
                primaryAction: TaskHubAction(String(localized: "查看岗位"), kind: .openPositions(work.position.id))
            ))
        }

        // 6. Recent saved standalone agent sessions (bounded so finished history stays calm).
        var visibleHistory = 0
        for session in sessions where !fleetSessionIDs.contains(session.id) && !seenSessions.contains(session.id) && treeMap[session.tree] != nil {
            if !archives.contains(session.archiveKey) {
                guard visibleHistory < savedSessionLimit else { continue }
                visibleHistory += 1
            }
            seenSessions.insert(session.id)
            let tree = treeMap[session.tree]
            let last = standaloneProgress[session.id]
            let failed = last?.state == .failed
            items.append(makeItem(
                id: "saved-\(session.id)", source: .session(session.tree, session.id),
                kind: .agent,
                bucket: failed ? .needsYou : .done,
                priority: failed ? 1 : 7,
                tone: failed ? .attention : .muted,
                icon: "chevron.left.forwardslash.chevron.right",
                title: session.title.isEmpty ? session.provider.name : session.title,
                who: session.provider.name,
                context: locationText(projectId: tree?.projectId, tree: tree),
                projectId: tree?.projectId,
                statusLabel: failed ? String(localized: "执行失败") : String(localized: "历史会话"),
                detail: session.issue.map { String(localized: "关联任务 \($0)") } ?? String(localized: "可继续对话或查看自动进度。"),
                badgeText: session.issue,
                updatedAt: session.updated,
                primaryAction: TaskHubAction(String(localized: "打开会话"), icon: "arrow.up.right", kind: .openSession(session.tree, session.provider, session.id)),
                extraKeywords: "\(session.id) \(session.issue ?? "")"
            ))
        }

        for i in items.indices {
            let last: AgentProgress?
            switch items[i].source {
            case .session(_, let id): last = standaloneProgress[id]
            case .worker(let id): last = progress[id]
            default: last = nil
            }
            if last?.state == .failed, last?.unresolved == 0 { items[i].failedTurn = last?.id }
        }
        items.sort { lhs, rhs in
            if lhs.priority != rhs.priority { return lhs.priority < rhs.priority }
            if let ld = lhs.updatedAt, let rd = rhs.updatedAt, ld != rd { return ld > rd }
            if lhs.updatedAt != nil && rhs.updatedAt == nil { return true }
            if lhs.updatedAt == nil && rhs.updatedAt != nil { return false }
            return lhs.title < rhs.title
        }

        var counts: [TaskHubFilter: Int] = [.all: items.count, .needsYou: 0, .waiting: 0, .running: 0, .done: 0]
        for item in items { counts[item.bucket, default: 0] += 1 }
        // The inbox counts cards (including credit waits), the board counts distinct tasks.
        let requests = chatApprovalCount + (hasAutomationApproval ? 1 : 0) + fleetRequestCount
            + pendingBotIDs.count + (replyCount ?? unpublishedBotRunIDs.count)
            + agentReviews.count + pendingRepairs.count
        let waits = activeAgents.filter { $0.state == .waitingCredit }.count
            + botRuns.filter { waitingBotIDs.contains($0.id) }.count
        return TaskHubSnapshot(
            items: items,
            counts: counts,
            pendingCount: requests + waits
        )
    }

    static func checkStateLabel(_ state: FleetCheck.State) -> String {
        switch state {
        case .queued: return String(localized: "等待检查")
        case .testing: return String(localized: "测试中")
        case .awaitingReview: return String(localized: "等待审查")
        case .reviewing: return String(localized: "审查中")
        case .passed: return String(localized: "验收通过")
        case .conflict: return String(localized: "合并冲突")
        case .failed: return String(localized: "测试失败")
        case .changesRequested: return String(localized: "审查要求修改")
        case .error: return String(localized: "检查未完成")
        case .repairing: return String(localized: "自动修复中")
        }
    }
}
