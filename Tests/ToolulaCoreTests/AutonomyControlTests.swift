import Foundation
import XCTest
@testable import ToolulaCore

final class AutonomyControlTests: XCTestCase {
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

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("orkyn-autonomy-\(UUID())")
        repo = dir.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        _ = try WorkspaceManager.runGit(["init", "-q", "-b", "main"], cwd: repo.path)
        _ = try WorkspaceManager.runGit(["config", "user.name", "Test"], cwd: repo.path)
        _ = try WorkspaceManager.runGit(["config", "user.email", "test@example.org"], cwd: repo.path)
        _ = try WorkspaceManager.runGit(["config", "commit.gpgSign", "false"], cwd: repo.path)
        _ = try WorkspaceManager.runGit(["config", "core.hooksPath", "/dev/null"], cwd: repo.path)
        _ = try WorkspaceManager.runGit(["commit", "--allow-empty", "-m", "base"], cwd: repo.path)
        _ = try WorkspaceManager.runGit(["remote", "add", "origin", "git@github.com:demo/photos.git"], cwd: repo.path)

        layout = CorePathLayout(root: dir.appendingPathComponent("home"))
        store = try ToolulaDatabase(layout: layout)
        core = Positions(store: store)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    func testSchemaUpgradeFrom33PreservesCapacityAndKeepAwake() throws {
        try store.setAgentCapacity(4)
        try store.setKeepsAwake(false)
        try store.db.setUserVersion(33)
        let upgraded = try ToolulaDatabase(layout: layout)
        XCTAssertEqual(try upgraded.db.userVersion, 39)
        XCTAssertFalse(try upgraded.autonomyPaused())
        try upgraded.setAutonomyPaused(true)
        XCTAssertTrue(try upgraded.autonomyPaused())
        XCTAssertEqual(try upgraded.agentCapacity(), 4)
        XCTAssertFalse(try upgraded.keepsAwake())
        try upgraded.setKeepsAwake(true)
        XCTAssertTrue(try upgraded.autonomyPaused())
        try upgraded.setAgentCapacity(8)
        XCTAssertTrue(try upgraded.autonomyPaused())
    }

    func testKillSwitchStopsBotsPositionsEventsPublishingAndRepairCreation() throws {
        let project = try WorkspaceManager(store: store, layout: layout).addProject(path: repo.path, kind: .git)
        let bot = BotRecord(
            name: "Nightly", role: "Test", preamble: "Check",
            projectId: project.id, runner: .codex, scheduleKind: .interval,
            intervalMinutes: 1, autoApprove: true, enabled: true,
            createdAt: Date().addingTimeInterval(-3600)
        )
        try store.upsertBot(bot)

        let day = calendar.date(from: DateComponents(year: 2027, month: 1, day: 4, hour: 12))!
        var pos = Position(name: "Engineer", mission: "Fix")
        pos.projectPath = repo.path
        pos.repository = "demo/photos"
        pos.codes = true
        pos.autonomous = true
        pos.testCommand = "swift test --disable-sandbox"
        pos.codeAutonomy = .autoMergeLowRisk
        pos.riskPolicy = PositionRiskPolicy(allowedPaths: ["docs"])
        pos.wakePolicy = PositionWakePolicy(enabled: true, onCIFailure: true)
        pos.active = true
        pos.activatedAt = day.addingTimeInterval(-86400)
        pos = try core.save(pos)

        XCTAssertTrue(try core.recordWakeEvent(positionId: pos.id, eventKey: "ci:1:aaa", kind: .ciFailed, summary: "CI fail", now: day))
        try store.saveGitHubWatch(GitHubWatch(repo: "demo/photos", number: 42, autoFix: true))

        // Pause global autonomy.
        try store.setAutonomyPaused(true)
        XCTAssertTrue(try BotRuntime(store: store, layout: layout).scheduleDue(now: Date()).isEmpty)
        XCTAssertTrue(try core.due(now: day, calendar: calendar).isEmpty)
        XCTAssertTrue(try core.dueByEvents(now: day, calendar: calendar).isEmpty)
        XCTAssertTrue(try core.toCheck(now: day).isEmpty)
        XCTAssertTrue(try core.toPublish(now: day).isEmpty)

        // PR watch still updates cursor, but refuses to queue new repair tasks while paused.
        let sha = String(repeating: "a", count: 40)
        let failing = PullRequestWatch(state: "OPEN", isDraft: false, headRefOid: sha, mergeable: "MERGEABLE",
                                       reviewDecision: nil, checks: "FAILURE", comment: nil, review: nil, threads: 0)
        let pausedOutcome = try store.recordPullRequestWatchUpdate(repo: "demo/photos", number: 42, fresh: failing, title: "Fail")
        XCTAssertNil(pausedOutcome.repair)
        XCTAssertNotNil(try store.githubWatch(repo: "demo/photos", number: 42)?.snapshot)

        let status = try store.autonomyStatus()
        XCTAssertTrue(status.paused)
        XCTAssertEqual(status.enabledBots, 1)
        XCTAssertEqual(status.activePositions, 1)
        XCTAssertEqual(status.queuedPositionEvents, 1)
        XCTAssertEqual(status.pendingRepairs, 0)

        // Resuming restores scheduling and allows repair creation.
        try store.setAutonomyPaused(false)
        XCTAssertEqual(try core.due(now: day, calendar: calendar).map(\.id), [pos.id])
        XCTAssertEqual(try core.dueByEvents(now: day, calendar: calendar).map(\.position.id), [pos.id])
        let resumedOutcome = try store.recordPullRequestWatchUpdate(repo: "demo/photos", number: 42, fresh: failing, title: "Fail")
        XCTAssertNotNil(resumedOutcome.repair)
    }

