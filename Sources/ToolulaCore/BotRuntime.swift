import Foundation
import Darwin

/// Only a local action can create a runtime job. A queued webhook alone is never authorization.
public final class BotRuntime: Sendable {
    public struct Failure: LocalizedError {
        public let errorDescription: String?
        init(_ text: String) { errorDescription = text }
    }

    private let store: ToolulaDatabase
    private let accounts: ClaudeAccounts
    private let layout: CorePathLayout
    private let paths: [String]
    /// Nil outside the real data home, so tests never reach Slack or Discord.
    private let chatPoster: ChatPoster?
    /// Same rule as chat: live readings only for the real data home.
    private let quota: QuotaSource?
    private var sql: SQLiteDB { store.db }
    private var manager: WorkspaceManager { WorkspaceManager(store: store, layout: layout) }

    public init(store: ToolulaDatabase, layout: CorePathLayout = .default,
                paths: [String] = CLIAgentDiscovery.defaultSearchPaths()) {
        self.store = store
        accounts = ClaudeAccounts(store)
        self.layout = layout
        self.paths = paths
        chatPoster = ChatHTTPPoster.automatic(layout: layout)
        quota = QuotaSources.automatic(layout: layout)
    }

    init(store: ToolulaDatabase, layout: CorePathLayout, paths: [String], chatPoster: ChatPoster?, quota: QuotaSource? = nil) {
        self.store = store
        accounts = ClaudeAccounts(store)
        self.layout = layout
        self.paths = paths
        self.chatPoster = chatPoster
        self.quota = quota
    }

    init(store: ToolulaDatabase, layout: CorePathLayout, paths: [String], vault: any ClaudeVault, quota: QuotaSource? = nil) {
        self.store = store
        accounts = ClaudeAccounts(store, vault: vault)
        self.layout = layout
        self.paths = paths
        chatPoster = nil
        self.quota = quota
    }

    public func recentIDs() throws -> Set<String> {
        Set(try sql.query("""
            SELECT run_id FROM runtime_jobs WHERE run_id IN (
                SELECT id FROM bot_runs WHERE finished_at IS NULL
                UNION SELECT id FROM (SELECT id FROM bot_runs ORDER BY started_at DESC LIMIT 100)
            )
            """).compactMap { $0.string("run_id") })
    }

    private func authorize(_ bot: BotRecord, run: BotRunRecord, prompt: String) throws {
        guard bot.enabled, bot.runner.executableName != nil else {
            throw Failure("Choose an enabled CLI Bot.")
        }
        guard let project = bot.projectId, try store.project(id: project) != nil else {
            throw Failure("Select a project for this Bot first.")
        }
        guard run.status == .queued, run.botId == bot.id else { throw Failure("Run is no longer queued.") }
        guard try store.matchesMemoryScope(run: run.id, bot: bot) else {
            throw Failure("Bot workspace changed. Create a new request.")
        }
        try store.checkGitHubThread(run, bot: bot)
        try store.checkChatThread(run, bot: bot)
        let delegated = try store.checkDelegation(run, bot: bot, approving: prompt)
        let instructions = delegated ? "" : try store.delegationInstructions(for: bot)
        let memory = try BotMemory(bot: bot, layout: layout).context()
        // Answers to GitHub, chats and other Bots may reach strangers, and their text must not pick skills.
        let own = run.triggerReason == "manual" || BotScheduleKind(rawValue: run.triggerReason) != nil
        let shared = SharedKnowledge(layout: layout).briefing(for: own ? bot.preamble + "\n" + prompt : bot.preamble, memory: own)
        let input = [
            "Bot: \(bot.name) (\(bot.role))", bot.preamble, shared, memory,
            bot.memoryJournal.isEmpty ? "" : "Recent activity:\n\(bot.memoryJournal)",
            instructions, prompt
        ].filter { !$0.isEmpty }.joined(separator: "\n\n")
        guard !input.utf8.contains(0), input.utf8.count < 96 * 1024 else { throw Failure("Invalid or oversized prompt.") }
        try sql.run("""
            INSERT INTO runtime_jobs(run_id, prompt, project_id, runner, workspace_mode) VALUES (?, ?, ?, ?, ?)
            """, [.text(run.id), .text(input), .text(project), .text(bot.runner.rawValue), .text(bot.workspaceMode.rawValue)])
    }

    public func approve(_ id: String) throws {
        try sql.transaction {
            guard let run = try store.botRun(id: id), let bot = try store.getBot(selector: run.botId) else {
                throw Failure("Unknown run.")
            }
            // A scheduled run repeats the duties, which the prompt already contains.
            let scheduled = BotScheduleKind(rawValue: run.triggerReason) != nil && run.summary == bot.preamble
            try authorize(bot, run: run, prompt: scheduled ? "" : run.summary)
        }
    }

    @discardableResult
    public func enqueue(bot selector: String, prompt: String = "", reason: String = "manual") throws -> BotRunRecord {
        try sql.transaction {
            guard let bot = try store.getBot(selector: selector) else { throw Failure("Unknown Bot.") }
            return try insert(bot, reason: reason, prompt: prompt, now: Date())
        }
    }

