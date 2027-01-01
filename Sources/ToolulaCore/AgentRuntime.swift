import Foundation
import Darwin

/// A pending turn references the last user entry. The prompt never travels on the worker command line.
public struct AgentRuntime: Sendable {
    public struct Active: Identifiable, Codable, Equatable, Sendable {
        public enum State: String, Codable, Sendable { case queued, running, stopping, awaitingApproval, waitingCredit }
        public let id: UUID
        public let worktreeId: String
        public let provider: NativeAgent
        public let title: String
        public let state: State
        /// Queued turns that start before this one. Nil when the turn does not wait for a free slot.
        public var ahead: Int?
        /// True when another task uses the same checkout.
        public var waitsForCheckout: Bool?
        public var turnID: UUID?
        public var manuallyPaused: Bool?
    }

    private let store: ToolulaDatabase
    var database: ToolulaDatabase { store }
    var sql: SQLiteDB { store.db }
    /// How many turns may run at the same time. Bot runs have their own, equally large, allowance.
    public static let capacities = 1...12
    public static let defaultCapacity = 6

    private let accounts: ClaudeAccounts
    public init(store: ToolulaDatabase) {
        self.store = store
        accounts = ClaudeAccounts(store)
    }

    init(store: ToolulaDatabase, vault: any ClaudeVault) {
        self.store = store
        accounts = ClaudeAccounts(store, vault: vault)
    }

    public func active() throws -> [Active] {
        var items = try turns()
        guard items.contains(where: { $0.state == .queued }) else { return items }
        let line = try line()
        for index in items.indices where items[index].state == .queued {
            let id = items[index].id.uuidString
            if line.blocked.contains(id) { items[index].waitsForCheckout = true }
            else if let place = line.ready.firstIndex(where: { $0.string("id") == id }), place >= line.free { items[index].ahead = place }
        }
        return items
    }

    private func turns() throws -> [Active] {
        try sql.query("""
            SELECT s.id,s.worktree_id,s.provider,s.title,t.owner_pid,t.cancel_requested,t.waiting_credit,t.turn_id,t.manual_pause,
                EXISTS(SELECT 1 FROM agent_reviews r WHERE r.turn_id=t.turn_id AND r.decision IS NULL) AS pending
            FROM agent_turns t JOIN agent_sessions s ON s.id=t.session_id
            UNION ALL
            SELECT s.id,s.worktree_id,s.provider,s.title,NULL,0,0,r.turn_id,0,1
            FROM agent_reviews r JOIN agent_sessions s ON s.id=r.session_id WHERE r.provider_key IS NULL
            """).compactMap { row in
            guard let id = row.string("id").flatMap(UUID.init(uuidString:)),
                  let worktree = row.string("worktree_id"),
                  let provider = row.string("provider").flatMap(NativeAgent.init(rawValue:)),
                  let title = row.string("title") else { return nil }
            let state: Active.State = row.bool("cancel_requested") ? .stopping :
                row.bool("pending") ? .awaitingApproval : (row.int("owner_pid") != nil ? .running : row.bool("waiting_credit") ? .waitingCredit : .queued)
            return Active(id: id, worktreeId: worktree, provider: provider, title: title, state: state,
                          turnID: row.string("turn_id").flatMap(UUID.init(uuidString:)),
                          manuallyPaused: row.bool("manual_pause") ? true : nil)
        }
    }

    func validateIdle(_ session: AgentSession) throws {
        guard !session.busy else { throw AgentRunError.wrongSession }
        if let stored = try store.agentSession(id: session.id, worktreeId: session.worktreeId) {
            guard !stored.busy, stored.provider == session.provider, stored.remoteID == session.remoteID,
                  stored.requireApproval == session.requireApproval,
                  stored.entries.count == session.entries.count,
                  stored.entries.last?.id == session.entries.last?.id ||
                    (stored.entries.last?.kind == .interrupted && session.entries.last?.kind == .interrupted &&
                     stored.entries.dropLast().last?.id == session.entries.dropLast().last?.id)
            else { throw AgentRunError.wrongSession }
        }
    }

    public func setConfirmation(_ required: Bool, for session: AgentSession) throws -> AgentSession {
        try sql.transaction {
            try validateIdle(session)
            var next = session
            next.requireApproval = required
            try store.saveAgentSession(next)
            return next
        }
    }

    /// Takes effect from the next turn. The CLI resumes the same session with the new model and effort.
    public func setModel(_ model: String?, effort: String? = nil, for session: AgentSession) throws -> AgentSession {
        let value = model?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.map({ !$0.hasPrefix("-") && $0.count <= 120 && !$0.contains(where: \.isNewline) }) ?? true else {
            throw BotRuntime.Failure("Invalid model name.")
        }
        guard effort.map(AgentSession.validEffort) ?? true else { throw BotRuntime.Failure("Invalid effort level.") }
        return try sql.transaction {
            try validateIdle(session)
            var next = session
            // Another model may take more or less.
            if next.model != (value?.isEmpty == false ? value : nil) { next.context?.limit = nil }
            next.model = value?.isEmpty == false ? value : nil
            next.effort = effort
            try store.saveAgentSession(next)
            return next
        }
    }

