import Foundation
import XCTest
@testable import ToolulaCore

private final class StubQuota: QuotaSource, @unchecked Sendable {
    var value: [QuotaReading] = []
    func readings() -> [QuotaReading] { value }
}

final class QuotaStewardTests: XCTestCase {
    private var layout: CorePathLayout!
    private var store: ToolulaDatabase!
    private var runtime: BotRuntime!
    private var worker: BotRecord!
    private let quota = StubQuota()

    override func setUpWithError() throws {
        layout = CorePathLayout(root: FileManager.default.temporaryDirectory.appendingPathComponent("orkyn-quota-\(UUID())"))
        store = try ToolulaDatabase(layout: layout)
        let project = try WorkspaceManager(store: store, layout: layout).addProject(path: layout.root.path, kind: .folder)
        worker = BotRecord(name: "Night Watch", role: "Test", preamble: "Test", projectId: project.id, runner: .codex,
                           workspaceMode: .mainCheckout)
        try store.upsertBot(worker)
        runtime = BotRuntime(store: store, layout: layout, paths: [layout.root.path, "/usr/bin", "/bin"],
                             chatPoster: nil, quota: quota)
        let codex = layout.root.appendingPathComponent("codex")
        try "#!/bin/sh\nprintf done\n".write(to: codex, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: codex.path)
    }

    override func tearDownWithError() throws {
        runtime = nil
        store = nil
        try FileManager.default.removeItem(at: layout.root)
    }

    private func reading(_ tool: String, _ window: String, _ used: Double, resetsIn: TimeInterval? = 3600,
                         recordedAgo: TimeInterval = 60) -> QuotaReading {
        let now = Date()
        return QuotaReading(key: "local|\(tool)|default|\(window)", label: "\(tool) \(window)", usedPercent: used,
                            windowMinutes: window == "weekly" ? 10080 : 300,
                            recordedAt: Int64((now.timeIntervalSince1970 - recordedAgo) * 1000),
                            resetsAt: resetsIn.map { Int64((now.timeIntervalSince1970 + $0) * 1000) })
    }

    private func hireOctopus(_ policy: QuotaPolicy? = nil) throws -> BotRecord {
        let octopus = BotRecord(name: "Quota Keeper", role: "", preamble: "", runner: .pelorusLocal, species: .octopus)
        try store.upsertBot(octopus)
        if let policy { try store.savePodSettings(policy, bot: octopus.id) }
        return octopus
    }

    func testPolicyIgnoresResetStaleAndUnknownWindows() {
        let policy = QuotaPolicy.standard
        let now = Date()
        XCTAssertEqual(policy.blocking(.codex, in: [reading("codex", "session", 90)], now: now)?.usedPercent, 90)
        XCTAssertNil(policy.blocking(.codex, in: [reading("codex", "session", 80)], now: now))
        XCTAssertNil(policy.blocking(.codex, in: [reading("codex", "session", 99, resetsIn: -5)], now: now))
        XCTAssertNil(policy.blocking(.codex, in: [reading("codex", "session", 99, resetsIn: nil, recordedAgo: 6 * 3600)], now: now))
        XCTAssertNotNil(policy.blocking(.codex, in: [reading("codex", "session", 99, resetsIn: nil)], now: now))
        XCTAssertNil(policy.blocking(.codex, in: [reading("codex", "weekly", 90)], now: now))
        XCTAssertNotNil(policy.blocking(.codex, in: [reading("codex", "weekly", 96)], now: now))
        XCTAssertNil(policy.blocking(.claudeCode, in: [reading("codex", "session", 99)], now: now))
        XCTAssertNil(policy.blocking(.aider, in: [reading("codex", "session", 99)], now: now))
        // Other accounts do not speak for the default one, and the newest reading of a window wins.
        var other = reading("codex", "session", 99)
        other.key = "local|codex|76d2f27b|session"
        XCTAssertNil(policy.blocking(.codex, in: [other], now: now))
        let old = reading("codex", "session", 99, recordedAgo: 600)
        XCTAssertNil(policy.blocking(.codex, in: [old, reading("codex", "session", 20)], now: now))
        XCTAssertEqual(QuotaPolicy.current([old, other, reading("codex", "session", 20)], now: now).map(\.usedPercent), [20])
    }

