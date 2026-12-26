import Foundation
import XCTest
@testable import ToolulaCore

final class PositionAutonomyTests: XCTestCase {
    private var dir: URL!
    private var repo: URL!
    private var layout: CorePathLayout!
    private var store: ToolulaDatabase!
    private var core: Positions!
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }

    private func git(_ args: String...) throws {
        _ = try WorkspaceManager.runGit(args, cwd: repo.path)
    }

    private func write(_ name: String, _ contents: String, executable: Bool = false) throws {
        let url = dir.appendingPathComponent(name)
        try Data(contents.utf8).write(to: url)
        if executable {
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        }
    }

    private func makeFile(_ filename: String, previous: String? = nil, status: String = "modified",
                          additions: Int = 5, deletions: Int = 2, patch: String? = "@@ -1 +1 @@\n+ok") -> GitHubFile {
        GitHubFile(filename: filename, previousFilename: previous, additions: additions,
                   deletions: deletions, status: status, patch: patch)
    }

    private func makeCheck(_ name: String = "CI", status: String = "completed", conclusion: String? = "success") -> GitHubCheck {
        GitHubCheck(id: 1, name: name, status: status, conclusion: conclusion, steps: nil)
    }

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("orkyn-pos-auto-\(UUID())")
        repo = dir.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try git("init", "-q", "-b", "main")
        try git("config", "user.name", "Test")
        try git("config", "user.email", "test@example.org")
        try git("config", "commit.gpgSign", "false")
        try git("config", "core.hooksPath", "/dev/null")
        try git("commit", "--allow-empty", "-m", "base")
        try git("remote", "add", "origin", "git@github.com:demo/photos.git")

        layout = CorePathLayout(root: dir.appendingPathComponent("home"))
        store = try ToolulaDatabase(layout: layout)
        core = Positions(store: store)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func makeEngineer(_ edit: (inout Position) -> Void = { _ in }) throws -> Position {
        var pos = Position(name: "Engineer", mission: "Fix bugs safely")
        pos.projectPath = repo.path
        pos.repository = "demo/photos"
        pos.codes = true
        pos.testCommand = "swift test --disable-sandbox"
        pos.codeAutonomy = .autoMergeLowRisk
        pos.riskPolicy = PositionRiskPolicy(allowedPaths: ["Sources/App", "docs/"], maxChangedFiles: 4, maxChangedLines: 100, maxAutoMergesPerDay: 2)
        pos.wakePolicy = PositionWakePolicy(enabled: true, onCIFailure: true, onReviewComment: true, onLabeledIssue: true, cooldownMinutes: 30, maxWakeShiftsPerDay: 2)
        pos.active = true
        edit(&pos)
        return try core.save(pos)
    }

    func testRiskEvaluationFailsClosedAndBlocksHighRiskFiles() throws {
        let sha = String(repeating: "a", count: 40)
        let pos = try makeEngineer()

        // Valid low-risk change passes.
        let ok = Positions.evaluateRisk(
            position: pos,
            files: [makeFile("Sources/App/Home.swift"), makeFile("docs/notes.md")],
            checks: [makeCheck()],
            testsPassedCommand: pos.testCommand,
            autoMergesToday: 0,
            mergeable: true,
            isDraft: false,
            headSHA: sha
        )
        XCTAssertEqual(ok.level, .low)
        XCTAssertTrue(ok.autoMergeEligible)
        XCTAssertTrue(ok.reasons.isEmpty)

        // Empty allowlist fails closed.
        var noAllow = pos
        noAllow.riskPolicy.allowedPaths = []
        let emptyAllow = Positions.evaluateRisk(
            position: noAllow, files: [makeFile("docs/notes.md")], checks: [makeCheck()],
            testsPassedCommand: pos.testCommand, autoMergesToday: 0, mergeable: true, isDraft: false, headSHA: sha
        )
        XCTAssertEqual(emptyAllow.level, .medium)
        XCTAssertFalse(emptyAllow.autoMergeEligible)

        // Prefix collision ("Sources/AppEvil/x.swift") must NOT match "Sources/App".
        let prefixBypass = Positions.evaluateRisk(
            position: pos, files: [makeFile("Sources/AppEvil/x.swift")], checks: [makeCheck()],
            testsPassedCommand: pos.testCommand, autoMergesToday: 0, mergeable: true, isDraft: false, headSHA: sha
        )
        XCTAssertEqual(prefixBypass.level, .medium)
        XCTAssertFalse(prefixBypass.autoMergeEligible)

        // Renaming from a workflow or high-risk file is HIGH risk even if destination is allowed.
        let renameBypass = Positions.evaluateRisk(
            position: pos, files: [makeFile("docs/ci.md", previous: ".github/workflows/ci.yml", status: "renamed")],
            checks: [makeCheck()], testsPassedCommand: pos.testCommand, autoMergesToday: 0, mergeable: true, isDraft: false, headSHA: sha
        )
        XCTAssertEqual(renameBypass.level, .high)
        XCTAssertFalse(renameBypass.autoMergeEligible)

        // Deleting a test file, changing Package.swift, missing patch, or stale test command all block.
        let deleteTest = Positions.evaluateRisk(
            position: pos, files: [makeFile("Tests/AppTests.swift", status: "removed")],
            checks: [makeCheck()], testsPassedCommand: pos.testCommand, autoMergesToday: 0, mergeable: true, isDraft: false, headSHA: sha
        )
        XCTAssertEqual(deleteTest.level, .high)

        let pkg = Positions.evaluateRisk(
            position: pos, files: [makeFile("Package.swift")],
            checks: [makeCheck()], testsPassedCommand: pos.testCommand, autoMergesToday: 0, mergeable: true, isDraft: false, headSHA: sha
        )
        XCTAssertEqual(pkg.level, .high)

        let wrongTests = Positions.evaluateRisk(
            position: pos, files: [makeFile("docs/a.md")],
            checks: [makeCheck()], testsPassedCommand: "echo ok", autoMergesToday: 0, mergeable: true, isDraft: false, headSHA: sha
        )
        XCTAssertEqual(wrongTests.level, .medium)

        // Oversized diff, daily cap, draft, pending checks and missing checks all block.
        let big = Positions.evaluateRisk(
            position: pos, files: [makeFile("docs/a.md", patch: String(repeating: "x", count: 49 * 1024))],
            checks: [makeCheck()], testsPassedCommand: pos.testCommand, autoMergesToday: 0, mergeable: true, isDraft: false, headSHA: sha
        )
        XCTAssertFalse(big.autoMergeEligible)

        let capped = Positions.evaluateRisk(
            position: pos, files: [makeFile("docs/a.md")],
            checks: [makeCheck()], testsPassedCommand: pos.testCommand, autoMergesToday: 2, mergeable: true, isDraft: false, headSHA: sha
        )
        XCTAssertFalse(capped.autoMergeEligible)

        let noChecks = Positions.evaluateRisk(
            position: pos, files: [makeFile("docs/a.md")],
            checks: [], testsPassedCommand: pos.testCommand, autoMergesToday: 0, mergeable: true, isDraft: false, headSHA: sha
        )
        XCTAssertFalse(noChecks.autoMergeEligible)
    }

    func testPolicyNormalizationAndLegacyBackwardsCompatibility() throws {
        let pos = try makeEngineer {
            $0.riskPolicy = PositionRiskPolicy(
                allowedPaths: [" ./docs/ ", "../secrets", "Tests/*", "Tests", "Tests/"],
                maxChangedFiles: 999, maxChangedLines: 1, maxAutoMergesPerDay: 99
            )
            $0.wakePolicy = PositionWakePolicy(enabled: true, cooldownMinutes: 1, maxWakeShiftsPerDay: 99)
        }
        XCTAssertEqual(pos.riskPolicy.allowedPaths, ["docs", "Tests"])
        XCTAssertEqual(pos.riskPolicy.maxChangedFiles, 50)
        XCTAssertEqual(pos.riskPolicy.maxChangedLines, 10)
        XCTAssertEqual(pos.riskPolicy.maxAutoMergesPerDay, 10)
        XCTAssertEqual(pos.wakePolicy.cooldownMinutes, 5)
        XCTAssertEqual(pos.wakePolicy.maxWakeShiftsPerDay, 20)

        // Legacy saved position JSON without the v33 autonomy/risk/wake fields defaults cleanly.
        var base = Position(name: "Legacy", mission: "Keep")
        base.codes = true
        base.opensPulls = false
        var obj = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(base)) as? [String: Any])
        obj.removeValue(forKey: "codeAutonomyRaw")
        obj.removeValue(forKey: "riskPolicyData")
        obj.removeValue(forKey: "wakePolicyData")
        let legacyData = try JSONSerialization.data(withJSONObject: obj)
        let legacy = try JSONDecoder().decode(Position.self, from: legacyData)
        XCTAssertEqual(legacy.codeAutonomy, .draft)
        XCTAssertFalse(legacy.wakePolicy.enabled)
        XCTAssertTrue(legacy.riskPolicy.allowedPaths.isEmpty)
    }

    func testEventWakeDeduplicatesRespectsCooldownAndDailyCapAndBrief() throws {
        let pos = try makeEngineer()
        let base = calendar.date(from: DateComponents(year: 2027, month: 1, day: 4, hour: 10))!

        XCTAssertTrue(try core.recordWakeEvent(positionId: pos.id, eventKey: "ci:12:abc", kind: .ciFailed, summary: "PR #12 CI failed", now: base))
        XCTAssertFalse(try core.recordWakeEvent(positionId: pos.id, eventKey: "ci:12:abc", kind: .ciFailed, summary: "PR #12 CI failed", now: base))

        let ready = try core.dueByEvents(now: base, calendar: calendar)
        XCTAssertEqual(ready.count, 1)
        XCTAssertEqual(ready[0].events.count, 1)

        // Start shift consuming event; verify prompt contains triggering event.
        let shift1 = try core.start(pos.id, triggerEvents: ready[0].events, now: base, launch: {})
        let session = try XCTUnwrap(store.agentSession(id: shift1.session, worktreeId: pos.worktreeId))
        XCTAssertTrue(try XCTUnwrap(session.entries.first?.text).contains("PR #12 CI failed"))

        // Finish shift1 right away.
        try store.db.run("DELETE FROM agent_turns WHERE session_id=?", [.text(shift1.session.uuidString)])
        var ended = session
        ended.busy = false
        ended.entries.append(AgentEntry(.assistant, "done"))
        try store.saveAgentSession(ended)
        _ = try core.sync(now: base.addingTimeInterval(60))

        // Second event inside 30m cooldown is held back.
        XCTAssertTrue(try core.recordWakeEvent(positionId: pos.id, eventKey: "issue:9", kind: .labeledIssue, summary: "Issue #9", now: base.addingTimeInterval(120)))
        XCTAssertTrue(try core.dueByEvents(now: base.addingTimeInterval(600), calendar: calendar).isEmpty)

        // After cooldown expires, event wakes shift2.
        let afterCooldown = base.addingTimeInterval(35 * 60)
        let ready2 = try core.dueByEvents(now: afterCooldown, calendar: calendar)
        XCTAssertEqual(ready2.count, 1)
        let shift2 = try core.start(pos.id, triggerEvents: ready2[0].events, now: afterCooldown, launch: {})
        try store.db.run("DELETE FROM agent_turns WHERE session_id=?", [.text(shift2.session.uuidString)])
        var ended2 = try XCTUnwrap(store.agentSession(id: shift2.session, worktreeId: pos.worktreeId))
        ended2.busy = false
        ended2.entries.append(AgentEntry(.assistant, "done"))
        try store.saveAgentSession(ended2)
        _ = try core.sync(now: afterCooldown.addingTimeInterval(60))

        // Third event on same day is blocked by maxWakeShiftsPerDay = 2.
        let later = base.addingTimeInterval(120 * 60)
        XCTAssertTrue(try core.recordWakeEvent(positionId: pos.id, eventKey: "issue:10", kind: .labeledIssue, summary: "Issue #10", now: later))
        XCTAssertTrue(try core.dueByEvents(now: later, calendar: calendar).isEmpty)
        XCTAssertEqual(try core.wakeShiftsToday(pos.id, now: later, calendar: calendar), 2)
    }

    func testFollowAutoMergesCleanLowRiskPRAndBlocksHighRiskPR() async throws {
        let sha = String(repeating: "b", count: 40)
        let pos = try makeEngineer()
        try core.prepareCode(pos.id)
        let ghPath = dir.appendingPathComponent("gh").path
        let mergeFile = dir.appendingPathComponent("merges").path
        try write("file_path", "docs/guide.md")
        try write("merge_state", "clean")
        try write("gh", #"""
        #!/bin/sh
        set -eu
        cd "$(dirname "$0")"
        file_path=$(cat file_path)
        merge_state=$(cat merge_state)
        case "$8" in
          user) echo '{"login":"demo"}' ;;
          repos/demo/photos) echo '{"allow_squash_merge":true,"allow_merge_commit":false,"allow_rebase_merge":false,"allow_auto_merge":true}' ;;
          graphql)
            cat > last_graphql
            echo "{\"data\":{\"repository\":{\"nameWithOwner\":\"demo/photos\",\"defaultBranchRef\":{\"name\":\"main\"},\"b0\":{\"nodes\":[{\"number\":42,\"title\":\"Update guide\",\"url\":\"https://github.com/demo/photos/pull/42\",\"state\":\"OPEN\",\"isDraft\":false,\"headRefName\":\"orkyn/guide\",\"headRefOid\":\"\#(sha)\",\"headRepository\":{\"nameWithOwner\":\"demo/photos\"},\"mergeable\":\"MERGEABLE\",\"reviewDecision\":\"APPROVED\",\"commits\":{\"nodes\":[{\"commit\":{\"statusCheckRollup\":{\"state\":\"SUCCESS\"}}}]}}]}}}}" ;;
          repos/demo/photos/issues/42) echo '{"id":9,"number":42,"pull_request":{}}' ;;
          repos/demo/photos/pulls/42)
            echo "{\"id\":9,\"number\":42,\"state\":\"open\",\"merged\":false,\"draft\":false,\"mergeable\":true,\"mergeable_state\":\"$merge_state\",\"head\":{\"ref\":\"orkyn/guide\",\"sha\":\"\#(sha)\"},\"base\":{\"ref\":\"main\",\"sha\":\"\#(sha)\"},\"updated_at\":\"t1\",\"title\":\"Update guide\"}" ;;
          repos/demo/photos/issues/42/comments\?*) echo '[]' ;;
          repos/demo/photos/pulls/42/files\?*) printf '%s\n' "[{\"filename\":\"$file_path\",\"status\":\"modified\",\"additions\":3,\"deletions\":1,\"patch\":\"@@ -1 +1 @@\\n+hi\"}]" ;;
          repos/demo/photos/pulls/42/reviews\?*) echo '[]' ;;
          repos/demo/photos/pulls/42/comments\?*) echo '[]' ;;
          repos/demo/photos/commits/*/check-runs\?*) echo '{"check_runs":[{"id":1,"name":"Tests","status":"completed","conclusion":"success"}]}' ;;
          repos/demo/photos/pulls/42/merge)
            cat >> merges
            echo '{"merged":true}' ;;
          *) exit 5 ;;
        esac
        """#, executable: true)

        var authed = Positions(store: store)
        authed.github = { GitHubClient(repo: $0, binary: ghPath) }

        // First insert a published PR proposal that passed the configured testCommand.
        try store.db.run("""
            INSERT INTO position_proposals(position_id,channel,title,body,reason,file_hash,status,url,stats,created_at)
            VALUES (?,?,?,?,?,?, 'published', ?, 'open', ?)
            """, [.text(pos.id), .text(Positions.pullRequest), .text("Update guide"), .text("body"),
                  .text("orkyn/guide"), .text(pos.testCommand),
                  .text("https://github.com/demo/photos/pull/42"), .double(Date().timeIntervalSince1970)])
        let pull = try XCTUnwrap(authed.openPulls().first)

        // High-risk file is blocked with zero merge calls.
        try write("file_path", ".github/workflows/ci.yml")
        try await authed.follow([pull])
        XCTAssertFalse(FileManager.default.fileExists(atPath: mergeFile))
        XCTAssertEqual(try authed.events(pos.id).first?.status, .blocked)

        // Low-risk clean PR merges automatically once and increments daily counter.
        try write("file_path", "docs/guide.md")
        try await authed.follow([pull])
        XCTAssertTrue(FileManager.default.fileExists(atPath: mergeFile))
        XCTAssertEqual(try authed.events(pos.id).first?.status, .merged)
        XCTAssertEqual(try authed.autoMergesToday(pos.id), 1)
        XCTAssertEqual(try authed.proposals(pos.id).first?.stats, "merged")
    }

    func testPRWatchFailureQueuesEventForMatchingPosition() throws {
        let sha = String(repeating: "c", count: 40)
        let pos = try makeEngineer()
        let snap = PullRequestWatch(state: "OPEN", isDraft: false, headRefOid: sha, mergeable: "MERGEABLE",
                                    reviewDecision: "CHANGES_REQUESTED", checks: "FAILURE", comment: nil, review: nil, threads: 0)
        let queued = try core.ingestWatchEvents(repo: "Demo/Photos", number: 7, fresh: snap, changes: [.failed, .changesRequested])
        XCTAssertEqual(queued, 2)
        XCTAssertEqual(try core.events(pos.id).count, 2)
    }
}
