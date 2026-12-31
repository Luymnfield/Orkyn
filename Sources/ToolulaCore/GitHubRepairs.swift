import Foundation

/// Persisted PR watch subscription shared between the app monitor and the headless daemon.
public struct GitHubWatch: Codable, Identifiable, Equatable, Sendable {
    public var id: String { Self.id(repo: repo, number: number) }
    public let repo: String
    public let number: Int
    public var worktreeId: String?
    public var autoFix: Bool
    public var provider: NativeAgent
    public var snapshot: PullRequestWatch?
    public var lastError: String?
    public var updatedAt: Date

    public init(repo: String, number: Int, worktreeId: String? = nil, autoFix: Bool = false,
                provider: NativeAgent = .claude, snapshot: PullRequestWatch? = nil,
                lastError: String? = nil, updatedAt: Date = Date()) {
        self.repo = repo
        self.number = number
        self.worktreeId = worktreeId
        self.autoFix = autoFix
        self.provider = provider
        self.snapshot = snapshot
        self.lastError = lastError
        self.updatedAt = updatedAt
    }

    public static func id(repo: String, number: Int) -> String {
        "\(repo.lowercased())#\(number)"
    }
}

/// Deduplicated CI-failure repair proposal. No worktree is created while `status == .pending`.
public struct GitHubRepair: Codable, Identifiable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable, CaseIterable {
        case pending, preparing, approved, dismissed, superseded, failed
    }

    public let id: String
    public let repo: String
    public let number: Int
    public let headSHA: String
    public var title: String
    public var failedChecks: [String]
    public var worktreeId: String?
    public var provider: NativeAgent
    public var status: Status
    public var childWorktreeId: String?
    public var sessionId: UUID?
    public var error: String?
    public let createdAt: Date
    public var updatedAt: Date

    public var reference: String { "\(repo)#\(number)" }
    public var url: URL? { URL(string: "https://github.com/\(repo)/pull/\(number)") }
}

/// Live execution state derived from the approved repair's session and queue tables.
public enum GitHubRepairProgress: Equatable, Sendable {
    case queued
    case running
    case stopping
    case awaitingApproval
    case waitingCredit
    case completed(summary: String)
    case failed(summary: String)
    case interrupted
}

public enum GitHubRepairError: LocalizedError, Equatable, Sendable {
    case notFound
    case notPending
    case revoked
    case finished(merged: Bool)
    case newCommit
    case missingWorktree
    case checkoutMismatch(expected: String, actual: String?)

    public var errorDescription: String? {
        switch self {
        case .notFound:
            return String(localized: "找不到这条 PR 修复任务。")
        case .notPending:
            return String(localized: "这条修复任务已在处理中或已结束。")
        case .revoked:
            return String(localized: "已关闭此 PR 的自动修复或停止跟踪。")
        case .finished(let merged):
            return merged ? String(localized: "PR 已合并，无需修复。") : String(localized: "PR 已关闭，无需修复。")
        case .newCommit:
            return String(localized: "PR 已有新提交，旧的修复任务已停止。")
        case .missingWorktree:
            return String(localized: "找不到对应的本地 Git 工作区，请先打开该仓库。")
        case .checkoutMismatch(let expected, let actual):
            let want = String(expected.prefix(8))
            if let actual, !actual.isEmpty {
                return String(localized: "本地当前提交是 \(String(actual.prefix(8)))，请切换到 \(want) 后再批准。")
            }
            return String(localized: "本地工作区还没有提交，请切换到 \(want) 后再批准。")
        }
    }
}

public struct GitHubWatchPollResult: Sendable {
    public let watch: GitHubWatch
    public let changes: [PullRequestWatch.Change]
    public let repair: GitHubRepair?
    public let error: Error?
}

extension PullRequestWatch {
    public var isFailing: Bool { checks == "FAILURE" || checks == "ERROR" }
}