    /// Recheck the target in the same transaction that queues the user's instructions.
    public func enqueue(assignmentFor expected: BotRecord, prompt: String) throws -> BotRunRecord {
        try sql.transaction {
            guard let bot = try store.getBot(selector: expected.id), bot.acceptsAssignment(for: expected) else {
                throw Failure("Bot settings changed. Create a new request.")
            }
            return try insert(bot, reason: "manual", prompt: prompt, now: Date())
        }
    }

    private func insert(_ bot: BotRecord, reason: String, prompt: String, now: Date, scheduled: Bool = false) throws -> BotRunRecord {
        var run = BotRunRecord(botId: bot.id, triggerReason: reason, worktreeId: bot.worktreeId,
                               summary: prompt.isEmpty ? bot.preamble : prompt, startedAt: now)
        try store.upsertBotRun(run)
        do {
            // Without the owner's standing consent a scheduled run waits for `approve`.
            if !scheduled || bot.autoApprove { try authorize(bot, run: run, prompt: prompt) }
        } catch let error as BotMemory.Failure where scheduled {
            // One invalid file must not roll back other Bots due in this tick.
            run.status = .failed
            run.summary = error.localizedDescription
            run.finishedAt = now
            try store.upsertBotRun(run)
            // `advance` writes the whole Bot, so it goes before a pause.
            try advance(bot, now: now)
            let rest = try store.restAfterFailures(run)
            try store.addMailboxMessage(MailboxMessage(runId: run.id, fromName: bot.name, kind: .needsYou,
                title: rest ?? bot.name + " · Bot memory", body: run.summary))
            return run
        }
        try advance(bot, now: now)
        return run
    }

    /// Note the run and work out the next one.
    private func advance(_ bot: BotRecord, now: Date) throws {
        var updated = bot
        updated.lastRunAt = now
        updated.updatedAt = now
        switch bot.scheduleKind {
        case .heartbeat: updated.lastHeartbeatAt = now
        case .cron: updated.nextRunAt = CronExpressionMatcher(expression: bot.cronExpression)?.nextFireDate(after: now)
        case .interval: updated.nextRunAt = now.addingTimeInterval(Double(bot.intervalMinutes) * 60)
        case .manual: break
        }
        try store.upsertBot(updated)
    }

    /// A scheduled run that the owner has not answered yet.
    private static let unanswered = """
        SELECT 1 FROM bot_runs b LEFT JOIN runtime_jobs j ON j.run_id=b.id
        WHERE bot_id=? AND status='queued' AND j.run_id IS NULL AND trigger_reason IN ('interval','cron','heartbeat') LIMIT 1
        """

    /// The app and a separate watcher can tick at the same time. Recheck under BEGIN IMMEDIATE.
    public func scheduleDue(now: Date = Date()) throws -> [BotRunRecord] {
        try sql.transaction {
            guard try !store.autonomyPaused() else { return [] }
            var scheduled: [BotRunRecord] = []
            for bot in try store.listBots() where bot.enabled && bot.projectId != nil && bot.runner.executableName != nil {
                let due: Bool
                switch bot.scheduleKind {
                case .manual: continue
                case .interval:
                    due = bot.nextRunAt.map { $0 <= now } ?? (now.timeIntervalSince(bot.lastRunAt ?? bot.createdAt) >= Double(bot.intervalMinutes) * 60)
                case .heartbeat:
                    due = now.timeIntervalSince(bot.lastHeartbeatAt ?? bot.createdAt) >= Double(bot.heartbeatSeconds)
                case .cron:
                    guard let cron = CronExpressionMatcher(expression: bot.cronExpression) else { continue }
                    due = (bot.nextRunAt.map { $0 <= now } ?? cron.matches(now)) &&
                        !(bot.lastRunAt.map { Calendar.current.isDate($0, equalTo: now, toGranularity: .minute) } ?? false)
                }
                guard due, try sql.query("""
                    SELECT 1 FROM bot_runs b LEFT JOIN runtime_jobs j ON j.run_id=b.id
                    WHERE bot_id=? AND (status IN ('running','needs-user') OR (status='queued' AND j.run_id IS NOT NULL)) LIMIT 1
                    """, [.text(bot.id)]).isEmpty else { continue }
                // One open question per Bot is enough. The missed time is skipped.
                guard try sql.query(Self.unanswered, [.text(bot.id)]).isEmpty else { try advance(bot, now: now); continue }
                let run = try insert(bot, reason: bot.scheduleKind.rawValue, prompt: "", now: now, scheduled: true)
                if run.status == .queued { scheduled.append(run) }
            }
            return scheduled
        }
    }

    /// Only a still-unclaimed request can be declined. Approved jobs use cancel instead.
    public func reject(_ id: String) throws {
        try sql.transaction {
            guard var run = try store.botRun(id: id), run.status == .queued,
                  try sql.query("SELECT 1 FROM runtime_jobs WHERE run_id=?", [.text(id)]).isEmpty
            else { throw Failure("Run is no longer awaiting approval.") }
            run.status = .cancelled
            run.finishedAt = Date()
            try store.upsertBotRun(run)
        }
    }

