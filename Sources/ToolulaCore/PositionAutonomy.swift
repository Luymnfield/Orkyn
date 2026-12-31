import Foundation

/// Coding autonomy level for a `Position`.
public enum PositionCodeAutonomy: String, Codable, Hashable, Sendable, CaseIterable {
    /// Commits to a branch; owner opens the PR.
    case draft
    /// Opens a PR after tests pass; owner merges (L1).
    case pullRequest
    /// Enables auto-merge or merges directly only when every L2 risk check passes.
    case autoMergeLowRisk
}

/// Hard policy bounds for L2 low-risk automatic merging.
/// Fail-closed: an empty `allowedPaths` list never auto-merges any file.
public struct PositionRiskPolicy: Codable, Hashable, Sendable {
    public var allowedPaths: [String] = []
    public var maxChangedFiles: Int = 8
    public var maxChangedLines: Int = 300
    public var maxAutoMergesPerDay: Int = 2
    private var autoRevert: Bool?
    /// Defaults to true so L2 auto-merges are paired with post-merge revert PR protection.
    public var autoRevertOnPostMergeFailure: Bool {
        get { autoRevert ?? true }
        set { autoRevert = newValue }
    }

    public init(allowedPaths: [String] = [], maxChangedFiles: Int = 8,
                maxChangedLines: Int = 300, maxAutoMergesPerDay: Int = 2,
                autoRevertOnPostMergeFailure: Bool = true) {
        self.allowedPaths = allowedPaths
        self.maxChangedFiles = maxChangedFiles
        self.maxChangedLines = maxChangedLines
        self.maxAutoMergesPerDay = maxAutoMergesPerDay
        self.autoRevert = autoRevertOnPostMergeFailure
    }

    public static func normalizePrefixes(_ raw: [String]) -> [String] {
        var seen = Set<String>()
        return raw.compactMap { entry -> String? in
            var value = entry.trimmingCharacters(in: .whitespacesAndNewlines)
            while value.hasPrefix("./") { value.removeFirst(2) }
            while value.hasPrefix("/") { value.removeFirst() }
            while value.hasSuffix("/") { value.removeLast() }
            guard !value.isEmpty,
                  !value.utf8.contains(0),
                  !value.contains("*"),
                  !value.contains("?"),
                  !value.contains("\\"),
                  !value.split(separator: "/").contains(where: { $0 == ".." || $0 == "." }),
                  seen.insert(value).inserted else { return nil }
            return value
        }
    }

    public func allows(path: String) -> Bool {
        let prefixes = Self.normalizePrefixes(allowedPaths)
        guard !prefixes.isEmpty else { return false }
        return prefixes.contains { path == $0 || path.hasPrefix($0 + "/") }
    }
}

/// Event-driven wakeup configuration for a `Position`.
public struct PositionWakePolicy: Codable, Hashable, Sendable {
    public var enabled = false
    public var onCIFailure = true
    public var onReviewComment = true
    public var onLabeledIssue = true
    public var cooldownMinutes = 30
    public var maxWakeShiftsPerDay = 4

    public init(enabled: Bool = false, onCIFailure: Bool = true, onReviewComment: Bool = true,
                onLabeledIssue: Bool = true, cooldownMinutes: Int = 30, maxWakeShiftsPerDay: Int = 4) {
        self.enabled = enabled
        self.onCIFailure = onCIFailure
        self.onReviewComment = onReviewComment
        self.onLabeledIssue = onLabeledIssue
        self.cooldownMinutes = cooldownMinutes
        self.maxWakeShiftsPerDay = maxWakeShiftsPerDay
    }
}

/// Recorded event wake or L2 risk/auto-merge decision.
public struct PositionEvent: Identifiable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case ciFailed = "ci_failed"
        case reviewComment = "review_comment"
        case labeledIssue = "labeled_issue"
        case autoMerge = "auto_merge"
        case postMerge = "post_merge"
    }
    public enum Status: String, Codable, Sendable {
        case queued, started, attempting, merged, autoMergeEnabled = "auto_merge_enabled", healthy, revertOpened = "revert_opened", blocked, failed
    }
    public let id: Int64
    public let position: String
    public let eventKey: String
    public let kind: Kind
    public let summary: String
    public let status: Status
    public let shiftId: String?
    public let detail: String
    public let createdAt: Date
    public let handledAt: Date?
}