extension GitHubRepair {
    public static func failedCheckSummaries(from detail: GitHubDetail) -> [String] {
        detail.checks.filter { ["failure", "error", "timed_out"].contains($0.result) }
            .prefix(20)
            .map { check in
                let line = check.failedSteps.isEmpty
                    ? "\(check.name) · \(check.result)"
                    : "\(check.name): \(check.failedSteps.joined(separator: ", "))"
                return String(line.prefix(240))
            }
    }
}

extension ToolulaDatabase {
    static let githubRepairSchema = """
        CREATE TABLE IF NOT EXISTS github_watches (
            id TEXT PRIMARY KEY COLLATE NOCASE,
            repo TEXT NOT NULL COLLATE NOCASE,
            number INTEGER NOT NULL,
            worktree_id TEXT,
            auto_fix INTEGER NOT NULL DEFAULT 0,
            provider TEXT NOT NULL DEFAULT 'claude',
            snapshot_json TEXT,
            last_error TEXT,
            updated_at REAL NOT NULL,
            UNIQUE(repo, number)
        );
        CREATE TABLE IF NOT EXISTS github_repairs (
            id TEXT PRIMARY KEY,
            repo TEXT NOT NULL COLLATE NOCASE,
            number INTEGER NOT NULL,
            head_sha TEXT NOT NULL,
            title TEXT NOT NULL DEFAULT '',
            failed_checks TEXT NOT NULL DEFAULT '[]',
            worktree_id TEXT,
            provider TEXT NOT NULL DEFAULT 'claude',
            status TEXT NOT NULL DEFAULT 'pending',
            child_worktree_id TEXT,
            session_id TEXT,
            error TEXT,
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL,
            UNIQUE(repo, number, head_sha)
        );
        CREATE INDEX IF NOT EXISTS idx_github_repairs_status ON github_repairs(status, updated_at DESC);
        CREATE INDEX IF NOT EXISTS idx_github_repairs_pr ON github_repairs(repo, number);
        """

    // MARK: - Watches

    public func githubWatches() throws -> [GitHubWatch] {
        try db.query("SELECT * FROM github_watches ORDER BY repo, number").compactMap(decodeWatch)
    }

    public func githubWatch(repo: String, number: Int) throws -> GitHubWatch? {
        try db.query("SELECT * FROM github_watches WHERE repo=? AND number=?",
                     [.text(repo), .int(Int64(number))]).first.flatMap(decodeWatch)
    }

