import Foundation

public struct BotDelegation: Codable, Identifiable, Hashable, Sendable {
    public var id: String { run.id }
    public let parent: String
    public let parentSummary: String
    public let sourceID: String?
    public let source: String
    public let target: String
    public let task: String
    public let run: BotRunRecord
    public let awaitingApproval: Bool
    public let waitingCredit: Bool
    public let previous: String?
    public let superseded: Bool
}

public struct DelegationReport: Codable, Sendable {
    public let parent: BotRunRecord
    public let assignments: [BotDelegation]
    public let completed: Int
    public let total: Int
    public let readyForReview: Bool
}

extension ToolulaDatabase {
    public func teamIDs(source: String) throws -> Set<String> {
        Set(try db.query("SELECT target FROM bot_team WHERE source=?", [.text(source)]).compactMap { $0.string("target") })
    }

    public func setTeammate(source: String, target: String, allowed: Bool) throws {
        try db.transaction {
            let pair: [SQLValue] = [.text(source), .text(target)]
            if !allowed {
                try db.run("DELETE FROM bot_team WHERE source=? AND target=?", pair)
                return
            }
            guard source != target, let lead = try getBot(selector: source), lead.id == source,
                  let worker = try getBot(selector: target), worker.id == target,
                  worker.enabled, worker.runner.executableName != nil,
                  lead.projectId != nil, lead.projectId == worker.projectId else {
                throw BotRuntime.Failure("Choose another enabled CLI Bot in the same project.")
            }
            try db.run("INSERT OR IGNORE INTO bot_team VALUES (?,?)", pair)
        }
    }

    public func delegationInstructions(for bot: BotRecord) throws -> String {
        guard let project = bot.projectId else { return "" }
        let ids = try teamIDs(source: bot.id)
        guard !ids.isEmpty else { return "" }
        let workers = try listBots(projectId: project).filter { ids.contains($0.id) && $0.enabled && $0.runner.executableName != nil }
        guard !workers.isEmpty else { return "" }
        let roster = workers.map { ["bot": $0.id, "name": $0.name, "role": String($0.role.prefix(120))] }
        let json = String(decoding: try JSONEncoder().encode(roster), as: UTF8.self)
        return """
        For independent follow-up tasks you may propose up to four assignments, one per teammate.
        End your answer with one line per proposal using this format: ORKYN_DELEGATE {"bot":"<exact ID>","task":"<standalone task>"}
        Each task requires human approval. Do not include private context, memory or credentials.
        Keep each task within 1536 UTF-8 bytes. Available teammates: \(json)
        """
    }

    private func supervisor(_ id: String) throws -> BotRecord? {
        guard let run = try botRun(id: id), run.status == .completed,
              let lead = try getBot(selector: run.botId), lead.enabled, lead.projectId != nil,
              try matchesMemoryScope(run: id, bot: lead),
              try db.query("SELECT 1 FROM bot_delegations WHERE child=?", [.text(id)]).isEmpty else { return nil }
        return lead
    }