    public func cancel(_ id: String) throws {
        try sql.transaction {
            guard var run = try store.botRun(id: id), [.queued, .running].contains(run.status),
                  try sql.run("UPDATE runtime_jobs SET cancel_requested=1 WHERE run_id=?", [.text(id)]) == 1
            else { throw Failure("No active background job for this ID.") }
            if run.status == .queued {
                run.status = .cancelled
                run.finishedAt = Date()
                try store.upsertBotRun(run)
            }
        }
    }

    public func retry(_ id: String) throws -> BotRunRecord {
        try sql.transaction {
            guard let old = try store.botRun(id: id), [.failed, .cancelled].contains(old.status),
                  let bot = try store.getBot(selector: old.botId), bot.enabled,
                  let row = try sql.query("SELECT * FROM runtime_jobs WHERE run_id=?", [.text(id)]).first,
                  try store.matchesMemoryScope(run: id, bot: bot),
                  row.string("runner") == bot.runner.rawValue, row.string("project_id") == bot.projectId,
                  row.string("workspace_mode") == bot.workspaceMode.rawValue else {
                throw Failure("Retry requires a failed or cancelled run and the same enabled Bot configuration.")
            }
            let run = BotRunRecord(botId: bot.id, triggerReason: "retry", worktreeId: bot.worktreeId, summary: "Retry \(old.id)")
            if try store.checkDelegation(old, bot: bot) {
                guard try sql.query("SELECT 1 FROM bot_delegations WHERE previous=?", [.text(id)]).isEmpty else {
                    throw Failure("This delegation has already been retried.")
                }
            }
            try store.checkGitHubThread(old, bot: bot)
            guard try sql.query("SELECT 1 FROM github_threads WHERE previous=?", [.text(id)]).isEmpty else {
                throw Failure("This GitHub request has already been retried.")
            }
            try store.checkChatThread(old, bot: bot)
            guard try sql.query("SELECT 1 FROM chat_threads WHERE previous=?", [.text(id)]).isEmpty else {
                throw Failure("This chat request has already been retried.")
            }
            try store.upsertBotRun(run)
            try store.linkRetry(run.id, previous: id)
            try store.linkGitHubRetry(run.id, previous: id)
            try store.linkChatRetry(run.id, previous: id)
            try sql.run("""
                INSERT INTO runtime_jobs(run_id,prompt,project_id,runner,workspace_mode)
                SELECT ?,prompt,project_id,runner,workspace_mode FROM runtime_jobs WHERE run_id=?
                """, [.text(run.id), .text(id)])
            return run
        }
    }

    private struct Job {
        var run: BotRunRecord
        var bot: BotRecord
        var prompt: String
        var checkout: WorktreeRecord?
        var retrying = false
        /// Claude session to continue after a key ran out mid-run.
        var resume: UUID?
        /// The selected identity, or the next one with quota when switching is on.
        var codexProfile = "default"
        var codexHome: String?
        var geminiProfile = "default"
        var geminiHome: String?
        /// Replaces `exec <prompt>` when continuing on another identity.
        var codexArguments: [String]?
    }

    func recoverWorkers() throws -> Int {
        let active = try sql.query("""
            SELECT owner_pid,run_id FROM runtime_jobs JOIN bot_runs ON id=run_id WHERE status='running'
            """)
        var count = 0
        for row in active {
            guard let pid = row.int("owner_pid").flatMap(Int32.init(exactly:)), pid > 0,
                  kill(pid, 0) != 0, errno == ESRCH, let id = row.string("run_id"),
                  var abandoned = try store.botRun(id: id) else { count += 1; continue }
            // Retry must be explicit. The interrupted process may have changed files.
            try finish(&abandoned, status: .failed, output: "Worker interrupted. Check changes before retrying.", code: nil)
        }
        return count
    }

    /// Runs that may start now, in order. One Bot, and one shared project checkout, never runs twice at once.
    private static let readyRuns = """
                SELECT j.* FROM runtime_jobs j JOIN bot_runs b ON b.id=j.run_id JOIN bots ON bots.id=b.bot_id
                WHERE b.status='queued' AND j.cancel_requested=0 AND bots.enabled=1 AND (j.waiting_credit=0 OR \(ClaudeAccounts.readySQL))
                  AND NOT EXISTS (
                    SELECT 1 FROM bot_runs a LEFT JOIN runtime_jobs other ON other.run_id=a.id
                    WHERE a.status IN ('running','needs-user') AND
                      (a.bot_id=b.bot_id OR (other.project_id=j.project_id AND
                       other.workspace_mode!='new-per-run' AND j.workspace_mode!='new-per-run')))
                ORDER BY b.started_at
                """