    func testAutoMergeClaimPreventsDoubleExecutionAndRecoversStaleAttempt() throws {
        var pos = Position(name: "Engineer", mission: "Fix")
        pos.projectPath = repo.path
        pos.codes = true
        pos.active = true
        pos = try core.save(pos)

        let sha = String(repeating: "d", count: 40)
        let now = Date()
        XCTAssertTrue(try core.claimAutoMergeAttempt(positionId: pos.id, prNumber: 9, headSHA: sha, summary: "merging", now: now))
        // Second concurrent claim must fail.
        XCTAssertFalse(try core.claimAutoMergeAttempt(positionId: pos.id, prNumber: 9, headSHA: sha, summary: "merging", now: now))
        XCTAssertTrue(try core.autoMergeRecorded(positionId: pos.id, prNumber: 9, headSHA: sha))

        // After crash timeout (>120s), attempt turns failed (not blindly retried).
        try core.recoverStaleAutoMergeAttempts(now: now.addingTimeInterval(180))
        XCTAssertEqual(try core.events(pos.id).first?.status, .failed)
        XCTAssertFalse(try core.claimAutoMergeAttempt(positionId: pos.id, prNumber: 9, headSHA: sha, summary: "retry?", now: now.addingTimeInterval(200)))

        // A `blocked` evaluation CAN later be claimed once conditions pass.
        let sha2 = String(repeating: "e", count: 40)
        try core.recordAutoMergeDecision(positionId: pos.id, prNumber: 10, headSHA: sha2, summary: "blocked", status: .blocked, detail: "pending", now: now)
        XCTAssertTrue(try core.claimAutoMergeAttempt(positionId: pos.id, prNumber: 10, headSHA: sha2, summary: "merging", now: now))

        // Kill Switch blocks claiming.
        try store.setAutonomyPaused(true)
        let sha3 = String(repeating: "f", count: 40)
        XCTAssertFalse(try core.claimAutoMergeAttempt(positionId: pos.id, prNumber: 11, headSHA: sha3, summary: "paused", now: now))
    }

    func testDaemonAutonomyEndpointsToggleKillSwitch() async throws {
        let server = PelorusDaemonServer(db: store, layout: layout, port: 0)
        let desc = try server.start()
        defer { server.stop() }

        let url = URL(string: "\(desc.baseURLString)/v1/autonomy")!
        let (getData, getResp) = try await URLSession.shared.data(from: url)
        XCTAssertEqual((getResp as? HTTPURLResponse)?.statusCode, 200)
        struct Envelope: Decodable { let ok: Bool; let result: AutonomyStatus }
        let initial = try JSONDecoder().decode(Envelope.self, from: getData)
        XCTAssertTrue(initial.ok)
        XCTAssertFalse(initial.result.paused)

        // Malformed body rejected with 400.
        var bad = URLRequest(url: url)
        bad.httpMethod = "POST"
        bad.httpBody = Data("{\"paused\":\"yes\"}".utf8)
        let (_, badResp) = try await URLSession.shared.data(for: bad)
        XCTAssertEqual((badResp as? HTTPURLResponse)?.statusCode, 400)

        // Valid pause toggle persists.
        var post = URLRequest(url: url)
        post.httpMethod = "POST"
        post.httpBody = Data("{\"paused\":true}".utf8)
        let (postData, postResp) = try await URLSession.shared.data(for: post)
        XCTAssertEqual((postResp as? HTTPURLResponse)?.statusCode, 200)
        let paused = try JSONDecoder().decode(Envelope.self, from: postData)
        XCTAssertTrue(paused.result.paused)
        XCTAssertTrue(try store.autonomyPaused())
    }
}
