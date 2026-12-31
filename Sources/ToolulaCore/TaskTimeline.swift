import Foundation

public struct TaskTimelineEvent: Identifiable, Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case plan, progress, recovery, checkpoint, check, merged, note, memory, bot, repair
    }

    public enum Category: String, Codable, Sendable, CaseIterable {
        case handoff, progress, quality
    }

    public enum Tone: String, Codable, Sendable {
        case attention, waiting, live, done, info
    }

    public enum Target: Equatable, Codable, Sendable {
        case session(worktreeId: String, provider: NativeAgent, sessionId: UUID)
        case fleet(runId: String)
        case bot(runId: String)
        case workspace(worktreeId: String)
        case memory(projectId: String)
        case requests
    }

    public let id: String
    public let date: Date
    public let kind: Kind
    public let category: Category
    public let tone: Tone
    public let projectId: String?
    public let runId: String?
    public let actor: String
    public let title: String
    public let detail: String
    public let target: Target?
}

public struct TaskRemainingSummary: Identifiable, Equatable, Sendable {
    public let runId: String
    public let title: String
    public let projectId: String
    public let doneCount: Int
    public let totalCount: Int
    public let pendingRoles: [String]

    public var id: String { runId }
}

public struct TaskTimelineSnapshot: Equatable, Sendable {
    public let events: [TaskTimelineEvent]
    public let remaining: [TaskRemainingSummary]

    public init(events: [TaskTimelineEvent], remaining: [TaskRemainingSummary]) {
        self.events = events
        self.remaining = remaining
    }
}