    /// Keep model control lines out of subsequent journals and notifications.
    public static func botSummary(_ output: String) -> String {
        guard output.contains("ORKYN_DELEGATE ") else { return output }
        return output.components(separatedBy: .newlines)
            .filter { !$0.hasPrefix("ORKYN_DELEGATE ") }.joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Called inside the same write transaction as the successful parent. Model text never creates a runtime job.
    public func recordProposals(parent: String, output: String) throws {
        struct Proposal: Decodable { let bot: String; let task: String }
        let marker = "ORKYN_DELEGATE "
        guard output.contains(marker), let lead = try supervisor(parent) else { return }
        let allowed = try teamIDs(source: lead.id)
        guard !allowed.isEmpty else { return }
        var used = Set(try db.query("""
            SELECT r.bot_id FROM bot_delegations d JOIN bot_runs r ON r.id=d.child WHERE d.parent=?
            """, [.text(parent)]).compactMap { $0.string("bot_id") })
        for line in output.split(whereSeparator: \.isNewline) where line.hasPrefix(marker) {
            guard used.count < 4 else { break }
            guard let request = try? JSONDecoder().decode(Proposal.self, from: Data(line.dropFirst(marker.count).utf8)),
                  allowed.contains(request.bot), !used.contains(request.bot),
                  let worker = try getBot(selector: request.bot), worker.id == request.bot,
                  worker.projectId == lead.projectId, worker.enabled, worker.runner.executableName != nil else { continue }
            let task = request.task.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !task.isEmpty, task.utf8.count <= 1536, !task.utf8.contains(0) else { continue }
            let child = BotRunRecord(botId: worker.id, triggerReason: "delegation", worktreeId: worker.worktreeId, summary: task)
            try upsertBotRun(child)
            try db.run("INSERT INTO bot_delegations(parent,child,task) VALUES (?,?,?)",
                       [.text(parent), .text(child.id), .text(task)])
            used.insert(worker.id)
        }
    }

    /// Recheck both ends at approval, retry and actual claim, including after a credit pause.
    func checkDelegation(_ run: BotRunRecord, bot: BotRecord, approving: String? = nil) throws -> Bool {
        guard let row = try db.query("SELECT parent,task FROM bot_delegations WHERE child=?", [.text(run.id)]).first else {
            return false
        }
        guard (approving == nil || row.string("task") == approving),
              let id = row.string("parent"), let lead = try supervisor(id), lead.projectId == bot.projectId,
              try teamIDs(source: lead.id).contains(bot.id), try matchesMemoryScope(run: run.id, bot: bot) else {
            throw BotRuntime.Failure("Delegation is no longer authorized. Check both Bots and their team settings.")
        }
        return true
    }

    func linkRetry(_ newID: String, previous: String) throws {
        try db.run("""
            INSERT INTO bot_delegations(parent,child,task,previous)
            SELECT parent,?,task,child FROM bot_delegations WHERE child=?
            """, [.text(newID), .text(previous)])
    }

    public func delegations(parent: String? = nil) throws -> [BotDelegation] {
        let filter = parent != nil ? "d.parent=?" : """
            d.parent IN (SELECT parent FROM (SELECT parent FROM bot_delegations ORDER BY rowid DESC LIMIT 100)
                UNION SELECT a.parent FROM bot_delegations a JOIN bot_runs b ON b.id=a.child WHERE b.finished_at IS NULL)
            """
        return try db.query("""
            SELECT r.*, d.parent,d.task,d.previous, p.summary AS parent_summary, s.id AS source_id, s.name AS source,t.name AS target,
                   j.run_id IS NULL AS pending, j.waiting_credit,
                   EXISTS(SELECT 1 FROM bot_delegations n WHERE n.previous=d.child) AS superseded
            FROM bot_delegations d JOIN bot_runs r ON r.id=d.child
            LEFT JOIN bot_runs p ON p.id=d.parent LEFT JOIN bots s ON s.id=p.bot_id
            JOIN bots t ON t.id=r.bot_id LEFT JOIN runtime_jobs j ON j.run_id=d.child
            WHERE \(filter) ORDER BY d.rowid DESC
            """, parent.map { [.text($0)] } ?? []).compactMap { row in
                guard let run = decodeRun(row), let parent = row.string("parent"), let task = row.string("task") else { return nil }
                return BotDelegation(parent: parent, parentSummary: row.string("parent_summary") ?? "",
                    sourceID: row.string("source_id"), source: row.string("source") ?? parent, target: row.string("target") ?? run.botId,
                    task: task, run: run, awaitingApproval: run.status == .queued && row.bool("pending"),
                    waitingCredit: run.status == .queued && row.bool("waiting_credit"),
                    previous: row.string("previous"), superseded: row.bool("superseded"))
            }
    }

    public func delegationReport(parent: String) throws -> DelegationReport {
        guard let run = try botRun(id: parent) else { throw BotRuntime.Failure("Unknown run.") }
        let assignments = try delegations(parent: parent)
        let latest = assignments.filter { !$0.superseded }
        return DelegationReport(parent: run, assignments: assignments,
            completed: latest.filter { $0.run.status == .completed }.count, total: latest.count,
            readyForReview: !latest.isEmpty && latest.allSatisfy { $0.run.finishedAt != nil })
    }
}