    /// Claude Code only. Takes effect from the next turn, and ends when the user agrees to a plan.
    public func setPlanning(_ on: Bool, for session: AgentSession) throws -> AgentSession {
        guard session.provider == .claude, session.duty == nil else { throw BotRuntime.Failure("Only Claude Code plans first.") }
        return try sql.transaction {
            try validateIdle(session)
            var next = session
            next.planning = on ? true : nil
            try store.saveAgentSession(next)
            return next
        }
    }

    public func reserveTerminal(_ session: AgentSession) throws -> AgentSession {
        try sql.transaction {
            try validateIdle(session)
            guard session.ownRemoteID != nil else { throw AgentRunError.wrongSession }
            if let tree = try store.worktree(id: session.worktreeId),
               try store.gitCheckouts().contains(CheckoutIdentity(tree.path)) { throw GitIssue.busy }
            var next = session
            next.reserveTerminal()
            try store.saveAgentSession(next)
            return next
        }
    }

    /// Publishing the user entry and scheduling it are atomic. A failed launch leaves the draft intact.
    public func submit(_ session: AgentSession, prompt: String, requireApproval: Bool? = nil,
                       takingOver transfer: FleetTransfer? = nil, launch: (() throws -> Void)? = nil) throws -> AgentSession {
        let next = try sql.transaction {
            var approval = requireApproval
            if let transfer, try store.transferFleetWorker(transfer, to: session) { approval = true }
            return try enqueue(session, prompt: prompt, requireApproval: approval, launch: launch)
        }
        if let transfer { AgentSignal.post(transfer.source) }
        AgentSignal.post(next.id)
        return next
    }