/// Deterministic, code-enforced evaluation of whether a PR qualifies for L2 auto-merge.
public struct PositionRiskAssessment: Codable, Equatable, Sendable {
    public enum Level: String, Codable, Sendable { case low, medium, high }
    public let level: Level
    public let autoMergeEligible: Bool
    public let reasons: [String]
    public let changedFiles: Int
    public let changedLines: Int

    public var summary: String { reasons.joined(separator: "；") }
}

extension Positions {
    static let eventSchema = """
        CREATE TABLE IF NOT EXISTS position_events (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            position_id TEXT NOT NULL REFERENCES positions(id) ON DELETE CASCADE,
            event_key TEXT NOT NULL,
            kind TEXT NOT NULL,
            summary TEXT NOT NULL,
            status TEXT NOT NULL DEFAULT 'queued',
            shift_id TEXT,
            detail TEXT NOT NULL DEFAULT '',
            created_at REAL NOT NULL,
            handled_at REAL,
            UNIQUE(position_id, event_key)
        );
        CREATE INDEX IF NOT EXISTS idx_position_events_pos ON position_events(position_id, status, created_at DESC);
        """

    private static let highRiskNames: Set<String> = [
        "package.swift", "package.resolved", "package.json", "package-lock.json",
        "pnpm-lock.yaml", "yarn.lock", "cargo.toml", "cargo.lock", "go.mod", "go.sum",
        "pyproject.toml", "poetry.lock", "requirements.txt", "gemfile", "gemfile.lock",
        "podfile", "podfile.lock", "build_app.sh", "makefile", "dockerfile",
        "docker-compose.yml", "docker-compose.yaml", "info.plist"
    ]
    private static let highRiskExtensions: Set<String> = [
        "entitlements", "sql", "pbxproj", "xcconfig", "sh"
    ]
    static let maxAutoMergePatchBytes = 48 * 1024

    static func isHighRiskPath(_ path: String) -> Bool {
        if offLimits(path) || holdsKey(path) { return true }
        let lower = path.lowercased()
        let base = (lower as NSString).lastPathComponent
        let ext = (lower as NSString).pathExtension
        if highRiskNames.contains(base) || highRiskExtensions.contains(ext) { return true }
        return lower.contains(".xcodeproj/") || lower.contains(".xcworkspace/")
    }

    private static func isTestPath(_ path: String) -> Bool {
        let lower = path.lowercased()
        let base = (lower as NSString).lastPathComponent
        return lower.hasPrefix("tests/") || lower.contains("/tests/")
            || base.hasSuffix("tests.swift") || base.hasSuffix("test.swift")
            || base.hasSuffix(".test.ts") || base.hasSuffix(".spec.ts")
            || base.hasPrefix("test_") && base.hasSuffix(".py")
    }