    public func saveGitHubWatch(_ watch: GitHubWatch) throws {
        guard let parsed = GitHubRepository(remote: "https://github.com/" + watch.repo),
              parsed.name == watch.repo, watch.number > 0 else {
            throw BotRuntime.Failure("Use an owner/name GitHub.com repository and positive PR number.")
        }
        let snapshotJSON = try watch.snapshot.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }
        let now = watch.updatedAt.timeIntervalSince1970
        try db.transaction {
            try db.run("""
                INSERT INTO github_watches(id,repo,number,worktree_id,auto_fix,provider,snapshot_json,last_error,updated_at)
                VALUES (?,?,?,?,?,?,?,?,?)
                ON CONFLICT(repo,number) DO UPDATE SET
                    id=excluded.id,
                    repo=excluded.repo,
                    worktree_id=COALESCE(excluded.worktree_id, github_watches.worktree_id),
                    auto_fix=excluded.auto_fix,
                    provider=excluded.provider,
                    snapshot_json=COALESCE(excluded.snapshot_json, github_watches.snapshot_json),
                    last_error=excluded.last_error,
                    updated_at=excluded.updated_at
                """, [.text(watch.id), .text(watch.repo), .int(Int64(watch.number)),
                      watch.worktreeId.map(SQLValue.text) ?? .null,
                      .int(watch.autoFix ? 1 : 0), .text(watch.provider.rawValue),
                      snapshotJSON.map(SQLValue.text) ?? .null,
                      watch.lastError.map(SQLValue.text) ?? .null,
                      .double(now)])
            if !watch.autoFix {
                try db.run("""
                    UPDATE github_repairs SET status='dismissed',error=?,updated_at=?
                    WHERE repo=? AND number=? AND status='pending'
                    """, [.text(GitHubRepairError.revoked.localizedDescription), .double(now),
                          .text(watch.repo), .int(Int64(watch.number))])
            }
        }
    }

    public func removeGitHubWatch(repo: String, number: Int, now: Date = Date()) throws {
        try db.transaction {
            try db.run("DELETE FROM github_watches WHERE repo=? AND number=?",
                       [.text(repo), .int(Int64(number))])
            try db.run("""
                UPDATE github_repairs SET status='dismissed',error=?,updated_at=?
                WHERE repo=? AND number=? AND status='pending'
                """, [.text(GitHubRepairError.revoked.localizedDescription),
                      .double(now.timeIntervalSince1970), .text(repo), .int(Int64(number))])
        }
    }

    func setGitHubWatchError(repo: String, number: Int, error: String?, now: Date = Date()) throws {
        try db.run("UPDATE github_watches SET last_error=?,updated_at=? WHERE repo=? AND number=?",
                   [error.map(SQLValue.text) ?? .null, .double(now.timeIntervalSince1970),
                    .text(repo), .int(Int64(number))])
    }

    // MARK: - Repairs

    /// Recovers proposals left in `preparing` by a crashed process before listing them.
    public func githubRepairs(repo: String? = nil, number: Int? = nil,
                              statuses: [GitHubRepair.Status]? = nil, now: Date = Date()) throws -> [GitHubRepair] {
        try recoverStaleGitHubRepairs(now: now)
        var clauses: [String] = []
        var params: [SQLValue] = []
        if let repo {
            clauses.append("repo=?")
            params.append(.text(repo))
        }
        if let number {
            clauses.append("number=?")
            params.append(.int(Int64(number)))
        }
        if let statuses {
            if statuses.isEmpty { return [] }
            let marks = Array(repeating: "?", count: statuses.count).joined(separator: ",")
            clauses.append("status IN (\(marks))")
            params.append(contentsOf: statuses.map { .text($0.rawValue) })
        }
        let whereSQL = clauses.isEmpty ? "" : " WHERE " + clauses.joined(separator: " AND ")
        return try db.query("SELECT * FROM github_repairs\(whereSQL) ORDER BY updated_at DESC LIMIT 100", params)
            .compactMap(decodeRepair)
    }

    public func githubRepair(id: String) throws -> GitHubRepair? {
        try db.query("SELECT * FROM github_repairs WHERE id=?", [.text(id)]).first.flatMap(decodeRepair)
    }

    func recoverStaleGitHubRepairs(now: Date = Date()) throws {
        try db.run("""
            UPDATE github_repairs SET status='pending',error=?,updated_at=?
            WHERE status='preparing' AND session_id IS NULL AND updated_at<?
            """, [.text(String(localized: "上次准备中断，请重试。")),
                  .double(now.timeIntervalSince1970),
                  .double(now.timeIntervalSince1970 - 120)])
    }

    /// Persists the new PR cursor, stops obsolete pending repairs, and queues at most one repair per (repo, PR, SHA).
    @discardableResult
    public func recordPullRequestWatchUpdate(
        repo: String, number: Int, fresh: PullRequestWatch,
        title: String = "", failedChecks: [String] = [], now: Date = Date()
    ) throws -> (changes: [PullRequestWatch.Change], repair: GitHubRepair?) {
        let ts = now.timeIntervalSince1970
        return try db.transaction {
            guard let watch = try githubWatch(repo: repo, number: number) else {
                return ([], nil)
            }
            let changes = fresh.changes(since: watch.snapshot)
            let baseline = fresh.baseline(after: watch.snapshot)
            let baselineJSON = String(decoding: try JSONEncoder().encode(baseline), as: UTF8.self)
            try db.run("UPDATE github_watches SET snapshot_json=?,last_error=NULL,updated_at=? WHERE repo=? AND number=?",
                       [.text(baselineJSON), .double(ts), .text(watch.repo), .int(Int64(number))])

            if fresh.finished {
                let reason = GitHubRepairError.finished(merged: fresh.state == "MERGED").localizedDescription
                try db.run("""
                    UPDATE github_repairs SET status='superseded',error=?,updated_at=?
                    WHERE repo=? AND number=? AND status='pending'
                    """, [.text(reason), .double(ts), .text(watch.repo), .int(Int64(number))])
                return (changes, nil)
            }

            // A new commit makes older pending repair proposals obsolete.
            try db.run("""
                UPDATE github_repairs SET status='superseded',error=?,updated_at=?
                WHERE repo=? AND number=? AND status='pending' AND head_sha!=?
                """, [.text(GitHubRepairError.newCommit.localizedDescription), .double(ts),
                      .text(watch.repo), .int(Int64(number)), .text(fresh.headRefOid)])

            guard try !autonomyPaused(), watch.autoFix, fresh.isFailing, GitHubClient.validSHA(fresh.headRefOid) else {
                return (changes, nil)
            }

            // Any existing row (pending, preparing, approved, dismissed, superseded, failed) blocks re-creation for this SHA.
            if let existing = try db.query("""
                SELECT id FROM github_repairs WHERE repo=? AND number=? AND head_sha=?
                """, [.text(watch.repo), .int(Int64(number)), .text(fresh.headRefOid)]).first {
                _ = existing
                return (changes, nil)
            }

            let id = UUID().uuidString
            let checks = String(decoding: try JSONEncoder().encode(Array(failedChecks.prefix(20).map { String($0.prefix(240)) })), as: UTF8.self)
            let cleanTitle = String(title.prefix(256))
            try db.run("""
                INSERT INTO github_repairs(id,repo,number,head_sha,title,failed_checks,worktree_id,provider,status,created_at,updated_at)
                VALUES (?,?,?,?,?,?,?,?,'pending',?,?)
                """, [.text(id), .text(watch.repo), .int(Int64(number)), .text(fresh.headRefOid),
                      .text(cleanTitle), .text(checks),
                      watch.worktreeId.map(SQLValue.text) ?? .null,
                      .text(watch.provider.rawValue), .double(ts), .double(ts)])
            return (changes, try githubRepair(id: id))
        }
    }

    public func dismissGitHubRepair(id: String, reason: String? = nil, now: Date = Date()) throws {
        let changed = try db.run("""
            UPDATE github_repairs SET status='dismissed',error=?,updated_at=?
            WHERE id=? AND status IN ('pending','failed')
            """, [reason.map(SQLValue.text) ?? .null, .double(now.timeIntervalSince1970), .text(id)])
        guard changed == 1 else { throw GitHubRepairError.notPending }
    }

    public func githubRepairProgress(for repair: GitHubRepair) throws -> GitHubRepairProgress? {
        guard repair.status == .approved, let sessionId = repair.sessionId else { return nil }
        let key = SQLValue.text(sessionId.uuidString)
        if let row = try db.query("""
            SELECT t.owner_pid,t.cancel_requested,t.waiting_credit,
                EXISTS(SELECT 1 FROM agent_reviews r WHERE r.turn_id=t.turn_id AND r.decision IS NULL) AS pending
            FROM agent_turns t WHERE t.session_id=?
            """, [key]).first {
            if row.bool("cancel_requested") { return .stopping }
            if row.bool("pending") { return .awaitingApproval }
            if row.int("owner_pid") != nil { return .running }
            if row.bool("waiting_credit") { return .waitingCredit }
            return .queued
        }
        if try !db.query("SELECT 1 FROM agent_reviews WHERE session_id=? AND provider_key IS NULL LIMIT 1", [key]).isEmpty {
            return .awaitingApproval
        }
        guard let worktreeId = repair.childWorktreeId,
              let session = try agentSession(id: sessionId, worktreeId: worktreeId) else { return nil }
        switch session.entries.last?.kind {
        case .failure:
            return .failed(summary: session.entries.last?.text ?? "")
        case .interrupted:
            return .interrupted
        default:
            let answer = session.entries.last(where: { $0.kind == .assistant })?.text ?? ""
            return session.busy ? .running : .completed(summary: answer)
        }
    }

    public func resolveRepairWorktree(for repair: GitHubRepair, manager: WorkspaceManager) throws -> WorktreeRecord? {
        let projects = Dictionary(try listProjects(includeHidden: true).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let all = try listWorktrees().filter { projects[$0.projectId]?.kind == .git }
        let target = repair.repo.lowercased()
        func matchesRepo(_ tree: WorktreeRecord) -> Bool {
            (try? GitWorkbench(root: tree.path).githubRepositories().contains { $0.id == target }) == true
        }
        if let preferredId = repair.worktreeId,
           let preferred = all.first(where: { $0.id == preferredId }),
           matchesRepo(preferred) {
            return preferred
        }
        let candidates = all.filter(matchesRepo)
        if let exact = candidates.first(where: { (try? GitWorkbench(root: $0.path).snapshot().head) == repair.headSHA }) {
            return exact
        }
        return candidates.first
    }

    /// Revalidates watch authorization, PR state, commit SHA and local checkout before creating an isolated worktree.
    public func approveGitHubRepair(
        id: String,
        provider: NativeAgent? = nil,
        worktreeId: String? = nil,
        manager: WorkspaceManager,
        gh: String? = nil,
        launch: (() throws -> Void)? = nil,
        now: Date = Date()
    ) async throws -> AgentSession {
        let claimed: GitHubRepair = try db.transaction {
            guard let row = try githubRepair(id: id) else { throw GitHubRepairError.notFound }
            guard row.status == .pending else { throw GitHubRepairError.notPending }
            guard let watch = try githubWatch(repo: row.repo, number: row.number), watch.autoFix else {
                try db.run("UPDATE github_repairs SET status='dismissed',error=?,updated_at=? WHERE id=?",
                           [.text(GitHubRepairError.revoked.localizedDescription), .double(now.timeIntervalSince1970), .text(id)])
                throw GitHubRepairError.revoked
            }
            try db.run("UPDATE github_repairs SET status='preparing',error=NULL,updated_at=? WHERE id=? AND status='pending'",
                       [.double(now.timeIntervalSince1970), .text(id)])
            return row
        }

        func revertPending(_ message: String) {
            _ = try? db.run("UPDATE github_repairs SET status='pending',error=?,updated_at=? WHERE id=? AND status='preparing' AND session_id IS NULL",
                            [.text(message), .double(Date().timeIntervalSince1970), .text(id)])
        }

        func markStatus(_ status: GitHubRepair.Status, _ message: String) {
            _ = try? db.run("UPDATE github_repairs SET status=?,error=?,updated_at=? WHERE id=? AND status='preparing' AND session_id IS NULL",
                            [.text(status.rawValue), .text(message), .double(Date().timeIntervalSince1970), .text(id)])
        }

        let chosen = provider ?? claimed.provider
        guard let repo = GitHubRepository(remote: "https://github.com/" + claimed.repo), repo.name == claimed.repo else {
            revertPending(GitHubIssue.invalid.localizedDescription)
            throw GitHubIssue.invalid
        }
        guard let binary = gh ?? Self.replyCLI() else {
            revertPending(GitHubIssue.missingCLI.localizedDescription)
            throw GitHubIssue.missingCLI
        }
        let client = GitHubClient(repo: repo, binary: binary)
        let detail: GitHubDetail
        do {
            let item = try await client.item(number: claimed.number)
            detail = try await client.detail(item)
        } catch {
            revertPending(error.localizedDescription)
            throw error
        }

        if detail.item.merged == true {
            let err = GitHubRepairError.finished(merged: true)
            markStatus(.superseded, err.localizedDescription)
            throw err
        }
        if detail.item.state != "open" {
            let err = GitHubRepairError.finished(merged: false)
            markStatus(.superseded, err.localizedDescription)
            throw err
        }
        if detail.item.sha != claimed.headSHA {
            let err = GitHubRepairError.newCommit
            markStatus(.superseded, err.localizedDescription)
            throw err
        }

        let resolved: WorktreeRecord?
        if let worktreeId {
            resolved = try worktree(id: worktreeId)
        } else {
            resolved = try resolveRepairWorktree(for: claimed, manager: manager)
        }
        guard let tree = resolved,
              let project = try project(id: tree.projectId), project.kind == .git,
              (try? GitWorkbench(root: tree.path).githubRepositories().contains(repo)) == true else {
            let err = GitHubRepairError.missingWorktree
            revertPending(err.localizedDescription)
            throw err
        }

        let localHead: String?
        do { localHead = try GitWorkbench(root: tree.path).snapshot().head }
        catch {
            revertPending(error.localizedDescription)
            throw error
        }
        guard localHead == claimed.headSHA else {
            let err = GitHubRepairError.checkoutMismatch(expected: claimed.headSHA, actual: localHead)
            revertPending(err.localizedDescription)
            throw err
        }

        let stillAuthorized: () throws -> Bool = { [self] in
            guard let watch = try self.githubWatch(repo: claimed.repo, number: claimed.number), watch.autoFix,
                  try self.githubRepair(id: id)?.status == .preparing else {
                return false
            }
            return true
        }

        let session: AgentSession
        do {
            session = try await client.prepareRepair(
                detail, tree: tree, head: claimed.headSHA, provider: chosen,
                manager: manager, requireApproval: false, launch: launch,
                stillAuthorized: stillAuthorized
            )
        } catch GitHubRepairError.revoked {
            markStatus(.dismissed, GitHubRepairError.revoked.localizedDescription)
            throw GitHubRepairError.revoked
        } catch GitHubIssue.stale {
            if let fresh = try? await client.item(number: claimed.number) {
                if fresh.merged == true {
                    let err = GitHubRepairError.finished(merged: true)
                    markStatus(.superseded, err.localizedDescription)
                    throw err
                }
                if fresh.state != "open" {
                    let err = GitHubRepairError.finished(merged: false)
                    markStatus(.superseded, err.localizedDescription)
                    throw err
                }
                if fresh.sha != claimed.headSHA {
                    let err = GitHubRepairError.newCommit
                    markStatus(.superseded, err.localizedDescription)
                    throw err
                }
            }
            revertPending(GitHubIssue.stale.localizedDescription)
            throw GitHubIssue.stale
        } catch {
            revertPending(error.localizedDescription)
            throw error
        }

        let finalized: Bool = (try? db.transaction {
            guard let watch = try githubWatch(repo: claimed.repo, number: claimed.number), watch.autoFix else {
                try db.run("UPDATE github_repairs SET status='dismissed',error=?,updated_at=? WHERE id=?",
                           [.text(GitHubRepairError.revoked.localizedDescription),
                            .double(Date().timeIntervalSince1970), .text(id)])
                return false
            }
            let updated = try db.run("""
                UPDATE github_repairs
                SET status='approved',provider=?,worktree_id=?,child_worktree_id=?,session_id=?,error=NULL,updated_at=?
                WHERE id=? AND status='preparing'
                """, [.text(chosen.rawValue), .text(tree.id), .text(session.worktreeId),
                      .text(session.id.uuidString), .double(Date().timeIntervalSince1970), .text(id)])
            return updated == 1
        }) ?? false

        if !finalized {
            try? AgentRuntime(store: self).cancel(session.id)
            try? manager.removeWorktree(selector: "id:\(session.worktreeId)")
            throw GitHubRepairError.revoked
        }
        return session
    }

    /// True when the watch has auto-fix on, the PR is still open and failing, and no row exists yet for this commit.
    public func shouldFetchRepairDetails(repo: String, number: Int, fresh: PullRequestWatch) -> Bool {
        guard !fresh.finished, fresh.isFailing, GitHubClient.validSHA(fresh.headRefOid),
              (try? githubWatch(repo: repo, number: number)?.autoFix) == true else { return false }
        return (try? db.query("SELECT 1 FROM github_repairs WHERE repo=? AND number=? AND head_sha=?",
                              [.text(repo), .int(Int64(number)), .text(fresh.headRefOid)]).isEmpty) == true
    }

    /// Polls persisted PR watches (for the daemon or app resume) and queues deduplicated repair proposals.
    public func pollGitHubWatches(gh: String? = nil, only: String? = nil, now: Date = Date()) async -> [GitHubWatchPollResult] {
        guard let watches = try? githubWatches() else { return [] }
        let selected = watches.filter { only == nil || $0.id.caseInsensitiveCompare(only!) == .orderedSame }
        guard !selected.isEmpty else { return [] }
        guard let binary = gh ?? Self.replyCLI() else {
            return selected.map {
                try? setGitHubWatchError(repo: $0.repo, number: $0.number, error: GitHubIssue.missingCLI.localizedDescription, now: now)
                return GitHubWatchPollResult(watch: $0, changes: [], repair: nil, error: GitHubIssue.missingCLI)
            }
        }
        var results: [GitHubWatchPollResult] = []
        for watch in selected {
            guard !Task.isCancelled,
                  let repo = GitHubRepository(remote: "https://github.com/" + watch.repo),
                  repo.name == watch.repo else { continue }
            let client = GitHubClient(repo: repo, binary: binary)
            do {
                let fresh = try await client.watchSnapshot(number: watch.number)
                var title = ""
                var failedChecks: [String] = []
                if shouldFetchRepairDetails(repo: watch.repo, number: watch.number, fresh: fresh) {
                    if let item = try? await client.item(number: watch.number) {
                        title = item.heading
                        if let detail = try? await client.detail(item) {
                            failedChecks = GitHubRepair.failedCheckSummaries(from: detail)
                        }
                    }
                }
                let outcome = try recordPullRequestWatchUpdate(
                    repo: watch.repo, number: watch.number, fresh: fresh,
                    title: title, failedChecks: failedChecks, now: now
                )
                _ = try? Positions(store: self).ingestWatchEvents(
                    repo: watch.repo, number: watch.number, fresh: fresh,
                    changes: outcome.changes, now: now
                )
                let latest = (try? githubWatch(repo: watch.repo, number: watch.number)) ?? watch
                results.append(GitHubWatchPollResult(watch: latest, changes: outcome.changes, repair: outcome.repair, error: nil))
            } catch {
                guard !Task.isCancelled else { break }
                try? setGitHubWatchError(repo: watch.repo, number: watch.number, error: error.localizedDescription, now: now)
                results.append(GitHubWatchPollResult(watch: watch, changes: [], repair: nil, error: error))
            }
        }
        return results
    }

    // MARK: - Decoding

    private func decodeWatch(_ row: SQLRow) -> GitHubWatch? {
        guard let repo = row.string("repo"), let number = row.int("number") else { return nil }
        let provider = row.string("provider").flatMap(NativeAgent.init(rawValue:)) ?? .claude
        let snapshot = row.string("snapshot_json").flatMap { try? JSONDecoder().decode(PullRequestWatch.self, from: Data($0.utf8)) }
        return GitHubWatch(
            repo: repo,
            number: Int(number),
            worktreeId: row.string("worktree_id"),
            autoFix: row.bool("auto_fix"),
            provider: provider,
            snapshot: snapshot,
            lastError: row.string("last_error"),
            updatedAt: row.date("updated_at") ?? Date()
        )
    }

    private func decodeRepair(_ row: SQLRow) -> GitHubRepair? {
        guard let id = row.string("id"), let repo = row.string("repo"),
              let number = row.int("number"), let headSHA = row.string("head_sha"),
              let status = row.string("status").flatMap(GitHubRepair.Status.init(rawValue:)) else { return nil }
        let checks = (row.string("failed_checks").flatMap {
            try? JSONDecoder().decode([String].self, from: Data($0.utf8))
        }) ?? []
        let provider = row.string("provider").flatMap(NativeAgent.init(rawValue:)) ?? .claude
        return GitHubRepair(
            id: id,
            repo: repo,
            number: Int(number),
            headSHA: headSHA,
            title: row.string("title") ?? "",
            failedChecks: checks,
            worktreeId: row.string("worktree_id"),
            provider: provider,
            status: status,
            childWorktreeId: row.string("child_worktree_id"),
            sessionId: row.string("session_id").flatMap(UUID.init(uuidString:)),
            error: row.string("error"),
            createdAt: row.date("created_at") ?? Date(),
            updatedAt: row.date("updated_at") ?? Date()
        )
    }
}
