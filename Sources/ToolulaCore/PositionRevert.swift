import Foundation

public struct PostMergeHealthOutcome: Equatable, Sendable {
    public let positionId: String
    public let prNumber: Int
    public let mergeSHA: String
    public let status: PositionEvent.Status
    public let revertURL: String?
    public let detail: String
}

extension Positions {
    static let postMergeWatchWindow: TimeInterval = 24 * 3600

    func recoverStalePostMergeAttempts(now: Date = Date()) throws {
        try sql.run("""
            UPDATE position_events SET status='failed',detail=?
            WHERE kind='post_merge' AND status='attempting' AND created_at<?
            """, [.text(String(localized: "上次自动回滚中断，请先到 GitHub 核对。")),
                  .double(now.timeIntervalSince1970 - 120)])
    }

    func recordPostMergeEvent(
        positionId: String,
        prNumber: Int,
        mergeSHA: String,
        summary: String,
        status: PositionEvent.Status,
        detail: String,
        now: Date = Date()
    ) throws {
        let key = "health:\(prNumber):\(mergeSHA)"
        let ts = now.timeIntervalSince1970
        let handled = (status == .healthy || status == .revertOpened || status == .failed || status == .blocked)
            ? SQLValue.double(ts) : .null
        try sql.run("""
            INSERT INTO position_events(position_id,event_key,kind,summary,status,detail,created_at,handled_at)
            VALUES (?,?, 'post_merge', ?, ?, ?, ?, ?)
            ON CONFLICT(position_id,event_key) DO UPDATE SET
                summary=excluded.summary,
                status=excluded.status,
                detail=excluded.detail,
                handled_at=COALESCE(excluded.handled_at, position_events.handled_at)
            WHERE position_events.status IN ('attempting','blocked')
            """, [.text(positionId), .text(key), .text(String(summary.prefix(300))),
                  .text(status.rawValue), .text(String(detail.prefix(2000))),
                  .double(ts), handled])
    }

    /// Atomically claims one post-merge revert attempt per (position, PR, mergeSHA).
    /// An unseen mergeSHA or a previously `blocked` row (e.g. auto-revert was off or Kill Switch paused)
    /// may be claimed; `attempting`, `healthy`, `revert_opened`, and `failed` are never retried.
    func claimPostMergeRevertAttempt(positionId: String, prNumber: Int, mergeSHA: String, summary: String, now: Date = Date()) throws -> Bool {
        let key = "health:\(prNumber):\(mergeSHA)"
        let ts = now.timeIntervalSince1970
        return try sql.transaction {
            try recoverStalePostMergeAttempts(now: now)
            guard try !store.autonomyPaused() else { return false }
            let changed = try sql.run("""
                INSERT INTO position_events(position_id,event_key,kind,summary,status,detail,created_at)
                VALUES (?,?, 'post_merge', ?, 'attempting', '', ?)
                ON CONFLICT(position_id,event_key) DO UPDATE SET
                    summary=excluded.summary,
                    status='attempting',
                    detail='',
                    created_at=excluded.created_at,
                    handled_at=NULL
                WHERE position_events.status='blocked'
                """, [.text(positionId), .text(key), .text(String(summary.prefix(300))), .double(ts)])
            return changed == 1
        }
    }

    /// Recently auto-merged PR numbers whose post-merge health check has not yet finished.
    func pendingPostMergeChecks(positionId: String, now: Date = Date()) throws -> [Int] {
        try recoverStalePostMergeAttempts(now: now)
        let since = now.timeIntervalSince1970 - Self.postMergeWatchWindow
        let rows = try sql.query("""
            SELECT event_key FROM position_events
            WHERE position_id=? AND kind='auto_merge' AND status IN ('merged','auto_merge_enabled') AND handled_at>=?
            ORDER BY handled_at DESC
            """, [.text(positionId), .double(since)])
        var seen = Set<Int>()
        return rows.compactMap { row -> Int? in
            guard let key = row.string("event_key") else { return nil }
            let parts = key.split(separator: ":")
            guard parts.count == 3, parts[0] == "automerge", let number = Int(parts[1]), number > 0 else { return nil }
            return seen.insert(number).inserted ? number : nil
        }
    }

    private func postMergeSettled(positionId: String, prNumber: Int, mergeSHA: String) throws -> Bool {
        let key = "health:\(prNumber):\(mergeSHA)"
        return try !sql.query("""
            SELECT 1 FROM position_events
            WHERE position_id=? AND event_key=? AND status IN ('attempting','healthy','revert_opened','failed')
            """, [.text(positionId), .text(key)]).isEmpty
    }

    /// True when any active low-risk auto-merge Position still has a PR within the 24-hour post-merge watch window
    /// that has not settled as healthy, revert-opened, failed, or intentionally blocked (when auto-revert is off).
    public func hasPendingPostMergeChecks(now: Date = Date()) throws -> Bool {
        for position in try all() where position.active && position.codes && position.codeAutonomy == .autoMergeLowRisk {
            let numbers = try pendingPostMergeChecks(positionId: position.id, now: now)
            for number in numbers {
                let terminal = position.riskPolicy.autoRevertOnPostMergeFailure
                    ? "('healthy','revert_opened','failed')"
                    : "('healthy','revert_opened','failed','blocked')"
                let settled = try !sql.query("""
                    SELECT 1 FROM position_events
                    WHERE position_id=? AND kind='post_merge' AND event_key LIKE ? AND status IN \(terminal)
                    """, [.text(position.id), .text("health:\(number):%")]).isEmpty
                if !settled { return true }
            }
        }
        return false
    }