    public static func evaluateRisk(
        position: Position,
        files: [GitHubFile],
        checks: [GitHubCheck],
        testsPassedCommand: String,
        autoMergesToday: Int,
        mergeable: Bool?,
        isDraft: Bool,
        headSHA: String,
        truncated: Bool = false
    ) -> PositionRiskAssessment {
        var medium: [String] = []
        var high: [String] = []

        if !position.codes || position.codeAutonomy != .autoMergeLowRisk {
            medium.append(String(localized: "未启用 L2 低风险自动合并"))
        }
        if isDraft { medium.append(String(localized: "草稿 PR 不能自动合并")) }
        if mergeable != true { medium.append(String(localized: "PR 存在冲突或可合并状态尚未确认")) }
        if !GitHubClient.validSHA(headSHA) { medium.append(String(localized: "提交 SHA 无效")) }

        let expectedTest = position.testCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        let recordedTest = testsPassedCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        if expectedTest.isEmpty || recordedTest != expectedTest {
            medium.append(String(localized: "未通过当前配置的本地测试命令"))
        }

        if truncated {
            medium.append(String(localized: "PR 文件或检查列表已被截断，请人工复核"))
        }
        if checks.isEmpty {
            medium.append(String(localized: "缺少已完成的 GitHub 检查"))
        } else {
            if checks.contains(where: { $0.status != "completed" }) {
                medium.append(String(localized: "仍有 GitHub 检查未完成"))
            }
            let failing = checks.filter {
                $0.status == "completed" && !["success", "neutral", "skipped"].contains($0.conclusion ?? "")
            }
            if !failing.isEmpty {
                medium.append(String(localized: "存在未通过的 GitHub 检查：\(failing.prefix(3).map(\.name).joined(separator: ", "))"))
            }
            if !checks.contains(where: { $0.status == "completed" && $0.conclusion == "success" }) {
                medium.append(String(localized: "至少需要一项通过的 GitHub 检查"))
            }
        }

        if autoMergesToday >= position.riskPolicy.maxAutoMergesPerDay {
            medium.append(String(localized: "已达到今日自动合并上限（\(position.riskPolicy.maxAutoMergesPerDay)）"))
        }

        if files.isEmpty {
            medium.append(String(localized: "无法确认 PR 变更文件"))
        }

        let allowed = PositionRiskPolicy.normalizePrefixes(position.riskPolicy.allowedPaths)
        if allowed.isEmpty {
            medium.append(String(localized: "未配置允许自动合并的路径前缀"))
        }

        var patchBytes = 0
        var totalLines = 0
        for file in files {
            totalLines += file.additions + file.deletions
            if !file.safePath {
                high.append(String(localized: "文件路径不安全：\(file.filename)"))
                continue
            }
            if isHighRiskPath(file.filename) {
                high.append(String(localized: "涉及高风险文件：\(file.filename)"))
            }
            if let previous = file.previousFilename, !previous.isEmpty, isHighRiskPath(previous) {
                high.append(String(localized: "重命名涉及高风险文件：\(previous)"))
            }
            if file.status == "removed", isTestPath(file.filename) {
                high.append(String(localized: "删除了测试文件：\(file.filename)"))
            }
            if !allowed.isEmpty && !position.riskPolicy.allows(path: file.filename) {
                medium.append(String(localized: "超出允许路径：\(file.filename)"))
            }
            if let previous = file.previousFilename, !previous.isEmpty, !allowed.isEmpty,
               !position.riskPolicy.allows(path: previous) {
                medium.append(String(localized: "重命名来源超出允许路径：\(previous)"))
            }
            if let patch = file.patch {
                patchBytes += patch.utf8.count
            } else {
                medium.append(String(localized: "缺少文本差异（可能为二进制或过大）：\(file.filename)"))
            }
        }

        if files.count > position.riskPolicy.maxChangedFiles {
            medium.append(String(localized: "改动文件数超过上限（\(files.count) > \(position.riskPolicy.maxChangedFiles)）"))
        }
        if totalLines > position.riskPolicy.maxChangedLines {
            medium.append(String(localized: "改动行数超过上限（\(totalLines) > \(position.riskPolicy.maxChangedLines)）"))
        }
        if patchBytes > Self.maxAutoMergePatchBytes {
            medium.append(String(localized: "差异体积超过 48 KB，需人工审查"))
        }

        // Deduplicate while keeping order.
        var seen = Set<String>()
        let reasons = (high + medium).filter { seen.insert($0).inserted }
        let level: PositionRiskAssessment.Level = !high.isEmpty ? .high : (!medium.isEmpty ? .medium : .low)
        return PositionRiskAssessment(
            level: level,
            autoMergeEligible: level == .low,
            reasons: reasons,
            changedFiles: files.count,
            changedLines: totalLines
        )
    }

    // MARK: Event store & wakeup

    public func events(_ positionId: String, limit: Int = 30) throws -> [PositionEvent] {
        try recoverStaleAutoMergeAttempts()
        return try sql.query("""
            SELECT * FROM position_events WHERE position_id=? ORDER BY created_at DESC, id DESC LIMIT ?
            """, [.text(positionId), .int(Int64(limit))]).compactMap(Self.decodeEvent)
    }

    func recoverStaleAutoMergeAttempts(now: Date = Date()) throws {
        try sql.run("""
            UPDATE position_events SET status='failed',detail=?
            WHERE kind='auto_merge' AND status='attempting' AND created_at<?
            """, [.text(String(localized: "上次自动合并中断，请先到 GitHub 核对。")),
                  .double(now.timeIntervalSince1970 - 120)])
    }

    func queuedEvents(_ positionId: String) throws -> [PositionEvent] {
        try sql.query("""
            SELECT * FROM position_events WHERE position_id=? AND status='queued' ORDER BY id ASC
            """, [.text(positionId)]).compactMap(Self.decodeEvent)
    }