extension ToolulaDatabase {
    public func taskTimeline(projectId: String? = nil, runId: String? = nil, limit: Int = 120) throws -> TaskTimelineSnapshot {
        let projects = try listProjects(includeHidden: true)
        let projectNames = Dictionary(uniqueKeysWithValues: projects.map { ($0.id, $0.name) })
        let trees = try listWorktrees()
        let treeMap = Dictionary(uniqueKeysWithValues: trees.map { ($0.id, $0) })
        let runs = try listFleetRuns()
        let runMap = Dictionary(uniqueKeysWithValues: runs.map { ($0.id, $0) })
        let workers = try listFleetWorkers()
        let workerMap = Dictionary(uniqueKeysWithValues: workers.map { ($0.id, $0) })
        let workersByRun = Dictionary(grouping: workers, by: \.runId)
        let bots = try listBots()
        let botMap = Dictionary(uniqueKeysWithValues: bots.map { ($0.id, $0) })

        func matches(project: String?, run: String?) -> Bool {
            if let projectId, project != projectId { return false }
            if let runId, run != runId { return false }
            return true
        }

        func clip(_ text: String, _ max: Int = 220) -> String {
            let clean = text
                .replacingOccurrences(of: "\r\n", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return AgentHandoff.clip(clean, max)
        }

        func recoveryReason(_ raw: String) -> String {
            switch raw {
            case "quota": return String(localized: "额度耗尽")
            case "worker-exit": return String(localized: "执行器异常退出")
            case "cli-exit": return String(localized: "进程提前退出")
            default: return raw
            }
        }

        var events: [TaskTimelineEvent] = []
        var remaining: [TaskRemainingSummary] = []

        // 1. Fleet plans / runs & remaining summary
        for run in runs where run.status != .archived && matches(project: run.projectId, run: run.id) {
            if let plan = try fleetPlan(runId: run.id) {
                let runWorkers = workersByRun[run.id] ?? []
                let mergedIds = Set(runWorkers.filter { $0.status == .merged }.map(\.id))
                let pending = plan.proposal.tasks
                    .filter { !mergedIds.contains(plan.workerId($0.id)) }
                    .map { "#\($0.id) \($0.role)" }
                if !pending.isEmpty {
                    remaining.append(TaskRemainingSummary(
                        runId: run.id, title: run.title, projectId: run.projectId,
                        doneCount: mergedIds.count, totalCount: plan.proposal.tasks.count,
                        pendingRoles: pending
                    ))
                }
            }
            let pName = projectNames[run.projectId] ?? ""
            events.append(TaskTimelineEvent(
                id: "run-\(run.id)",
                date: run.createdAt,
                kind: .plan,
                category: .progress,
                tone: .info,
                projectId: run.projectId,
                runId: run.id,
                actor: pName.isEmpty ? "Fleet" : "Fleet · \(pName)",
                title: String(localized: "启动计划：\(run.title)"),
                detail: clip(run.prompt, 160),
                target: .fleet(runId: run.id)
            ))
        }

        // 2. Failover hops
        for hop in try fleetRecoveries(runId: runId) {
            let worker = workerMap[hop.workerId]
            let run = worker.flatMap { runMap[$0.runId] }
            let pid = run?.projectId ?? worker.flatMap { treeMap[$0.worktreeId]?.projectId }
            guard matches(project: pid, run: worker?.runId) else { continue }
            let fromName = hop.sourceProvider?.name ?? String(localized: "原助手")
            let role = worker?.role ?? hop.workerId
            let reason = recoveryReason(hop.reason)
            let tone: TaskTimelineEvent.Tone
            let headline: String
            let detail: String
            if let successor = hop.successor, let treeId = worker?.worktreeId {
                tone = .live
                headline = String(localized: "\(role)：\(fromName) → \(hop.target.name)（接管 #\(String(hop.hop))）")
                detail = String(localized: "原因：\(reason)，已在原工作区继续。")
                events.append(TaskTimelineEvent(
                    id: "recovery-\(hop.id)", date: hop.createdAt, kind: .recovery, category: .handoff,
                    tone: tone, projectId: pid, runId: worker?.runId, actor: fromName,
                    title: headline, detail: detail,
                    target: .session(worktreeId: treeId, provider: hop.target, sessionId: successor)
                ))
            } else if let error = hop.error {
                tone = .attention
                headline = String(localized: "\(role)：尝试接管到 \(hop.target.name) 未成功")
                detail = clip(String(localized: "原因：\(reason) · \(error)"))
                events.append(TaskTimelineEvent(
                    id: "recovery-\(hop.id)", date: hop.createdAt, kind: .recovery, category: .handoff,
                    tone: tone, projectId: pid, runId: worker?.runId, actor: hop.target.name,
                    title: headline, detail: detail,
                    target: worker.map { .fleet(runId: $0.runId) }
                ))
            } else {
                tone = .waiting
                headline = String(localized: "\(role)：等待从 \(fromName) 接管至 \(hop.target.name)")
                detail = String(localized: "原因：\(reason)")
                events.append(TaskTimelineEvent(
                    id: "recovery-\(hop.id)", date: hop.createdAt, kind: .recovery, category: .handoff,
                    tone: tone, projectId: pid, runId: worker?.runId, actor: hop.target.name,
                    title: headline, detail: detail,
                    target: worker.map { .fleet(runId: $0.runId) }
                ))
            }
        }

        // 3. Automatic turn progress (bounded recent rows)
        let progressRows = try db.query("""
            SELECT p.worker_id, p.session_id, p.payload, s.worktree_id
            FROM agent_progress p
            LEFT JOIN agent_sessions s ON s.id=p.session_id
            ORDER BY p.rowid DESC LIMIT ?
            """, [.int(Int64(max(limit, 80)))])
        for row in progressRows {
            guard let raw = row.string("payload"),
                  let item = try? JSONDecoder().decode(AgentProgress.self, from: Data(raw.utf8)) else { continue }
            let worker = row.string("worker_id").flatMap { workerMap[$0] }
            let run = worker.flatMap { runMap[$0.runId] }
            let treeId = worker?.worktreeId ?? row.string("worktree_id")
            let pid = run?.projectId ?? treeId.flatMap { treeMap[$0]?.projectId }
            guard matches(project: pid, run: worker?.runId) else { continue }
            let rolePrefix = worker.map { "\($0.role) · " } ?? ""
            let (category, tone, stateText): (TaskTimelineEvent.Category, TaskTimelineEvent.Tone, String) = {
                switch item.state {
                case .running: return (.progress, .live, String(localized: "开始执行"))
                case .returned: return (.progress, .done, String(localized: "已回复，待核实"))
                case .waitingCredit: return (.handoff, .waiting, String(localized: "等待 Claude 余额恢复"))
                case .failed: return (.handoff, .attention, String(localized: "执行失败"))
                case .interrupted: return (.handoff, .attention, String(localized: "执行器中断"))
                case .cancelled: return (.handoff, .info, String(localized: "已取消"))
                case .declined: return (.handoff, .attention, String(localized: "已拒绝"))
                case .transferred: return (.handoff, .live, String(localized: "已交接至下一助手"))
                }
            }()
            var parts: [String] = []
            if !item.files.isEmpty {
                parts.append(String(localized: "改动 \(String(item.files.count)) 处"))
            }
            if item.failed > 0 { parts.append(String(localized: "工具失败 \(String(item.failed))")) }
            if item.unresolved > 0 { parts.append(String(localized: "结果未知 \(String(item.unresolved))")) }
            if !item.lastResponse.isEmpty { parts.append(clip(item.lastResponse, 140)) }
            let target = treeId.map { TaskTimelineEvent.Target.session(worktreeId: $0, provider: item.provider, sessionId: item.session) }
            events.append(TaskTimelineEvent(
                id: "progress-\(item.id)", date: item.date, kind: .progress, category: category, tone: tone,
                projectId: pid, runId: worker?.runId, actor: item.provider.name,
                title: "\(rolePrefix)\(stateText)", detail: parts.joined(separator: " · "), target: target
            ))
        }

        // 4. Authored Fleet checkpoints
        let cpRows = try db.query("SELECT worker_id, payload FROM fleet_checkpoints ORDER BY rowid DESC LIMIT 120")
        for row in cpRows {
            guard let wid = row.string("worker_id"),
                  let raw = row.string("payload"),
                  let cp = try? JSONDecoder().decode(FleetCheckpoint.self, from: Data(raw.utf8)),
                  let worker = workerMap[wid] else { continue }
            let run = runMap[worker.runId]
            let pid = run?.projectId ?? treeMap[worker.worktreeId]?.projectId
            guard matches(project: pid, run: worker.runId) else { continue }
            let detail = cp.blocker.map { String(localized: "阻塞：\($0) · 下一步：\(cp.next)") }
                ?? String(localized: "已完成：\(cp.done) · 下一步：\(cp.next)")
            events.append(TaskTimelineEvent(
                id: "cp-\(wid)-\(cp.revision)", date: cp.date, kind: .checkpoint,
                category: cp.blocker == nil ? .progress : .handoff,
                tone: cp.blocker == nil ? .info : .attention,
                projectId: pid, runId: worker.runId, actor: worker.role,
                title: String(localized: "\(worker.role) · 交接记录 #\(String(cp.revision))"),
                detail: clip(detail), target: .fleet(runId: worker.runId)
            ))
        }

        // 5. Integration checks & reviews
        let checkRows = try db.query("SELECT worker_id, payload FROM fleet_checks ORDER BY rowid DESC LIMIT 100")
        for row in checkRows {
            guard let wid = row.string("worker_id"),
                  let raw = row.string("payload"),
                  let check = try? JSONDecoder().decode(FleetCheck.self, from: Data(raw.utf8)),
                  let worker = workerMap[wid] else { continue }
            let run = runMap[worker.runId]
            let pid = run?.projectId ?? treeMap[worker.worktreeId]?.projectId
            guard matches(project: pid, run: worker.runId) else { continue }
            let (tone, stateText): (TaskTimelineEvent.Tone, String) = {
                switch check.state {
                case .passed: return (.done, String(localized: "验收通过"))
                case .conflict: return (.attention, String(localized: "合并冲突"))
                case .failed: return (.attention, String(localized: "测试失败"))
                case .changesRequested: return (.attention, String(localized: "审查要求修改"))
                case .error: return (.attention, String(localized: "检查未完成"))
                case .repairing: return (.live, String(localized: "自动修复中"))
                case .testing: return (.live, String(localized: "测试中"))
                case .reviewing: return (.live, String(localized: "审查中"))
                case .queued, .awaitingReview: return (.waiting, String(localized: "等待检查"))
                }
            }()
            let detail = clip(!check.review.isEmpty ? check.review : (!check.detail.isEmpty ? check.detail : (check.test?.command ?? "")))
            events.append(TaskTimelineEvent(
                id: "check-\(check.id)", date: check.date, kind: .check, category: .quality, tone: tone,
                projectId: pid, runId: worker.runId, actor: worker.role,
                title: String(localized: "\(worker.role) · \(stateText)"),
                detail: detail, target: .workspace(worktreeId: worker.worktreeId)
            ))
        }

        // 6. Merged receipts
        let receiptRows = try db.query("SELECT worker_id, head, summary FROM fleet_receipts")
        for row in receiptRows {
            guard let wid = row.string("worker_id"),
                  let head = row.string("head"),
                  let worker = workerMap[wid] else { continue }
            let run = runMap[worker.runId]
            let pid = run?.projectId ?? treeMap[worker.worktreeId]?.projectId
            guard matches(project: pid, run: worker.runId) else { continue }
            let summary = row.string("summary") ?? ""
            events.append(TaskTimelineEvent(
                id: "merged-\(wid)", date: worker.updatedAt, kind: .merged, category: .quality, tone: .done,
                projectId: pid, runId: worker.runId, actor: worker.role,
                title: String(localized: "\(worker.role) · 已采纳合并（\(String(head.prefix(8)))）"),
                detail: clip(summary, 160), target: .fleet(runId: worker.runId)
            ))
        }

        // 7. Directed handoff notes & unresolved requests (skip recovery_ duplicates)
        let mailRows = try db.query("""
            SELECT id, run_id, worker_id, worktree_id, from_name, kind, title, body, resolved, created_at
            FROM agent_mailbox
            WHERE id NOT LIKE 'recovery_%' AND (id LIKE 'note_%' OR resolved=0)
            ORDER BY created_at DESC LIMIT 80
            """)
        for row in mailRows {
            guard let id = row.string("id"), let rid = row.string("run_id"),
                  let kind = row.string("kind"), let created = row.date("created_at") else { continue }
            let run = runMap[rid]
            let wid = row.string("worker_id")
            let treeId = row.string("worktree_id") ?? wid.flatMap { workerMap[$0]?.worktreeId }
            let pid = run?.projectId ?? treeId.flatMap { treeMap[$0]?.projectId }
            guard matches(project: pid, run: run == nil ? nil : rid) else { continue }
            let resolved = row.bool("resolved")
            let from = row.string("from_name") ?? "Fleet"
            let title = row.string("title") ?? ""
            let body = row.string("body") ?? ""
            let isApproval = !resolved && (kind == MailboxKind.needsYou.rawValue || kind == MailboxKind.approval.rawValue)
            events.append(TaskTimelineEvent(
                id: "mail-\(id)", date: created, kind: .note,
                category: isApproval ? .handoff : .progress,
                tone: isApproval ? .attention : .info,
                projectId: pid, runId: run?.id, actor: from,
                title: isApproval ? title : "\(from) → \(title)",
                detail: clip(body, 160),
                target: isApproval ? .requests : run.map { .fleet(runId: $0.id) }
            ))
        }

        // 8. Project memory revisions
        if runId == nil {
            let memRows: [SQLRow]
            if let projectId {
                memRows = try db.query("SELECT project_id, revision, body, updated_at FROM project_memory WHERE project_id=? ORDER BY updated_at DESC LIMIT 30",
                                       [.text(projectId)])
            } else {
                memRows = try db.query("SELECT project_id, revision, body, updated_at FROM project_memory ORDER BY updated_at DESC LIMIT 40")
            }
            for row in memRows {
                guard let pid = row.string("project_id"),
                      let rev = row.int("revision").map(Int.init),
                      let date = row.date("updated_at") else { continue }
                let body = row.string("body") ?? ""
                let pName = projectNames[pid] ?? pid
                events.append(TaskTimelineEvent(
                    id: "mem-\(pid)-\(rev)", date: date, kind: .memory, category: .quality, tone: .info,
                    projectId: pid, runId: nil, actor: pName,
                    title: body.isEmpty
                        ? String(localized: "项目记忆 #\(String(rev)) 已清空")
                        : String(localized: "项目记忆已更新至 #\(String(rev))"),
                    detail: body.isEmpty ? "" : clip(body, 140),
                    target: .memory(projectId: pid)
                ))
            }
        }

        // 9. Recent Bot runs (when not scoped to a single Fleet run)
        if runId == nil {
            for job in try listBotRuns().prefix(30) {
                let bot = botMap[job.botId]
                let pid = bot?.projectId ?? job.worktreeId.flatMap { treeMap[$0]?.projectId }
                guard matches(project: pid, run: nil) else { continue }
                let name = bot?.name ?? job.botId
                let (tone, stateText): (TaskTimelineEvent.Tone, String) = {
                    switch job.status {
                    case .running: return (.live, String(localized: "运行中"))
                    case .queued: return (.waiting, String(localized: "排队中"))
                    case .needsUser: return (.attention, String(localized: "待处理"))
                    case .failed: return (.attention, String(localized: "执行失败"))
                    case .completed: return (.done, String(localized: "已完成"))
                    case .cancelled: return (.info, String(localized: "已取消"))
                    }
                }()
                events.append(TaskTimelineEvent(
                    id: "bot-\(job.id)", date: job.finishedAt ?? job.startedAt, kind: .bot,
                    category: [.failed, .needsUser].contains(job.status) ? .handoff : .progress,
                    tone: tone, projectId: pid, runId: nil, actor: "Bot · \(name)",
                    title: "\(name) · \(stateText)", detail: clip(job.summary.isEmpty ? job.triggerReason : job.summary, 140),
                    target: .bot(runId: job.id)
                ))
            }

            // 10. GitHub PR auto-repairs
            for repair in try githubRepairs() where [.pending, .preparing, .approved, .failed].contains(repair.status) {
                let pid = repair.worktreeId.flatMap { treeMap[$0]?.projectId }
                guard matches(project: pid, run: nil) else { continue }
                let tone: TaskTimelineEvent.Tone = repair.status == .approved ? .done : (repair.status == .preparing ? .live : .attention)
                events.append(TaskTimelineEvent(
                    id: "repair-\(repair.id)", date: repair.updatedAt, kind: .repair,
                    category: repair.status == .approved ? .quality : .handoff,
                    tone: tone, projectId: pid, runId: nil, actor: repair.repo,
                    title: "PR #\(repair.number) · \(repair.title.isEmpty ? repair.status.rawValue : repair.title)",
                    detail: clip(repair.error ?? repair.failedChecks.joined(separator: " · "), 140),
                    target: repair.status == .pending ? .requests : repair.childWorktreeId.map { .workspace(worktreeId: $0) }
                ))
            }
        }

        events.sort { lhs, rhs in
            if lhs.date != rhs.date { return lhs.date > rhs.date }
            return lhs.id < rhs.id
        }
        return TaskTimelineSnapshot(events: Array(events.prefix(max(1, limit))), remaining: remaining)
    }
}