    private static func safeBranchName(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix("-") && !name.hasPrefix("/") && !name.hasSuffix("/")
            && !name.hasSuffix(".lock") && !name.contains("..") && !name.contains("//")
            && !name.contains("@{") && !name.utf8.contains(0)
            && name.range(of: #"^[a-zA-Z0-9._/-]+\z"#, options: .regularExpression) != nil
    }

    /// Inspects post-merge CI on auto-merged PRs and opens a revert PR if checks fail on the base branch.
    public func checkPostMergeHealth(now: Date = Date()) async throws -> [PostMergeHealthOutcome] {
        guard try !store.autonomyPaused() else { return [] }
        var outcomes: [PostMergeHealthOutcome] = []
        for position in try all() where position.active && position.codes && position.codeAutonomy == .autoMergeLowRisk {
            let numbers = try pendingPostMergeChecks(positionId: position.id, now: now)
            guard !numbers.isEmpty, let tree = try workspace(position) else { continue }
            let ghClient: GitHubClient
            do { ghClient = try positionGitHubClient(tree) } catch { continue }
            for number in numbers {
                guard let item = try? await ghClient.item(number: number),
                      item.merged == true,
                      let mergeSHA = item.mergeCommitSha, GitHubClient.validSHA(mergeSHA),
                      let baseBranch = item.base?.ref, Self.safeBranchName(baseBranch) else { continue }
                if try postMergeSettled(positionId: position.id, prNumber: number, mergeSHA: mergeSHA) { continue }
                guard let checks = try? await ghClient.commitChecks(sha: mergeSHA), !checks.isEmpty else { continue }
                if checks.contains(where: { $0.status != "completed" }) { continue }

                let shortSHA = String(mergeSHA.prefix(8))
                let failing = checks.filter {
                    ["failure", "timed_out", "action_required"].contains($0.conclusion ?? "")
                }
                if failing.isEmpty {
                    guard checks.contains(where: { $0.conclusion == "success" }) else { continue }
                    let summary = "PR #\(number) 合并后 CI 通过（\(shortSHA)）"
                    try recordPostMergeEvent(
                        positionId: position.id, prNumber: number, mergeSHA: mergeSHA,
                        summary: summary, status: .healthy,
                        detail: "全部 \(checks.count) 项检查通过", now: now
                    )
                    outcomes.append(PostMergeHealthOutcome(
                        positionId: position.id, prNumber: number, mergeSHA: mergeSHA,
                        status: .healthy, revertURL: nil, detail: summary
                    ))
                    continue
                }

                let failedList = failing.prefix(5).map { "\($0.name) · \($0.result)" }.joined(separator: ", ")
                if !position.riskPolicy.autoRevertOnPostMergeFailure {
                    let detail = "失败检查：\(failedList)（未开启自动开 Revert PR）"
                    try recordPostMergeEvent(
                        positionId: position.id, prNumber: number, mergeSHA: mergeSHA,
                        summary: "PR #\(number) 合并后 CI 失败（\(shortSHA)）",
                        status: .blocked, detail: detail, now: now
                    )
                    outcomes.append(PostMergeHealthOutcome(
                        positionId: position.id, prNumber: number, mergeSHA: mergeSHA,
                        status: .blocked, revertURL: nil, detail: detail
                    ))
                    continue
                }

                guard try claimPostMergeRevertAttempt(
                    positionId: position.id, prNumber: number, mergeSHA: mergeSHA,
                    summary: "PR #\(number) 合并后 CI 失败，正在创建 Revert PR（\(shortSHA)）", now: now
                ) else { continue }

                let outcome = await openRevertPR(
                    position: position, tree: tree, pr: item, mergeSHA: mergeSHA,
                    baseBranch: baseBranch, failedList: failedList, ghClient: ghClient, now: now
                )
                outcomes.append(outcome)
            }
        }
        return outcomes
    }

    private func openRevertPR(
        position: Position,
        tree: WorktreeRecord,
        pr: GitHubItem,
        mergeSHA: String,
        baseBranch: String,
        failedList: String,
        ghClient: GitHubClient,
        now: Date
    ) async -> PostMergeHealthOutcome {
        let number = pr.number ?? 0
        let shortSHA = String(mergeSHA.prefix(8))
        let branch = "orkyn/revert-pr-\(number)-\(shortSHA)"
        let git = GitWorkbench(root: tree.path)

        func runGit(_ args: [String], cwd: String? = nil, network: GitIssue? = nil) throws -> String {
            let cmd = ["-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false", "-c", "commit.gpgsign=false"] + args
            if let cwd {
                return try WorkspaceManager.runGit(cmd, cwd: cwd).trimmingCharacters(in: .newlines)
            }
            return String(decoding: try git.git(cmd, seconds: 120, network: network), as: UTF8.self).trimmingCharacters(in: .newlines)
        }

        func fail(_ message: String) -> PostMergeHealthOutcome {
            _ = try? recordPostMergeEvent(
                positionId: position.id, prNumber: number, mergeSHA: mergeSHA,
                summary: "PR #\(number) 自动回滚未完成（\(shortSHA)）",
                status: .failed, detail: message, now: now
            )
            return PostMergeHealthOutcome(
                positionId: position.id, prNumber: number, mergeSHA: mergeSHA,
                status: .failed, revertURL: nil, detail: message
            )
        }

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("orkyn-revert-\(UUID().uuidString)", isDirectory: true)
        var worktreeAdded = false
        defer {
            if worktreeAdded {
                _ = try? runGit(["worktree", "remove", "--force", tempDir.path])
                _ = try? runGit(["worktree", "prune"])
            }
            try? FileManager.default.removeItem(at: tempDir)
        }

        do {
            let remotes = try git.remotes().map(\.name)
            guard let remote = remotes.contains("origin") ? "origin" : remotes.first else {
                return fail("找不到 Git 远端仓库。")
            }
            let baseRef = "refs/remotes/\(remote)/\(baseBranch)"
            _ = try runGit(["fetch", "--no-tags", "--no-recurse-submodules", "--", remote,
                            "+refs/heads/\(baseBranch):\(baseRef)"], network: .fetchFailed)
            guard (try? runGit(["merge-base", "--is-ancestor", mergeSHA, baseRef])) != nil else {
                return fail("合并提交 \(shortSHA) 不在 \(baseBranch) 历史中，已跳过自动回滚。")
            }

            // Inspect parent count so merge commits use -m 1 and octopus merges refuse cleanly.
            let parentsLine = try runGit(["rev-list", "--parents", "-n", "1", mergeSHA])
            let parentCount = max(0, parentsLine.split(separator: " ").count - 1)
            guard parentCount == 1 || parentCount == 2 else {
                return fail("不支持自动回滚 \(parentCount) 个父提交的合并提交。")
            }

            _ = try runGit(["worktree", "add", "--detach", tempDir.path, baseRef])
            worktreeAdded = true

            var identityArgs: [String] = []
            if (try? runGit(["config", "user.name"], cwd: tempDir.path)).map(\.isEmpty) ?? true {
                identityArgs += ["-c", "user.name=Orkyn"]
            }
            if (try? runGit(["config", "user.email"], cwd: tempDir.path)).map(\.isEmpty) ?? true {
                identityArgs += ["-c", "user.email=orkyn@localhost"]
            }
            let revertArgs = identityArgs + ["revert", "--no-edit"] + (parentCount == 2 ? ["-m", "1"] : []) + [mergeSHA]
            _ = try runGit(revertArgs, cwd: tempDir.path)

            let head = try runGit(["rev-parse", "--verify", "HEAD"], cwd: tempDir.path)
            if try store.autonomyPaused() {
                let message = "全局自治已暂停，已取消推送回滚分支。"
                _ = try? recordPostMergeEvent(
                    positionId: position.id, prNumber: number, mergeSHA: mergeSHA,
                    summary: "PR #\(number) 自动回滚已中止（\(shortSHA)）",
                    status: .blocked, detail: message, now: now
                )
                return PostMergeHealthOutcome(
                    positionId: position.id, prNumber: number, mergeSHA: mergeSHA,
                    status: .blocked, revertURL: nil, detail: message
                )
            }

            _ = try runGit(["push", "--no-force", "--no-follow-tags", "--recurse-submodules=no", "--",
                            remote, "\(head):refs/heads/\(branch)"], cwd: tempDir.path, network: .pushFailed)

            let title = String("Revert \"\(pr.heading)\" (#\(number))".prefix(72))
            let body = """
                Post-merge checks failed on `\(baseBranch)` after merging #\(number) (`\(shortSHA)`).

                Failed checks: \(failedList)

                This revert PR was opened automatically by Orkyn. Merging stays with the owner.
                """
            let url: String
            if let existing = try await ghClient.pullRequests(branches: [branch]).first(where: \.live) {
                url = existing.url.absoluteString
            } else {
                let opened = try await ghClient.openPR(title: title, body: body, base: baseBranch, branch: branch, head: head, ready: true)
                url = opened.url(in: ghClient.repo).absoluteString
            }
            let detail = "失败检查：\(failedList)\nRevert PR：\(url)"
            try recordPostMergeEvent(
                positionId: position.id, prNumber: number, mergeSHA: mergeSHA,
                summary: "PR #\(number) 合并后 CI 失败，已自动开 Revert PR",
                status: .revertOpened, detail: detail, now: now
            )
            return PostMergeHealthOutcome(
                positionId: position.id, prNumber: number, mergeSHA: mergeSHA,
                status: .revertOpened, revertURL: url, detail: detail
            )
        } catch {
            return fail(error.localizedDescription)
        }
    }
}