    private static func decodeEvent(_ row: SQLRow) -> PositionEvent? {
        guard let id = row.int("id"),
              let position = row.string("position_id"),
              let key = row.string("event_key"),
              let kind = row.string("kind").flatMap(PositionEvent.Kind.init(rawValue:)),
              let status = row.string("status").flatMap(PositionEvent.Status.init(rawValue:)) else { return nil }
        return PositionEvent(
            id: id, position: position, eventKey: key, kind: kind,
            summary: row.string("summary") ?? "", status: status,
            shiftId: row.string("shift_id"), detail: row.string("detail") ?? "",
            createdAt: Date(timeIntervalSince1970: row.double("created_at") ?? 0),
            handledAt: row.double("handled_at").map(Date.init(timeIntervalSince1970:))
        )
    }

    @discardableResult
    public func recordWakeEvent(
        positionId: String,
        eventKey: String,
        kind: PositionEvent.Kind,
        summary: String,
        detail: String = "",
        now: Date = Date()
    ) throws -> Bool {
        guard kind != .autoMerge && kind != .postMerge else { return false }
        return try sql.transaction {
            guard let position = try position(positionId), position.active, position.codes,
                  position.wakePolicy.enabled else { return false }
            switch kind {
            case .ciFailed: guard position.wakePolicy.onCIFailure else { return false }
            case .reviewComment: guard position.wakePolicy.onReviewComment else { return false }
            case .labeledIssue: guard position.wakePolicy.onLabeledIssue else { return false }
            case .autoMerge, .postMerge: return false
            }
            let inserted = try sql.run("""
                INSERT OR IGNORE INTO position_events(position_id,event_key,kind,summary,status,detail,created_at)
                VALUES (?,?,?,?,'queued',?,?)
                """, [.text(positionId), .text(eventKey), .text(kind.rawValue),
                      .text(String(summary.prefix(300))), .text(String(detail.prefix(2000))),
                      .double(now.timeIntervalSince1970)])
            return inserted == 1
        }
    }

    func recordAutoMergeDecision(
        positionId: String,
        prNumber: Int,
        headSHA: String,
        summary: String,
        status: PositionEvent.Status,
        detail: String,
        now: Date = Date()
    ) throws {
        let key = "automerge:\(prNumber):\(headSHA)"
        let ts = now.timeIntervalSince1970
        let handled = (status == .merged || status == .autoMergeEnabled) ? SQLValue.double(ts) : .null
        try sql.run("""
            INSERT INTO position_events(position_id,event_key,kind,summary,status,detail,created_at,handled_at)
            VALUES (?,?, 'auto_merge', ?, ?, ?, ?, ?)
            ON CONFLICT(position_id,event_key) DO UPDATE SET
                summary=excluded.summary,
                status=excluded.status,
                detail=excluded.detail,
                handled_at=COALESCE(excluded.handled_at, position_events.handled_at)
            WHERE position_events.status IN ('blocked','attempting')
            """, [.text(positionId), .text(key), .text(String(summary.prefix(300))),
                  .text(status.rawValue), .text(String(detail.prefix(2000))),
                  .double(ts), handled])
    }

    /// Atomically claims one auto-merge attempt per (position, PR, SHA).
    /// Only an unseen SHA or a previously `blocked` evaluation may be claimed; `failed`, `attempting`,
    /// `auto_merge_enabled`, and `merged` are never retried automatically.
    func claimAutoMergeAttempt(positionId: String, prNumber: Int, headSHA: String, summary: String, now: Date = Date()) throws -> Bool {
        let key = "automerge:\(prNumber):\(headSHA)"
        let ts = now.timeIntervalSince1970
        return try sql.transaction {
            try recoverStaleAutoMergeAttempts(now: now)
            guard try !store.autonomyPaused() else { return false }
            let changed = try sql.run("""
                INSERT INTO position_events(position_id,event_key,kind,summary,status,detail,created_at)
                VALUES (?,?, 'auto_merge', ?, 'attempting', '', ?)
                ON CONFLICT(position_id,event_key) DO UPDATE SET
                    summary=excluded.summary,
                    status='attempting',
                    detail='',
                    created_at=excluded.created_at
                WHERE position_events.status='blocked'
                """, [.text(positionId), .text(key), .text(String(summary.prefix(300))), .double(ts)])
            return changed == 1
        }
    }

    func autoMergeRecorded(positionId: String, prNumber: Int, headSHA: String) throws -> Bool {
        let key = "automerge:\(prNumber):\(headSHA)"
        return try !sql.query("""
            SELECT 1 FROM position_events WHERE position_id=? AND event_key=? AND status IN ('attempting','merged','auto_merge_enabled','failed')
            """, [.text(positionId), .text(key)]).isEmpty
    }