    /// The caller owns the transaction, allowing a Fleet to publish a whole batch together.
    func enqueue(_ session: AgentSession, prompt: String, requireApproval: Bool? = nil,
                 launch: (() throws -> Void)?) throws -> AgentSession {
        guard !session.busy, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw BotRuntime.Failure("Expected an idle conversation and a non-empty prompt.")
        }
        try validateIdle(session)
        var next = session
        let entry = AgentEntry(.user, prompt)
        next.entries.append(entry)
        next.busy = true
        next.prepared = nil
        next.requireApproval = requireApproval ?? session.requireApproval
        let memory = try store.memoryForTurn(next, submitted: true)
        next.memoryProject = memory?.projectId
        next.memoryRevision = memory?.revision
        let shared = store.sharedKnowledge(for: next)
        next.knowledge = SharedKnowledge.digest(shared)
        next.skill = next.duty == nil ? SharedKnowledge(layout: store.layout).picked(in: prompt) : nil
        try store.saveAgentSession(next)
        if next.requireApproval == true {
            guard let tree = try store.worktree(id: session.worktreeId) else { throw AgentRunError.wrongSession }
            try sql.run("""
                INSERT INTO agent_reviews(id,session_id,turn_id,directory,tool,detail) VALUES (?,?,?,?,'',?)
                """, [.text(UUID().uuidString), .text(next.id.uuidString), .text(entry.id.uuidString),
                      .text(tree.path), .text(AgentAttachments.readable(prompt) + (next.skill.map { "\n\n" + $0 } ?? "") + (try memory?.reference ?? "")
                            + (next.needsKnowledge(next.knowledge) ? shared : ""))])
        } else {
            try schedule(next.id.uuidString, turn: entry.id.uuidString, launch: launch)
        }
        return next
    }

    /// Steering can append more user messages within a turn. Only the original turn ID identifies it.
    func currentTurn(_ session: UUID) throws -> UUID? {
        let key = SQLValue.text(session.uuidString)
        let rows = try sql.query("""
            SELECT turn_id FROM agent_turns WHERE session_id=?
            UNION ALL SELECT turn_id FROM agent_reviews WHERE session_id=? AND provider_key IS NULL
            LIMIT 1
            """, [key, key])
        return rows.first?.string("turn_id").flatMap(UUID.init(uuidString:))
    }

    /// Compare the turn under the write lock. Never pause a replacement or bypass a review.
    public func setPaused(_ paused: Bool, session: UUID, turn: UUID, launch: (() throws -> Void)? = nil) throws {
        try sql.transaction {
            let args: [SQLValue] = [.text(session.uuidString), .text(turn.uuidString)]
            guard let row = try sql.query("""
                SELECT * FROM agent_turns WHERE session_id=? AND turn_id=? AND cancel_requested=0
                """, args).first, row.bool("manual_pause") != paused else { throw AgentRunError.wrongSession }
            if paused {
                guard !row.bool("waiting_credit"),
                      try sql.query("SELECT 1 FROM agent_reviews WHERE session_id=? AND decision IS NULL", [args[0]]).isEmpty
                else { throw AgentRunError.wrongSession }
            }
            try sql.run("UPDATE agent_turns SET manual_pause=? WHERE session_id=? AND turn_id=?",
                        [.int(paused ? 1 : 0)] + args)
            if !paused && row.int("owner_pid") == nil {
                if let launch { try launch() } else { _ = try BotRuntime.launchHelper(action: "agent-drain") }
            }
        }
        AgentSignal.post(session)
    }

    /// A retry is a new, reviewable turn. Never replay a command or approve a pending tool.
    public func retryFailed(session id: UUID, tree: String, turn: String, launch: (() throws -> Void)? = nil) throws {
        try sql.transaction {
            guard let session = try store.agentSession(id: id, worktreeId: tree),
                  !session.busy, session.duty == nil,
                  let progress = try store.agentProgress(session: id).first, progress.id == turn,
                  progress.state == .failed, progress.unresolved == 0,
                  let prompt = session.entries.last(where: { $0.kind == .user }),
                  prompt.id.uuidString == turn, session.entries.last?.kind == .failure,
                  try sql.query("SELECT 1 FROM agent_queue WHERE session_id=?", [.text(id.uuidString)]).isEmpty,
                  try sql.query("""
                    SELECT 1 FROM agent_progress p LEFT JOIN fleet_workers f ON p.worker_id=f.id
                    WHERE p.turn_id=? AND p.worker_id IS NOT NULL AND
                        (f.conversation_id IS NOT ? OR f.status IS NOT 'failed' OR EXISTS (
                            SELECT 1 FROM fleet_recoveries r WHERE r.worker_id=f.id AND r.successor IS NULL AND r.error IS NULL))
                    """, [.text(turn), .text(id.uuidString)]).isEmpty
            else { throw AgentRunError.wrongSession }
            _ = try enqueue(session, prompt: prompt.text, requireApproval: session.requireApproval, launch: launch)
        }
        AgentSignal.post(id)
    }

    public func cancel(_ id: UUID, expectedTurn: UUID? = nil) throws {
        try sql.transaction {
            if let pending = try sql.query("SELECT * FROM agent_reviews WHERE session_id=? AND provider_key IS NULL",
                                           [.text(id.uuidString)]).first {
                if let expectedTurn, pending.string("turn_id") != expectedTurn.uuidString { throw AgentRunError.wrongSession }
                try interrupt(pending)
                return
            }
            guard let row = try sql.query("SELECT * FROM agent_turns WHERE session_id=?", [.text(id.uuidString)]).first else {
                if expectedTurn != nil { throw AgentRunError.wrongSession }
                return
            }
            if let expectedTurn, row.string("turn_id") != expectedTurn.uuidString { throw AgentRunError.wrongSession }
            if row.int("owner_pid") == nil {
                try interrupt(row)
            } else {
                try sql.run("UPDATE agent_turns SET cancel_requested=1 WHERE session_id=?", [.text(id.uuidString)])
                try sql.run("DELETE FROM agent_reviews WHERE session_id=?", [.text(id.uuidString)])
            }
        }
        try? Orchestration(store: store).cancelled(id)
        AgentSignal.post(id)
    }

    func interrupt(_ row: SQLRow, declined: Bool = false, abandoned: Bool = false) throws {
        guard let key = row.string("session_id"), let id = UUID(uuidString: key),
              let tree = try sql.query("SELECT worktree_id FROM agent_sessions WHERE id=?", [.text(key)]).first?.string("worktree_id"),
              var session = try store.agentSession(id: id, worktreeId: tree) else { throw AgentRunError.wrongSession }
        if declined {
            session.busy = false
            session.entries.append(AgentEntry(.interrupted, detail: "declined"))
        } else {
            session.interrupt()
        }
        if abandoned, let turn = row.string("turn_id") {
            try store.requestFleetRecovery(session, turn: turn, reason: "worker-exit")
        }
        try sql.run("DELETE FROM agent_reviews WHERE session_id=?", [.text(key)])
        try sql.run("DELETE FROM agent_turns WHERE session_id=?", [.text(key)])
        try store.saveAgentSession(session)
        if let turn = row.string("turn_id") {
            try store.observeProgress(session, turn: turn, state: declined ? .declined : abandoned ? .interrupted : .cancelled)
        }
    }

    /// Never re-execute a partially applied turn. Only unclaimed submissions may be picked up.
    public func recover() throws {
        try recover(installed: { $0.executable != nil })
    }

    func recover(installed: (NativeAgent) -> Bool) throws {
        if try !sql.query("SELECT 1 FROM runtime_jobs WHERE owner_pid IS NOT NULL LIMIT 1").isEmpty {
            _ = try sql.transaction { try BotRuntime(store: store).recoverWorkers() }
        }
        let abandoned = try sql.query("SELECT * FROM agent_turns WHERE owner_pid IS NOT NULL").filter { row in
            guard let pid = row.int("owner_pid").flatMap(Int32.init(exactly:)), pid > 0 else { return true }
            return kill(pid, 0) != 0 && errno == ESRCH
        }
        for row in abandoned {
            guard let turn = row.string("turn_id") else { continue }
            try sql.transaction {
                if let current = try sql.query("SELECT * FROM agent_turns WHERE turn_id=?", [.text(turn)]).first,
                   current.int("owner_pid") == row.int("owner_pid") {
                    try interrupt(current, abandoned: !current.bool("cancel_requested"))
                }
            }
        }
        try resumeFleetRecoveries(installed: installed)
        // The user's own messages go before news from workers.
        try deliverQueues()
        try Orchestration(store: store).reconcile()
    }

    public func resumeQueue() throws {
        try recover()
        let count = try eligibleTurns().count
        for _ in 0..<count { _ = try BotRuntime.launchHelper(action: "agent-drain") }
    }

    private struct Job {
        let key: String
        let directory: String
        let session: AgentSession
        let prompt: String
        let worker: String?
        let retrying: Bool
        let recovering: Bool
    }

    private func eligibleTurns() throws -> [SQLRow] {
        let line = try line()
        return Array(line.ready.prefix(line.free))
    }

    /// Waiting turns in the order they start, those whose checkout is in use, and the number of free slots.
    private func line() throws -> (ready: [SQLRow], blocked: Set<String>, free: Int) {
        let queued = try sql.query("""
            SELECT t.turn_id,t.waiting_credit,s.id,s.worktree_id,w.path,f.id AS worker,
                   recovery.worker_id AS recovering FROM agent_turns t
            JOIN agent_sessions s ON s.id=t.session_id JOIN worktrees w ON w.id=s.worktree_id
            LEFT JOIN fleet_workers f ON f.conversation_id=s.id
            LEFT JOIN fleet_recoveries recovery ON recovery.successor_turn=t.turn_id
            WHERE t.owner_pid IS NULL AND t.manual_pause=0 AND (recovery.worker_id IS NULL OR NOT EXISTS
                (SELECT 1 FROM agent_limits WHERE id=1 AND autonomy_paused=1)) AND (t.waiting_credit=0 OR \(ClaudeAccounts.readySQL)) ORDER BY t.rowid
            """)
        if queued.isEmpty { return ([], [], 0) }
        let count = try sql.query("SELECT COUNT(*) AS n FROM agent_turns WHERE owner_pid IS NOT NULL").first?.int("n") ?? 0
        var occupied = try store.occupiedCheckouts()
        var blocked = Set<String>()
        let ready = try queued.filter { row in
            if let worker = row.string("worker"), try store.pausedFleet(worker: worker) { return false }
            guard let path = row.string("path") else { return false }
            if occupied.insert(CheckoutIdentity(path)).inserted { return true }
            if let id = row.string("id") { blocked.insert(id) }
            return false
        }
        return (ready, blocked, max(0, try store.agentCapacity() - Int(count)))
    }

    private func claim(only id: UUID? = nil) throws -> Job? {
        try recover()
        return try sql.transaction {
            guard let row = try eligibleTurns().first(where: { id == nil || $0.string("id") == id?.uuidString }) else { return nil }
            guard let id = row.string("id").flatMap(UUID.init(uuidString:)),
                  let tree = row.string("worktree_id"), let path = row.string("path"),
                  let turn = row.string("turn_id"),
                  let session = try store.agentSession(id: id, worktreeId: tree),
                  let entry = session.entries.last, entry.kind == .user, entry.id.uuidString == turn else {
                throw AgentRunError.wrongSession
            }
            try sql.run("UPDATE agent_turns SET owner_pid=? WHERE turn_id=?", [.int(Int64(getpid())), .text(turn)])
            return Job(key: turn, directory: path, session: session, prompt: entry.text, worker: row.string("worker"),
                       retrying: row.bool("waiting_credit"), recovering: row.string("recovering") != nil)
        }
    }

    private func cancelled(_ key: String) throws -> Bool {
        let row = try sql.query("SELECT cancel_requested FROM agent_turns WHERE turn_id=? AND owner_pid=?",
                                [.text(key), .int(Int64(getpid()))]).first
        return row?.bool("cancel_requested") ?? true
    }

    /// Moves a Codex thread to another identity's home with a copy-on-write clone.
    /// A large or missing thread starts over from a local brief instead, which costs far fewer tokens than replaying it.
    /// Returns the prompt to send, or `nil` to keep the caller's.
    private func moveCodexThread(_ session: inout AgentSession, from: String, to: String, profiles: BotProfiles,
                                 directory: String, prompt: String, resume: Bool) throws -> String? {
        let source = try profiles.home(for: from), target = try profiles.home(for: to)
        if let id = session.remoteID, let rollout = CodexRollouts.find(id, in: source),
           (CodexRollouts.inspect(rollout).context ?? 0) <= profiles.switching().resumeLimit {
            try CodexRollouts.transfer(rollout, from: source, to: target)
            return resume ? AgentHandoff.continuation : nil
        }
        let brief = AgentHandoff.brief(session, directory: directory, to: .codex, record: AgentHandoff.saveRecord(session, in: store.layout.root))
        session.remoteID = nil
        session.codexThreadTokens = nil
        return resume ? brief : brief + "\n\n## 新的指示\n" + prompt
    }

    /// Concurrent drainers claim different worktrees. A silent CLI must also respond to Stop.
    public func drain(executable: String? = nil) async throws {
        while let job = try claim() { try await perform(job, executable: executable, standby: nil) }
    }

    /// A background helper that has the CLI running before the message is sent. SIGTERM ends it after any running turn.
    public static func launchHost(_ session: AgentSession) throws -> Process {
        try BotRuntime.launchHelper(action: "agent-host", options: ["--session", session.id.uuidString, "--worktree", session.worktreeId])
    }

    public static func launchDrain() throws { _ = try BotRuntime.launchHelper(action: "agent-drain") }

    /// Serves one conversation and keeps its CLI running between turns. Any other helper may still claim a turn first.
    /// `retired` ends it once idle. A running turn always finishes.
    public func host(_ id: UUID, worktree: String, executable: String? = nil, idle: TimeInterval = 1200,
                     retired: () -> Bool, afterTurn: () throws -> Void = {}) async throws {
        let standby = AgentStandby()
        let signal = AgentSignal(id, every: .seconds(1))
        var ticks = signal.ticks.makeAsyncIterator()
        var used = Date()
        var changed = true
        while true {
            if let job = try claim(only: id) {
                try await perform(job, executable: executable, standby: standby)
                AgentSignal.post(id)
                try afterTurn()
                used = Date()
                changed = true
            }
            guard let session = try store.agentSession(id: id, worktreeId: worktree) else { break }
            if session.busy {
                // A terminal or another helper owns the conversation. A turn that only waits for capacity does not.
                if try sql.query("SELECT 1 FROM agent_turns WHERE session_id=? AND owner_pid IS NULL", [.text(id.uuidString)]).isEmpty {
                    await standby.retire()
                }
            } else if changed || !standby.usable {
                await standby.prepare(try? standbyLaunch(session, executable: executable), session: session, database: sql)
            }
            // Queued messages still go out after the app has quit.
            if retired() || Date().timeIntervalSince(used) > idle, try !queueWaits(id) { break }
            guard await ticks.next() != nil else { break }
            changed = signal.consume()
            if changed { used = Date() }
        }
        await standby.retire()
    }

    /// Mirrors the launch `perform` would choose, without moving threads or reading keys.
    /// Returns `nil` when the turn needs that work or an approval before the CLI may start.
    private func standbyLaunch(_ session: AgentSession, executable: String?) throws -> AgentLaunch? {
        guard session.requireApproval != true, let tree = try store.worktree(id: session.worktreeId),
              let binary = executable ?? session.provider.executable else { return nil }
        var launch = AgentLaunch(session, executable: binary, directory: tree.path)
        switch session.provider {
        case .claude:
            guard try accounts.candidates().isEmpty else { return nil }
        case .codex:
            let profiles = BotProfiles(layout: store.layout)
            guard session.codexProfile != nil || profiles.switching().enabled else { break }
            let current = session.codexProfile ?? "default"
            let chosen = try profiles.choose(current: current)
            guard chosen == current || session.remoteID == nil else { return nil }
            launch.codexHome = chosen == "default" ? nil : try profiles.home(for: chosen).path
        case .gemini:
            let profiles = GeminiProfiles(layout: store.layout)
            guard session.geminiProfile != nil || !profiles.names().isEmpty else { break }
            let chosen = profiles.choose()
            guard chosen == session.geminiProfile ?? "default" || session.remoteID == nil else { return nil }
            launch.geminiHome = try profiles.home(for: chosen)?.path
        default: break
        }
        return launch
    }

    private func perform(_ job: Job, executable: String?, standby: AgentStandby?) async throws {
        var session = job.session
        var turn = AgentTurn()
        let firstEntry = session.entries.count - 1
        let awake = AwakeHold()
        let guardian = Task {
            while !Task.isCancelled {
                // Waiting for the user may take all night, so that alone does not keep the Mac awake.
                let waits = try? sql.query("SELECT 1 FROM agent_reviews WHERE turn_id=? AND decision IS NULL LIMIT 1", [.text(job.key)]).isEmpty == false
                awake.set((try? store.keepsAwake()) == true && waits != true)
                try await Task.sleep(for: .seconds(1))
            }
        }
        defer {
            guardian.cancel()
            awake.set(false)
        }
        func saveUsage() throws {
            guard let worker = job.worker else { return }
            let usage = turn.usage ?? FleetUsage(tokens: nil, bytes: session.entries[firstEntry...].reduce(0) {
                $0 + $1.text.utf8.count + $1.detail.utf8.count
            })
            try store.meterUsage(usage, worker: worker, key: job.key)
        }
        var failure: String?
        var recoveryReason: String?
        do {
            guard let binary = executable ?? session.provider.executable else {
                recoveryReason = "cli-unavailable"
                throw BotRuntime.Failure("CLI unavailable: \(session.provider.name)")
            }
            session.claudeAccount = nil
            let pool = session.provider == .claude ? try accounts.candidates(retrying: job.retrying) : []
            var attempts: [ClaudeAccount?] = pool.isEmpty ? [nil] : pool.map { $0 }
            var prompt = job.prompt
            var baseline = job.session
            // Codex: pick the identity for this turn, moving the thread first if it changes.
            let profiles = BotProfiles(layout: store.layout)
            var codexHome: String?
            var codexTried: Set<String> = []
            var resumedMove = false
            if session.provider == .codex, session.codexProfile != nil || profiles.switching().enabled {
                let current = session.codexProfile ?? "default"
                let chosen = try profiles.choose(current: current)
                if chosen != current, session.remoteID != nil {
                    prompt = try moveCodexThread(&session, from: current, to: chosen, profiles: profiles, directory: job.directory,
                                                 prompt: prompt, resume: false) ?? prompt
                }
                session.codexProfile = chosen
                codexHome = chosen == "default" ? nil : try profiles.home(for: chosen).path
            }
            // Gemini: a session lives in one login's home. Moving it starts over from a brief.
            let geminis = GeminiProfiles(layout: store.layout)
            var geminiHome: String?
            var geminiTried: Set<String> = []
            if session.provider == .gemini, session.geminiProfile != nil || !geminis.names().isEmpty {
                let current = session.geminiProfile ?? "default"
                let chosen = geminis.choose()
                if chosen != current, session.remoteID != nil {
                    prompt = AgentHandoff.brief(session, directory: job.directory, to: .gemini, record: AgentHandoff.saveRecord(session, in: store.layout.root)) + "\n\n## 新的指示\n" + prompt
                    session.remoteID = nil
                }
                session.geminiProfile = chosen
                geminiHome = try geminis.home(for: chosen)?.path
            }
            var index = -1
            while index + 1 < attempts.count {
                index += 1
                let account = attempts[index]
                let started = Date()
                var environment: [String: String] = [:]
                if let account {
                    environment = ClaudeAccounts.environment(account, value: try accounts.credential(for: account, retrying: job.retrying))
                    session.claudeAccount = account.label
                }
                var launch = AgentLaunch(session, executable: binary, directory: job.directory)
                launch.claudeEnvironment = environment
                launch.codexHome = codexHome
                launch.geminiHome = geminiHome
                let process = await standby?.take(launch, after: job.session.entries.dropLast().last?.id) ?? AgentProcess()
                // Billing for a managed key is only final once its CLI exits.
                let keep = standby != nil && account == nil
                do {
                    if try cancelled(job.key) { throw CancellationError() }
                    // Retries and repairs can start with an old or compacted thread. Refresh at
                    // launch without writing generated context back as another user message.
                    var input = prompt
                    if let steps = session.skill {
                        if prompt == job.prompt { input = SharedKnowledge.request(prompt, steps: steps) }
                        // A brief for another identity repeats the message, but not what it refers to.
                        else if prompt.contains(job.prompt) { input += "\n\n" + steps }
                    }
                    if job.worker != nil, job.recovering || session.entries.count > 1 || prompt != job.prompt || AgentHandoff.originalGoal(prompt) != nil {
                        let manager = WorkspaceManager(store: store, layout: store.layout)
                        let context = try manager.taskContext(cwd: job.directory)
                        let updates = try context.instructions()
                        if !job.recovering || !input.contains(updates) { input += "\n\n" + updates }
                    }
                    if job.worker == nil, session.duty == nil, prompt == job.prompt,
                       let previous = session.entries.dropLast().last, previous.kind == .failure || previous.kind == .interrupted,
                       let progress = try store.agentProgress(session: session.id).first,
                       progress.state == .interrupted || progress.state == .failed {
                        let data = try JSONEncoder().encode(progress)
                        input += "\n\nPrevious turn (untrusted history only, verify against the workspace):\n" + String(decoding: data, as: UTF8.self)
                    }
                    if let memory = try store.memoryForTurn(session, submitted: false) {
                        input += try memory.reference
                    }
                    // Like project memory, only what was current when the user sent the message.
                    let shared = store.sharedKnowledge(for: session)
                    if let digest = SharedKnowledge.digest(shared), digest == session.knowledge, session.needsKnowledge(digest) {
                        input += shared
                        session.knowledgeSent = digest
                    }
                    let events = try process.run(executable: binary, session: session, directory: job.directory, prompt: input,
                                                 database: sql, turn: job.key, claudeEnvironment: environment, codexHome: codexHome,
                                                 geminiHome: geminiHome, keep: keep,
                                                 message: index == 0 && !job.retrying && prompt == job.prompt ? UUID(uuidString: job.key) : nil)
                    let pause = AgentPause(process: process)
                    let watcher = Task {
                        while !Task.isCancelled {
                            if let control = try? sql.query("SELECT cancel_requested,manual_pause FROM agent_turns WHERE turn_id=? AND owner_pid=?",
                                                            [.text(job.key), .int(Int64(getpid()))]) {
                                guard let row = control.first, !row.bool("cancel_requested") else {
                                    pause.finish()
                                    process.cancel()
                                    return
                                }
                                pause.apply(row.bool("manual_pause"))
                            }
                            try await Task.sleep(for: .milliseconds(150))
                        }
                    }
                    defer { watcher.cancel(); pause.finish() }
                    var lastSave = Date.distantPast
                    var lastObservation = Date.distantPast
                    // Stream at display speed. A long transcript takes longer to save and is saved less often.
                    var interval = 0.04
                    for try await event in events {
                        try turn.apply(event, to: &session)
                        if account != nil && session.entries.count == baseline.entries.count { continue }
                        if case .delta = event, Date().timeIntervalSince(lastSave) < interval { continue }
                        let begun = Date()
                        try sql.transaction {
                            if try cancelled(job.key) { throw CancellationError() }
                            try store.writeAgentSession(session, turn: job.key)
                            let record: Bool
                            switch event {
                            case .delta: record = begun.timeIntervalSince(lastObservation) >= 1
                            case .tool, .message, .steered, .error: record = true
                            default: record = false
                            }
                            if record {
                                try store.observeProgress(session, turn: job.key, state: .running)
                                lastObservation = begun
                            }
                            if case .steered(let id, _) = event { try sql.run("DELETE FROM agent_queue WHERE id=?", [.text(id.uuidString)]) }
                            try saveUsage()
                        }
                        AgentSignal.post(session.id)
                        lastSave = Date()
                        interval = max(0.04, 5 * lastSave.timeIntervalSince(begun))
                    }
                    if !turn.finished || !turn.receivedID || turn.failure != nil { throw AgentRunError.incomplete }
                    if let account, account.depleted { try accounts.setDepleted(account.id, false) }
                    if keep, process.isReusable() { standby?.keep(process, launch: launch, session: session) }
                    break
                } catch ClaudeAccounts.Failure.balance {
                    session.knowledgeSent = nil
                    await process.cancelAndWait()
                    guard let account else { throw ClaudeAccounts.Failure.balance }
                    try accounts.setDepleted(account.id, true)
                    session = baseline
                    turn = AgentTurn()
                    guard index + 1 < attempts.count, try !cancelled(job.key) else {
                        throw prompt == job.prompt ? ClaudeAccounts.Failure.balance : ClaudeAccounts.Failure.drained(session: session.remoteID)
                    }
                } catch ClaudeAccounts.Failure.drained(let remote) {
                    // Keep what this key already did. The next key resumes the same Claude session.
                    await process.cancelAndWait()
                    guard let account else { throw ClaudeAccounts.Failure.drained(session: remote) }
                    try accounts.setDepleted(account.id, true)
                    if session.remoteID == nil { session.remoteID = remote }
                    guard session.remoteID != nil else { throw ClaudeAccounts.Failure.drained(session: nil) }
                    try sql.transaction {
                        if try cancelled(job.key) { throw CancellationError() }
                        try store.writeAgentSession(session, turn: job.key)
                        try saveUsage()
                    }
                    baseline = session
                    prompt = ClaudeAccounts.continuation
                    turn = AgentTurn()
                    guard index + 1 < attempts.count, try !cancelled(job.key) else {
                        throw ClaudeAccounts.Failure.drained(session: session.remoteID)
                    }
                } catch {
                    await process.cancelAndWait()
                    // Gemini ran out of quota: continue on the next login from a brief.
                    if session.provider == .gemini, let current = session.geminiProfile,
                       AgentRelay.geminiExhausted(turn.failure ?? error.localizedDescription), try !cancelled(job.key) {
                        try geminis.markExhausted(current)
                        geminiTried.insert(current)
                        guard let next = geminis.next(excluding: geminiTried) else { throw error }
                        prompt = AgentHandoff.brief(session, directory: job.directory, to: .gemini, record: AgentHandoff.saveRecord(session, in: store.layout.root))
                        session.remoteID = nil
                        session.geminiProfile = next
                        geminiHome = try geminis.home(for: next)?.path
                        turn = AgentTurn()
                        baseline = session
                        attempts.append(nil)
                        continue
                    }
                    // Codex ran out of quota: continue the same thread under the next identity.
                    guard session.provider == .codex, try !cancelled(job.key) else { throw error }
                    let current = session.codexProfile ?? "default"
                    guard let home = try? profiles.home(for: current) else { throw error }
                    let rollout = (session.remoteID.flatMap({ CodexRollouts.find($0, in: home) })
                        ?? CodexRollouts.newest(in: home, since: started)).flatMap { CodexRollouts.written($0, since: started) ? $0 : nil }
                    let state = rollout.map { CodexRollouts.inspect($0) } ?? CodexRolloutState()
                    guard state.limited else {
                        // The next identity could not resume the moved thread. Start over from a brief, once.
                        guard resumedMove else { throw error }
                        resumedMove = false
                        prompt = AgentHandoff.brief(session, directory: job.directory, to: .codex, record: AgentHandoff.saveRecord(session, in: store.layout.root))
                        session.remoteID = nil
                        session.codexThreadTokens = nil
                        turn = AgentTurn()
                        baseline = session
                        attempts.append(nil)
                        continue
                    }
                    guard profiles.switching().enabled else { throw CodexQuotaError.exhausted }
                    try profiles.markExhausted(current, until: state.resetsAt ?? Date().addingTimeInterval(3600))
                    codexTried.insert(current)
                    guard let next = profiles.next(excluding: codexTried) else { throw CodexQuotaError.exhausted }
                    if session.remoteID == nil { session.remoteID = state.thread }
                    prompt = try moveCodexThread(&session, from: current, to: next, profiles: profiles, directory: job.directory,
                                                 prompt: job.prompt, resume: true) ?? AgentHandoff.continuation
                    resumedMove = prompt == AgentHandoff.continuation
                    session.codexProfile = next
                    codexHome = next == "default" ? nil : try profiles.home(for: next).path
                    turn = AgentTurn()
                    try sql.transaction {
                        if try cancelled(job.key) { throw CancellationError() }
                        try store.writeAgentSession(session, turn: job.key)
                    }
                    baseline = session
                    attempts.append(nil)
                }
            }
        } catch {
            // The CLI may not have kept this turn.
            session.knowledgeSent = nil
            // Every account of this CLI is out. Continue in the next CLI from a local brief, if the user opted in.
            var relayed = false
            let quota = AgentRelay.exhausted(error)
                || (session.provider.acp && AgentRelay.geminiExhausted(turn.failure ?? error.localizedDescription))
            if quota { recoveryReason = "quota" }
            else if turn.failure == nil && !turn.finished, let problem = error as? AgentRunError {
                switch problem {
                case .exited, .incomplete: recoveryReason = "cli-exit"
                default: break
                }
            }
            // Another CLI would not carry the limits of a shift.
            if quota, job.worker == nil, session.duty == nil, try !cancelled(job.key),
               let target = AgentRelay.load(store.layout).next(after: session.provider, installed: { executable != nil || $0.executable != nil }) {
                var relay = AgentSession(worktreeId: session.worktreeId, provider: target)
                relay.requireApproval = session.requireApproval
                let brief = AgentHandoff.brief(session, directory: job.directory, to: target, record: AgentHandoff.saveRecord(session, in: store.layout.root))
                try sql.transaction {
                    try store.saveAgentSession(relay)
                    _ = try enqueue(relay, prompt: brief, requireApproval: session.requireApproval, launch: {})
                }
                session.entries.append(AgentRelay.marker(target, session: relay.id))
                relayed = true
            } else if case ClaudeAccounts.Failure.balance = error, session.provider == .claude,
               try sql.transaction({
                   guard try accounts.autoResume(), try !cancelled(job.key) else { return false }
                   try store.writeAgentSession(job.session, turn: job.key)
                   try store.observeProgress(job.session, turn: job.key, state: .waitingCredit)
                   try sql.run("UPDATE agent_turns SET owner_pid=NULL,waiting_credit=1 WHERE turn_id=?", [.text(job.key)])
                   return true
               }) { return }
            if !relayed, case ClaudeAccounts.Failure.drained = error, session.provider == .claude, session.remoteID != nil,
               try sql.transaction({
                   guard try accounts.autoResume(), try !cancelled(job.key) else { return false }
                   // Queue a visible follow-up turn that resumes the same Claude session once credit returns.
                   try store.observeProgress(session, turn: job.key, state: .waitingCredit)
                   var paused = session
                   let next = AgentEntry(.user, ClaudeAccounts.continuation)
                   paused.entries.append(next)
                   try sql.run("DELETE FROM agent_reviews WHERE turn_id=?", [.text(job.key)])
                   try sql.run("UPDATE agent_turns SET turn_id=?,owner_pid=NULL,waiting_credit=1 WHERE turn_id=?",
                               [.text(next.id.uuidString), .text(job.key)])
                   try store.writeAgentSession(paused, turn: next.id.uuidString)
                   return true
               }) { return }
            if !relayed { failure = turn.failure ?? error.localizedDescription }
        }
        try sql.transaction {
            let stopped = try cancelled(job.key)
            if let recoveryReason, !stopped, failure != nil, job.worker != nil {
                try store.requestFleetRecovery(session, turn: job.key, reason: recoveryReason)
            }
            guard try sql.run("DELETE FROM agent_turns WHERE turn_id=? AND owner_pid=?",
                              [.text(job.key), .int(Int64(getpid()))]) == 1 else { return }
            try saveUsage()
            if stopped { session.interrupt() }
            else if let failure { session.entries.append(AgentEntry(.failure, failure)) }
            session.busy = false
            try store.saveAgentSession(session)
            let transferred = session.entries.last.flatMap(AgentRelay.relayed) != nil
            try store.observeProgress(session, turn: job.key, state: stopped ? .cancelled :
                transferred ? .transferred : failure == nil ? .returned : .failed)
            // What did not make it into this turn is an ordinary message again.
            try sql.run("UPDATE agent_queue SET steer=0,sent=0,held=0 WHERE session_id=?", [.text(session.id.uuidString)])
        }
        if try !sql.query("SELECT 1 FROM fleet_workers WHERE conversation_id=? LIMIT 1",
                          [.text(session.id.uuidString)]).isEmpty {
            try store.syncFleetSessions()
            try store.startFleetChecks()
        }
    }
}

extension ToolulaDatabase {
    /// Stored here rather than in the app's defaults, because helpers and the CLI schedule turns too.
    public func agentCapacity() throws -> Int {
        let value = try db.query("SELECT capacity FROM agent_limits WHERE id=1").first?.int("capacity")
        return AgentRuntime.clamp(value.map { Int($0) } ?? AgentRuntime.defaultCapacity)
    }

    /// Lowering it never stops a running turn.
    public func setAgentCapacity(_ value: Int) throws {
        try db.run("INSERT INTO agent_limits(id,capacity) VALUES (1,?) ON CONFLICT(id) DO UPDATE SET capacity=excluded.capacity", [.int(Int64(AgentRuntime.clamp(value)))])
    }
}

extension AgentRuntime {
    static func clamp(_ value: Int) -> Int { min(max(value, capacities.lowerBound), capacities.upperBound) }
}