    func testScheduledRunsWaitAndPeopleDoNot() throws {
        quota.value = [reading("codex", "session", 92)]
        // Without an octopus nothing waits.
        let first = try runtime.enqueue(bot: worker.id, reason: "cron")
        XCTAssertEqual(try runtime.runNext()?.id, first.id)

        let octopus = try hireOctopus()
        let scheduled = try runtime.enqueue(bot: worker.id, reason: "cron")
        XCTAssertNil(try runtime.runNext())
        XCTAssertNil(try runtime.runNext())
        XCTAssertEqual(try store.quotaHolds().map(\.runId), [scheduled.id])
        XCTAssertEqual(try store.podLog(bot: octopus.id).count, 1, "One log line per held run, not per tick")
        XCTAssertTrue(try store.podLog(bot: octopus.id)[0].text.contains("92%"))

        // A manual request is never held, even while a scheduled one waits.
        let manual = try runtime.enqueue(bot: worker.id, reason: "manual")
        XCTAssertEqual(try runtime.runNext()?.id, manual.id)

        quota.value = [reading("codex", "session", 40)]
        XCTAssertEqual(try runtime.runNext()?.id, scheduled.id)
        XCTAssertEqual(try store.quotaHolds(), [])
        XCTAssertTrue(try store.podLog(bot: octopus.id)[0].text.hasPrefix("放行"))
    }

    func testLimitsAndDisablingTheOctopus() throws {
        quota.value = [reading("codex", "session", 70)]
        var octopus = try hireOctopus(QuotaPolicy(sessionLimit: 60, weeklyLimit: 95))
        XCTAssertEqual(try store.quotaSteward()?.policy.sessionLimit, 60)
        let run = try runtime.enqueue(bot: worker.id, reason: "interval")
        XCTAssertNil(try runtime.runNext())
        octopus.enabled = false
        try store.upsertBot(octopus)
        XCTAssertNil(try store.quotaSteward())
        XCTAssertEqual(try runtime.runNext()?.id, run.id)
        XCTAssertEqual(try store.quotaHolds(), [])
    }

    func testLogbookKeepsNewestLines() throws {
        let octopus = try hireOctopus()
        for i in 0..<205 { try store.appendPodLog(bot: octopus.id, "line \(i)\nsecond") }
        let log = try store.podLog(bot: octopus.id, limit: 500)
        XCTAssertEqual(log.count, 200)
        XCTAssertEqual(log.first?.text, "line 204 second")
        try store.deleteBot(id: octopus.id)
        XCTAssertEqual(try store.podLog(bot: octopus.id), [])
    }

    // MARK: Codex accounts

    func testExplicitProfileAndLegacySwitchCannotOverrideAHold() throws {
        let accounts = BotProfiles(layout: layout)
        XCTAssertThrowsError(try accounts.signIn("../bad", paths: [layout.root.path]))
        XCTAssertThrowsError(try accounts.select("missing"))
        let cli = layout.root.appendingPathComponent("codex")
        try """
        #!/bin/sh
        if [ "$1" = login ]; then exit 0; fi
        printf 'home=%s' "$CODEX_HOME"
        """.write(to: cli, atomically: false, encoding: .utf8)
        try accounts.signIn("studio", paths: [layout.root.path])
        try accounts.signIn("lab", paths: [layout.root.path])
        XCTAssertEqual(try accounts.active(), "default")
        try accounts.select("studio")
        let old = Data(#"{"sessionLimit":85,"weeklyLimit":95,"switchAccounts":true}"#.utf8)
        _ = try hireOctopus(JSONDecoder().decode(QuotaPolicy.self, from: old))
        quota.value = [reading("codex", "session", 99)]
        let queued = try runtime.enqueue(bot: worker.id, reason: "cron")
        XCTAssertNil(try runtime.runNext())
        XCTAssertEqual(try store.quotaHolds().map(\.runId), [queued.id])
        quota.value = []
        let done = try XCTUnwrap(runtime.runNext())
        XCTAssertEqual(done.id, queued.id)
        XCTAssertEqual(done.summary, "home=" + layout.root.appendingPathComponent("BotProfiles/studio").path)
        XCTAssertThrowsError(try accounts.signOut("studio", paths: [layout.root.path]))
        try accounts.select("default")
        try accounts.signOut("studio", paths: [layout.root.path])
        XCTAssertEqual(accounts.names(), ["lab"])
        XCTAssertNil(try accounts.home())
    }

    func testFailedLoginDoesNotRegister() throws {
        let accounts = BotProfiles(layout: layout)
        try "#!/bin/sh\nexit 1\n".write(to: layout.root.appendingPathComponent("codex"), atomically: false, encoding: .utf8)
        XCTAssertThrowsError(try accounts.signIn("studio", paths: [layout.root.path]))
        XCTAssertTrue(accounts.names().isEmpty)
    }

    func testWindowNamesFollowTheirLength() {
        XCTAssertEqual(LocalUsageScanner.windowName(300), "5h")
        XCTAssertEqual(LocalUsageScanner.windowName(10080), "Weekly")
        XCTAssertEqual(LocalUsageScanner.windowName(43200), "30d")
    }
}