    public func autoMergesToday(_ positionId: String, now: Date = Date(), calendar: Calendar = .current) throws -> Int {
        let start = calendar.startOfDay(for: now).timeIntervalSince1970
        return Int(try sql.query("""
            SELECT COUNT(*) AS n FROM position_events
            WHERE position_id=? AND kind='auto_merge' AND status IN ('merged','auto_merge_enabled') AND handled_at>=?
            """, [.text(positionId), .double(start)]).first?.int("n") ?? 0)
    }

    public func wakeShiftsToday(_ positionId: String, now: Date = Date(), calendar: Calendar = .current) throws -> Int {
        let start = calendar.startOfDay(for: now).timeIntervalSince1970
        return Int(try sql.query("""
            SELECT COUNT(DISTINCT shift_id) AS n FROM position_events
            WHERE position_id=? AND kind NOT IN ('auto_merge','post_merge') AND status='started' AND shift_id IS NOT NULL AND handled_at>=?
            """, [.text(positionId), .double(start)]).first?.int("n") ?? 0)
    }

    /// Positions with queued wake events that respect active state, budget, daily wake cap and cooldown.
    public func dueByEvents(now: Date = Date(), calendar: Calendar = .current) throws -> [(position: Position, events: [PositionEvent])] {
        guard try !store.autonomyPaused() else { return [] }
        var ready: [(position: Position, events: [PositionEvent])] = []
        for position in try all() where position.active && position.codes && position.wakePolicy.enabled {
            let pending = try queuedEvents(position.id)
            guard !pending.isEmpty else { continue }
            guard try running(position.id) == nil,
                  try spent(position.id, now: now, calendar: calendar) + position.shiftUSD <= position.monthUSD,
                  try wakeShiftsToday(position.id, now: now, calendar: calendar) < position.wakePolicy.maxWakeShiftsPerDay
            else { continue }
            if let last = try shifts(position.id, limit: 1).first(where: { $0.kind == .work }) {
                let reference = last.finishedAt ?? last.startedAt
                if now.timeIntervalSince(reference) < Double(position.wakePolicy.cooldownMinutes * 60) {
                    continue
                }
            }
            ready.append((position, pending))
        }
        return ready
    }

    /// Bridges PR watch snapshots into queued wake events for matching active coding positions.
    public func ingestWatchEvents(
        repo: String,
        number: Int,
        fresh: PullRequestWatch,
        changes: [PullRequestWatch.Change],
        now: Date = Date()
    ) throws -> Int {
        guard !fresh.finished else { return 0 }
        let target = repo.lowercased()
        var queued = 0
        for position in try all() where position.active && position.codes && position.wakePolicy.enabled {
            let matchesRepo = position.repository.lowercased() == target
                || (try? workspace(position)).flatMap { try? GitWorkbench(root: $0.path).githubRepositories().contains { $0.id == target } } == true
            guard matchesRepo else { continue }
            if position.wakePolicy.onCIFailure, fresh.isFailing, GitHubClient.validSHA(fresh.headRefOid) {
                if try recordWakeEvent(
                    positionId: position.id,
                    eventKey: "ci:\(number):\(fresh.headRefOid)",
                    kind: .ciFailed,
                    summary: "PR #\(number) 检查未通过（\(String(fresh.headRefOid.prefix(8)))）",
                    now: now
                ) { queued += 1 }
            }
            if position.wakePolicy.onReviewComment, changes.contains(.changesRequested) {
                if try recordWakeEvent(
                    positionId: position.id,
                    eventKey: "review:\(number):changes:\(fresh.headRefOid)",
                    kind: .reviewComment,
                    summary: "PR #\(number) 评审要求修改（\(String(fresh.headRefOid.prefix(8)))）",
                    now: now
                ) { queued += 1 }
            }
        }
        return queued
    }

    /// Positions with event waking or L2 auto-merge enabled that should poll GitHub even without open PR proposals.
    public func needsGitHubPolling() throws -> [Position] {
        try all().filter {
            $0.active && $0.codes && ($0.wakePolicy.enabled || $0.codeAutonomy == .autoMergeLowRisk)
        }
    }