    /// While every slot is taken: how many queued runs start before each waiting one.
    public func queuePlaces() throws -> [String: Int] {
        let running = try sql.query("""
            SELECT COUNT(*) AS n FROM runtime_jobs JOIN bot_runs ON id=run_id WHERE status='running'
            """).first?.int("n") ?? 0
        guard running >= Int64(try store.agentCapacity()) else { return [:] }
        let ids = try sql.query(Self.readyRuns).compactMap { $0.string("run_id") }
        return Dictionary(ids.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
    }

    private func claim(now: Date = Date()) throws -> Job? {
        try AgentRuntime(store: store).recover()
        // Read files before taking the write lock.
        let stewarding = try store.quotaSteward()
        let readings = stewarding == nil ? [] : quota?.readings() ?? []
        return try sql.transaction {
            let steward = try store.quotaSteward()
            let claudeManaged = (try? accounts.routing().managed) ?? false
            guard try recoverWorkers() < store.agentCapacity() else { return nil }
            let rows = try sql.query(Self.readyRuns)
            for row in rows {
                guard let id = row.string("run_id"), var run = try store.botRun(id: id),
                      let bot = try store.getBot(selector: run.botId), let prompt = row.string("prompt") else { continue }
                guard bot.projectId == row.string("project_id"), bot.runner.rawValue == row.string("runner"),
                      bot.workspaceMode.rawValue == row.string("workspace_mode"), bot.worktreeId == run.worktreeId else {
                    try finish(&run, status: .failed, output: "Bot configuration changed before execution.", code: nil)
                    continue
                }
                do { _ = try store.checkDelegation(run, bot: bot); try store.checkGitHubThread(run, bot: bot); try store.checkChatThread(run, bot: bot) }
                catch let error as Failure {
                    try finish(&run, status: .failed, output: error.localizedDescription, code: nil)
                    continue
                }
                var job = Job(run: run, bot: bot, prompt: prompt)
                job.retrying = row.bool("waiting_credit")
                if job.retrying { job.resume = row.string("credit_session").flatMap(UUID.init(uuidString:)) }
                if bot.runner == .codex {
                    do {
                        let profiles = BotProfiles(layout: layout)
                        job.codexProfile = try profiles.choose(now: now)
                        job.codexHome = job.codexProfile == "default" ? nil : try profiles.home(for: job.codexProfile).path
                    }
                    catch {
                        try finish(&run, status: .failed, output: error.localizedDescription, code: nil)
                        continue
                    }
                }
                if bot.runner == .gemini {
                    let geminis = GeminiProfiles(layout: layout)
                    job.geminiProfile = geminis.choose(now: now)
                    job.geminiHome = try geminis.home(for: job.geminiProfile)?.path
                }
                // The octopus reads the selected identity. A switched Codex run already has quota of its own.
                let switchedCodex = bot.runner == .codex && job.codexProfile != ((try? BotProfiles(layout: layout).active()) ?? "default")
                if let steward, !job.retrying, !(bot.runner == .claudeCode && claudeManaged), !switchedCodex,
                   QuotaPolicy.deferrable.contains(run.triggerReason),
                   let reading = steward.policy.blocking(bot.runner, in: readings, now: now) {
                    try store.holdForQuota(run, bot: bot, steward: steward.bot, reading: reading, now: now)
                    continue
                }
                if job.retrying {
                    guard let checkout = row.string("credit_checkout"), let wt = try store.worktree(id: checkout),
                          wt.projectId == bot.projectId, wt.branch == run.branch else {
                        try finish(&run, status: .failed, output: "Checkout changed before resuming.", code: nil)
                        continue
                    }
                    guard try !store.occupiedCheckouts().contains(CheckoutIdentity(wt.path)) else { continue }
                    job.checkout = wt
                    job.run.worktreeId = wt.id
                } else if bot.workspaceMode == .isolatedChildWorktree {
                    job.run.worktreeId = nil
                } else {
                    do { job.checkout = try workspace(job) }
                    catch {
                        try finish(&run, status: .failed, output: error.localizedDescription, code: nil)
                        continue
                    }
                    guard let wt = job.checkout, try !store.occupiedCheckouts().contains(CheckoutIdentity(wt.path))
                    else { continue }
                    job.run.worktreeId = wt.id
                }
                job.run.status = .running
                try store.releaseQuotaHold(job.run, bot: bot, steward: steward?.bot, now: now)
                try store.upsertBotRun(job.run)
                try sql.run("UPDATE runtime_jobs SET owner_pid=? WHERE run_id=?", [.int(Int64(getpid())), .text(id)])
                return job
            }
            return nil
        }
    }

    private func workspace(_ job: Job) throws -> WorktreeRecord {
        guard let id = job.bot.projectId, let project = try store.project(id: id),
              let main = try store.listWorktrees(projectId: id).first(where: { $0.isMain }) else {
            throw Failure("Project or main checkout is unavailable.")
        }
        var parent = main
        if let bound = job.bot.worktreeId, job.bot.workspaceMode != .mainCheckout {
            guard let wt = try store.worktree(id: bound), wt.projectId == id else { throw Failure("Invalid worktree binding.") }
            parent = wt
        }
        switch job.bot.workspaceMode {
        case .mainCheckout: return main
        case .boundWorktree: return parent
        case .isolatedChildWorktree:
            guard project.kind == .git else { throw Failure("Isolation requires Git. Choose a main folder explicitly.") }
            return try manager.createWorktree(name: "bot-\(job.run.id)", projectSelector: "id:\(id)", parentSelector: "id:\(parent.id)")
        }
    }

    private func cancelled(_ id: String) throws -> Bool {
        try sql.query("SELECT cancel_requested FROM runtime_jobs WHERE run_id=?", [.text(id)]).first?.bool("cancel_requested") ?? true
    }

    private func finish(_ run: inout BotRunRecord, status: BotRunStatus, output: String, code: Int32?) throws {
        guard let bot = try store.getBot(selector: run.botId) else { return }
        run.status = try cancelled(run.id) ? .cancelled : status
        run.finishedAt = Date()
        run.summary = String(ToolulaDatabase.botSummary(output).trimmingCharacters(in: .whitespacesAndNewlines).suffix(1200))
        try store.upsertBotRun(run)
        try sql.run("UPDATE runtime_jobs SET owner_pid=NULL, exit_code=? WHERE run_id=?",
                    [code.map { .int(Int64($0)) } ?? .null, .text(run.id)])
        let ok = run.status == .completed, rest = try store.restAfterFailures(run)
        if ok { try store.recordProposals(parent: run.id, output: output) }
        let entry = "[\(run.id) · \(run.status.rawValue)] " + run.summary.prefix(180).replacingOccurrences(of: "\n", with: " ")
        try store.appendBotJournal(botID: bot.id, run: run.id, entry: entry)
        try store.addMailboxMessage(MailboxMessage(runId: run.id, worktreeId: run.worktreeId, fromName: bot.name,
            kind: run.status == .failed ? .needsYou : .result, title: rest ?? "\(bot.name) · \(run.status.rawValue)",
            body: run.summary, resolved: ok || run.status == .cancelled))
    }

    /// Runs the bot's CLI. When every account of it is out of quota and relay is on, the next CLI continues from a brief.
    private func execute(_ job: Job, in dir: String) throws -> (Int32, String) {
        do {
            let result = try executeRunner(job, in: dir)
            guard job.bot.runner == .gemini, result.0 != 0, AgentRelay.geminiExhausted(result.1) else { return result }
            return try relay(job, in: dir, output: result.1) ?? result
        } catch where AgentRelay.exhausted(error) {
            if let relayed = try relay(job, in: dir, output: "") { return relayed }
            throw error
        }
    }

    private func relay(_ job: Job, in dir: String, output: String) throws -> (Int32, String)? {
        guard let current = NativeAgent(rawValue: job.bot.runner.rawValue), try !cancelled(job.run.id),
              let target = AgentRelay.load(layout).next(after: current, installed: {
                  CLIAgentDiscovery.findExecutable($0.rawValue, in: paths) != nil }),
              let runner = AgentRunnerKind(rawValue: target.rawValue),
              let binary = CLIAgentDiscovery.findExecutable(target.rawValue, in: paths) else { return nil }
        var source = AgentSession(worktreeId: job.run.worktreeId ?? "", provider: current)
        source.entries = [AgentEntry(.user, job.prompt)] + (output.isEmpty ? [] : [AgentEntry(.assistant, String(output.suffix(3000)))])
        var next = job
        next.bot.runner = runner
        next.prompt = AgentHandoff.brief(source, directory: dir, to: target)
        next.codexArguments = nil
        if runner == .codex {
            let profiles = BotProfiles(layout: layout)
            next.codexProfile = try profiles.choose()
            next.codexHome = next.codexProfile == "default" ? nil : try profiles.home(for: next.codexProfile).path
        }
        let log = layout.logs.appendingPathComponent("\(job.run.id).log")
        try? FileManager.default.moveItem(at: log, to: layout.logs.appendingPathComponent("\(job.run.id).relay.log"))
        try store.appendBotJournal(botID: job.bot.id, run: job.run.id, entry: "[\(job.run.id)] \(current.name) → \(target.name)")
        // The CLI's own login runs the relay. Managed Claude keys are not charged here.
        return try launch(next, binary: binary, in: dir, environment: [:])
    }

    private func executeRunner(_ job: Job, in dir: String) throws -> (Int32, String) {
        guard let name = job.bot.runner.executableName, let binary = CLIAgentDiscovery.findExecutable(name, in: paths)
        else { throw Failure("\(job.bot.runner.displayName) is not installed.") }
        if job.bot.runner == .codex { return try executeCodex(job, binary: binary, in: dir) }
        if job.bot.runner == .gemini { return try executeGemini(job, binary: binary, in: dir) }
        let pool = job.bot.runner == .claudeCode ? try accounts.candidates(retrying: job.retrying) : []
        if pool.isEmpty { return try launch(job, binary: binary, in: dir, environment: [:]) }
        var resume = job.resume
        for account in pool {
            let secret = try accounts.credential(for: account, retrying: job.retrying)
            let env = ClaudeAccounts.environment(account, value: secret)
            do {
                let result = try launch(job, binary: binary, in: dir, environment: env, resume: resume)
                if account.depleted && result.0 == 0 { try accounts.setDepleted(account.id, false) }
                return result
            } catch ClaudeAccounts.Failure.balance {
                try accounts.setDepleted(account.id, true)
                if try cancelled(job.run.id) { return (-1, "Cancelled") }
            } catch ClaudeAccounts.Failure.drained(let session) {
                // Work already happened in this checkout. The next key continues the same session.
                try accounts.setDepleted(account.id, true)
                if try cancelled(job.run.id) { return (-1, "Cancelled") }
                guard let session = session ?? resume else { throw ClaudeAccounts.Failure.drained(session: nil) }
                resume = session
            }
        }
        if let resume { throw ClaudeAccounts.Failure.drained(session: resume) }
        throw ClaudeAccounts.Failure.balance
    }

    /// Out of quota mid-run: clone the thread into the next identity and resume it, or hand off a local brief when it is large.
    private func executeCodex(_ job: Job, binary: String, in dir: String) throws -> (Int32, String) {
        var job = job
        let profiles = BotProfiles(layout: layout)
        var tried: Set<String> = []
        var attempt = 0
        while true {
            tried.insert(job.codexProfile)
            let started = Date()
            let result = try launch(job, binary: binary, in: dir, environment: [:])
            guard result.0 != 0, try !cancelled(job.run.id),
                  let home = try? profiles.home(for: job.codexProfile) else { return result }
            let rollout = CodexRollouts.newest(in: home, since: started)
            let state = rollout.map { CodexRollouts.inspect($0) } ?? CodexRolloutState()
            guard state.limited else {
                // The next identity could not resume the moved thread. Start over from a brief, once.
                guard job.codexArguments?.prefix(2) == ["exec", "resume"] else { return result }
                var session = AgentSession(worktreeId: job.run.worktreeId ?? "", provider: .codex)
                session.entries = [AgentEntry(.user, job.prompt), AgentEntry(.assistant, String(result.1.suffix(3000)))]
                job.codexArguments = ["exec", AgentHandoff.brief(session, directory: dir, to: .codex)]
                attempt += 1
                let log = layout.logs.appendingPathComponent("\(job.run.id).log")
                try? FileManager.default.moveItem(at: log, to: layout.logs.appendingPathComponent("\(job.run.id).\(attempt).log"))
                continue
            }
            guard profiles.switching().enabled else { throw CodexQuotaError.exhausted }
            try profiles.markExhausted(job.codexProfile, until: state.resetsAt ?? Date().addingTimeInterval(3600))
            guard let next = profiles.next(excluding: tried) else { throw CodexQuotaError.exhausted }
            // Keep each attempt's log next to the run.
            attempt += 1
            let log = layout.logs.appendingPathComponent("\(job.run.id).log")
            try? FileManager.default.moveItem(at: log, to: layout.logs.appendingPathComponent("\(job.run.id).\(attempt).log"))
            let target = try profiles.home(for: next)
            if let rollout, let thread = state.thread, (state.context ?? 0) <= profiles.switching().resumeLimit {
                try CodexRollouts.transfer(rollout, from: home, to: target)
                job.codexArguments = ["exec", "resume", thread.uuidString.lowercased(), AgentHandoff.continuation]
            } else {
                var session = AgentSession(worktreeId: job.run.worktreeId ?? "", provider: .codex)
                session.entries = [AgentEntry(.user, job.prompt), AgentEntry(.assistant, String(result.1.suffix(3000)))]
                job.codexArguments = ["exec", AgentHandoff.brief(session, directory: dir, to: .codex)]
            }
            try store.appendBotJournal(botID: job.bot.id, run: job.run.id,
                                       entry: "[\(job.run.id)] Codex \(job.codexProfile) → \(next)")
            job.codexProfile = next
            job.codexHome = next == "default" ? nil : target.path
        }
    }

    /// Gemini reports quota as text. Retry on the next login from a brief; the session stays with the old home.
    private func executeGemini(_ job: Job, binary: String, in dir: String) throws -> (Int32, String) {
        var job = job
        let geminis = GeminiProfiles(layout: layout)
        var tried: Set<String> = []
        while true {
            tried.insert(job.geminiProfile)
            let result = try launch(job, binary: binary, in: dir, environment: [:])
            guard result.0 != 0, AgentRelay.geminiExhausted(result.1), try !cancelled(job.run.id) else { return result }
            try geminis.markExhausted(job.geminiProfile)
            guard let next = geminis.next(excluding: tried) else { return result }
            var source = AgentSession(worktreeId: job.run.worktreeId ?? "", provider: .gemini)
            source.entries = [AgentEntry(.user, job.prompt), AgentEntry(.assistant, String(result.1.suffix(3000)))]
            job.prompt = AgentHandoff.brief(source, directory: dir, to: .gemini)
            let log = layout.logs.appendingPathComponent("\(job.run.id).log")
            try? FileManager.default.moveItem(at: log, to: layout.logs.appendingPathComponent("\(job.run.id).\(job.geminiProfile).log"))
            try store.appendBotJournal(botID: job.bot.id, run: job.run.id, entry: "[\(job.run.id)] Gemini \(job.geminiProfile) → \(next)")
            job.geminiProfile = next
            job.geminiHome = try geminis.home(for: next)?.path
        }
    }

    private func launch(_ job: Job, binary: String, in dir: String, environment: [String: String],
                        resume: UUID? = nil) throws -> (Int32, String) {
        let managed = !environment.isEmpty
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        switch job.bot.runner {
        case .claudeCode where managed:
            let prompt = resume == nil ? job.prompt : ClaudeAccounts.continuation
            process.arguments = (resume.map { ["--resume", $0.uuidString.lowercased()] } ?? [])
                + ["-p", prompt, "--output-format", "stream-json", "--verbose"]
        case .claudeCode, .gemini: process.arguments = ["-p", job.prompt]
        case .codex: process.arguments = job.codexArguments ?? ["exec", job.prompt]
        case .aider: process.arguments = ["--message", job.prompt]
        default: throw Failure("Unsupported background runner.")
        }
        if job.bot.editsFiles == true {
            if job.bot.runner == .claudeCode { process.arguments? += ["--permission-mode", "acceptEdits"] }
            if job.bot.runner == .gemini { process.arguments? += ["--approval-mode", "auto_edit"] }
        }
        if let inbox = WorkflowFiles(layout).inbox(in: job.prompt) {
            if job.bot.runner == .claudeCode { process.arguments? += ["--add-dir", inbox] }
            if job.bot.runner == .gemini { process.arguments? += ["--include-directories", inbox] }
            if job.bot.runner == .aider {
                process.arguments? += ((try? FileManager.default.contentsOfDirectory(atPath: inbox)) ?? []).flatMap { ["--read", inbox + "/" + $0] }
            }
        }
        process.currentDirectoryURL = URL(fileURLWithPath: dir)
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = paths.joined(separator: ":")
        env["TOOLULA_WORKTREE_PATH"] = dir
        env["TOOLULA_WORKTREE_ID"] = job.run.worktreeId
        ClaudeAccounts.merge(environment, into: &env)
        if job.bot.runner == .codex, let home = job.codexHome { env = BotProfiles.environment(for: home, inheriting: env) }
        if job.bot.runner == .gemini, let home = job.geminiHome { env = GeminiProfiles.environment(for: home, inheriting: env) }
        process.environment = env
        process.standardInput = FileHandle.nullDevice
        let url = layout.logs.appendingPathComponent("\(job.run.id).log")
        let fd = open(url.path, O_CREAT | O_WRONLY | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure("Could not create a private run log.") }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        process.standardOutput = file
        process.standardError = managed ? FileHandle.nullDevice : file
        let reader = try FileHandle(forReadingFrom: url)
        defer { try? reader.close() }
        // The verbose event stream can contain private context. Retain only the
        // final text in the Bot result, and unlink the scratch log before launch.
        if managed { try FileManager.default.removeItem(at: url) }
        func tail() throws -> String {
            let length = try reader.seekToEnd()
            try reader.seek(toOffset: length > 8192 ? length - 8192 : 0)
            return String(decoding: try reader.readToEnd() ?? Data(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if try cancelled(job.run.id) { return (-1, "Cancelled") }
        try process.run()
        var ticks = 0
        do {
            while process.isRunning {
                if try cancelled(job.run.id) {
                    terminate(process)
                    break
                }
                if !managed, ticks % 5 == 0, let text = try? tail(), !text.isEmpty {
                    try sql.run("UPDATE bot_runs SET summary=? WHERE id=? AND status='running'",
                                [.text(String(text.suffix(600))), .text(job.run.id)])
                }
                Thread.sleep(forTimeInterval: 0.2)
                ticks += 1
            }
        } catch {
            terminate(process)
            throw error
        }
        process.waitUntilExit()
        if managed {
            var billing = ClaudeBilling()
            var summary = ""
            try reader.seek(toOffset: 0)
            var pending = Data()
            while let chunk = try reader.read(upToCount: 65536), !chunk.isEmpty {
                pending.append(chunk)
                while let newline = pending.firstIndex(of: 10) {
                    let line = Data(pending[..<newline])
                    billing.inspect(line)
                    if let frame = try? JSONSerialization.jsonObject(with: line) as? AgentJSON,
                       frame["type"] as? String == "result" {
                        summary = frame["result"] as? String ?? ""
                    }
                    pending.removeSubrange(...newline)
                }
                if pending.count > 16 * 1024 * 1024 { throw AgentRunError.oversizedEvent }
            }
            if pending.isEmpty && billing.retryable { throw ClaudeAccounts.Failure.balance }
            if pending.isEmpty && billing.drained { throw ClaudeAccounts.Failure.drained(session: billing.session ?? resume) }
            return (process.terminationStatus, summary.isEmpty ? "Exit \(process.terminationStatus)" : String(summary.suffix(8192)))
        }
        let output = try tail()
        return (process.terminationStatus, output.isEmpty ? "Exit \(process.terminationStatus)" : output)
    }

    private func terminate(_ process: Process) {
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        let target = getpgid(pid) == pid ? -pid : pid
        kill(target, SIGTERM)
        for _ in 0..<20 where process.isRunning { Thread.sleep(forTimeInterval: 0.05) }
        if process.isRunning { kill(target, SIGKILL) }
    }

    @discardableResult
    public func runNext() throws -> BotRunRecord? {
        guard var job = try claim() else { return nil }
        var status = BotRunStatus.failed
        var output: String
        var code: Int32?
        var selected: WorktreeRecord?
        do {
            guard let name = job.bot.runner.executableName,
                  CLIAgentDiscovery.findExecutable(name, in: paths) != nil else {
                throw Failure("\(job.bot.runner.displayName) is not installed.")
            }
            let wt = try job.checkout ?? workspace(job)
            try sql.transaction {
                if job.checkout == nil, try store.occupiedCheckouts().contains(CheckoutIdentity(wt.path)) {
                    throw Failure("New checkout is already in use.")
                }
                job.run.worktreeId = wt.id
                job.run.branch = wt.branch
                try store.upsertBotRun(job.run)
            }
            selected = wt
            _ = try manager.setWorktree(selector: "id:\(wt.id)", status: .working, unread: false)
            let awake = AwakeHold()
            awake.set((try? store.keepsAwake()) == true)
            defer { awake.set(false) }
            // Only a workflow asks for files.
            let asked = WorkflowFiles.asked(job.prompt), before = asked ? WorkflowFiles(layout).changes(in: wt.path, run: job.run.id) : nil
            let result = try execute(job, in: wt.path)
            code = result.0
            output = result.1
            status = result.0 == 0 ? .completed : .failed
            if asked, status == .completed {
                let files = WorkflowFiles(layout), key = WorkflowFiles.key(run: job.run.id)
                output = files.collect(output, from: URL(fileURLWithPath: wt.path), key: key)
                do { if let patch = try before?.patch() { try files.add(patch, named: WorkflowFiles.patch, key: key) } }
                catch { output += "\n[" + error.localizedDescription + "]" }
            }
        } catch {
            var resume: UUID?
            if case ClaudeAccounts.Failure.drained(let session) = error { resume = session }
            let outOfCredit: Bool
            switch error {
            case ClaudeAccounts.Failure.balance: outOfCredit = true
            case ClaudeAccounts.Failure.drained: outOfCredit = resume != nil
            default: outOfCredit = false
            }
            if outOfCredit, job.bot.runner == .claudeCode, let selected,
               try sql.transaction({
                   guard try accounts.autoResume(), try !cancelled(job.run.id) else { return false }
                   job.run.status = .queued
                   job.run.summary = String(localized: "等待 Claude 余额恢复")
                   job.run.worktreeId = job.bot.worktreeId
                   try store.upsertBotRun(job.run)
                   try sql.run("UPDATE runtime_jobs SET owner_pid=NULL,waiting_credit=1,credit_checkout=?,credit_session=? WHERE run_id=?",
                               [.text(selected.id), resume.map { .text($0.uuidString) } ?? .null, .text(job.run.id)])
                   return true
               }) {
                _ = try? manager.setWorktree(selector: "id:\(selected.id)", status: .idle, unread: false)
                return job.run
            }
            output = error.localizedDescription
        }
        if try cancelled(job.run.id) { status = .cancelled }
        if let selected {
            let selector = "id:\(selected.id)"
            if let stat = try? manager.diffStat(selector: selector) {
                job.run.changedFileCount = stat.filesChanged
                job.run.additions = stat.additions
                job.run.deletions = stat.deletions
            }
            _ = try? manager.setWorktree(selector: selector, status: status == .completed ? .inReview : (status == .cancelled ? .idle : .blocked), unread: true)
        }
        try sql.transaction { try finish(&job.run, status: status, output: output, code: code) }
        ConnectorDispatcher.notifyBotRun(bot: job.bot, status: job.run.status.rawValue, reason: job.run.triggerReason,
                                         summary: job.run.summary, changedFiles: job.run.changedFileCount)
        if let gh = ToolulaDatabase.replyCLI(paths: paths) { store.postAutomaticReplies(gh: gh) }
        if let chatPoster { store.postAutomaticChatReplies(poster: chatPoster) }
        return job.run
    }
}

extension BotRuntime {
    /// Use a separate executable so quitting the SwiftUI process does not own the job lifetime.
    @discardableResult
    public static func launchWorker() throws -> Process {
        try launchHelper(action: "drain")
    }

    static func launchHelper(action: String, options: [String] = []) throws -> Process {
        guard let executable = Bundle.main.executableURL else { throw Failure("No executable URL.") }
        let helper = executable.deletingLastPathComponent().appendingPathComponent("toolula")
        guard FileManager.default.isExecutableFile(atPath: helper.path) else {
            throw Failure("The toolula helper is missing. Build both products.")
        }
        let process = Process()
        process.executableURL = helper
        process.arguments = ["runtime", action] + options
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        return process
    }

    public func hasQueuedWork() throws -> Bool {
        try !sql.query("""
            SELECT 1 FROM runtime_jobs j JOIN bot_runs b ON b.id=j.run_id JOIN bots ON bots.id=b.bot_id
            WHERE b.status='queued' AND bots.enabled=1 AND j.cancel_requested=0 AND (j.waiting_credit=0 OR \(ClaudeAccounts.readySQL)) LIMIT 1
            """).isEmpty
    }

    public func hasPendingWork() throws -> Bool {
        try !sql.query("""
            SELECT 1 FROM runtime_jobs j JOIN bot_runs b ON b.id=j.run_id JOIN bots ON bots.id=b.bot_id
            WHERE (b.status='queued' AND bots.enabled=1 AND (j.waiting_credit=0 OR \(ClaudeAccounts.readySQL))) OR b.status='running' LIMIT 1
            """).isEmpty
    }
}