    /// Evaluates L2 auto-merge policy for one live PR proposal and performs merge / auto-merge if eligible.
    func evaluateAutoMerge(for position: Position, pull: PositionProposal, client: GitHubClient, now: Date = Date()) async throws -> PositionRiskAssessment? {
        guard try !store.autonomyPaused(),
              position.active, position.codes, position.codeAutonomy == .autoMergeLowRisk,
              pull.status == .published, pull.waits,
              let number = Int(pull.url.split(separator: "/").last ?? "") else { return nil }
        let item = try await client.item(number: number)
        let detail = try await client.detail(item)
        let sha = detail.item.head?.sha ?? ""
        let today = try autoMergesToday(position.id, now: now)
        let assessment = Self.evaluateRisk(
            position: position,
            files: detail.files,
            checks: detail.checks,
            testsPassedCommand: pull.fileHash,
            autoMergesToday: today,
            mergeable: detail.item.mergeable,
            isDraft: detail.item.draft == true,
            headSHA: sha,
            truncated: detail.truncated
        )
        let label = "PR #\(number)（\(String(sha.prefix(8)))）"
        if !assessment.autoMergeEligible {
            try recordAutoMergeDecision(
                positionId: position.id, prNumber: number, headSHA: sha,
                summary: "\(label) · 风险 \(assessment.level.rawValue.uppercased())，已拦截",
                status: .blocked, detail: assessment.summary, now: now
            )
            return assessment
        }
        if detail.item.autoMerge != nil {
            try recordAutoMergeDecision(
                positionId: position.id, prNumber: number, headSHA: sha,
                summary: "\(label) · 已开启 GitHub 自动合并",
                status: .autoMergeEnabled, detail: "低风险，全部检查与测试通过", now: now
            )
            return assessment
        }
        if try autoMergeRecorded(positionId: position.id, prNumber: number, headSHA: sha) {
            return assessment
        }
        let account = try await client.login()
        let options = try await client.mergeOptions()
        guard let method = [GitHubClient.MergeMethod.squash, .merge, .rebase].first(where: { options.methods.contains($0) }) else {
            try recordAutoMergeDecision(
                positionId: position.id, prNumber: number, headSHA: sha,
                summary: "\(label) · 仓库未允许可用合并方式",
                status: .blocked, detail: "请在仓库设置中允许 Squash/Merge/Rebase", now: now
            )
            return assessment
        }
        guard detail.item.mergeableState == "clean" || options.automatic else {
            try recordAutoMergeDecision(
                positionId: position.id, prNumber: number, headSHA: sha,
                summary: "\(label) · 等待必需审查或仓库开启 Auto-Merge",
                status: .blocked, detail: "mergeable_state=\(detail.item.mergeableState ?? "unknown")，allow_auto_merge=false", now: now
            )
            return assessment
        }
        guard try claimAutoMergeAttempt(positionId: position.id, prNumber: number, headSHA: sha, summary: "\(label) · 正在自动合并", now: now) else {
            return assessment
        }
        if try store.autonomyPaused() {
            try recordAutoMergeDecision(
                positionId: position.id, prNumber: number, headSHA: sha,
                summary: "\(label) · 全局自治已暂停",
                status: .blocked, detail: String(localized: "全局自治已暂停，未执行自动合并。"), now: now
            )
            return assessment
        }
        do {
            if detail.item.mergeableState == "clean" {
                try await client.merge(detail, method: method, as: account)
                try sql.run("UPDATE position_proposals SET stats='merged' WHERE id=?", [.int(pull.id)])
                try recordAutoMergeDecision(
                    positionId: position.id, prNumber: number, headSHA: sha,
                    summary: "\(label) · 已自动合并（\(method.rawValue)）",
                    status: .merged, detail: "低风险（\(assessment.changedFiles) 文件，\(assessment.changedLines) 行），测试与 CI 全绿", now: now
                )
            } else {
                try await client.mergeLater(detail, method: method, as: account)
                try recordAutoMergeDecision(
                    positionId: position.id, prNumber: number, headSHA: sha,
                    summary: "\(label) · 已开启自动合并（\(method.rawValue)）",
                    status: .autoMergeEnabled, detail: "低风险，等待 GitHub 完成必需条件后自动合并", now: now
                )
            }
        } catch {
            try recordAutoMergeDecision(
                positionId: position.id, prNumber: number, headSHA: sha,
                summary: "\(label) · 自动合并失败",
                status: .failed, detail: error.localizedDescription, now: now
            )
            throw error
        }
        return assessment
    }
}
