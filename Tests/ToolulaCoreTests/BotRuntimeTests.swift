import Foundation
import XCTest
@testable import ToolulaCore

final class BotRuntimeTests: XCTestCase {
    private var layout: CorePathLayout!
    private var store: ToolulaDatabase!
    private var runtime: BotRuntime!
    private var bot: BotRecord!

    override func setUpWithError() throws {
        layout = CorePathLayout(root: FileManager.default.temporaryDirectory.appendingPathComponent("pelorus-runtime-\(UUID())"))
        store = try ToolulaDatabase(layout: layout)
        let project = try WorkspaceManager(store: store, layout: layout).addProject(path: layout.root.path, kind: .folder)
        bot = BotRecord(name: "Check", role: "Test", preamble: "Verify", projectId: project.id,
                        runner: .codex, workspaceMode: .mainCheckout)
        try store.upsertBot(bot)
        runtime = BotRuntime(store: store, layout: layout, paths: [layout.root.path, "/usr/bin", "/bin"])
        try installFixture("printf '%s' \"$2\"")
    }

    override func tearDownWithError() throws {
        runtime = nil
        store = nil
        try FileManager.default.removeItem(at: layout.root)
    }

    private func installFixture(_ script: String) throws {
        let path = layout.root.appendingPathComponent("codex")
        try ("#!/bin/sh\nset -eu\n[ \"$1\" = exec ]\n" + script + "\n").write(to: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path)
    }

    func testRejectOnlyUnclaimedBotRequests() throws {
        let rejected = BotRunRecord(botId: bot.id, triggerReason: "webhook", summary: "decline")
        try store.upsertBotRun(rejected)
        let approved = try runtime.enqueue(bot: bot.id, prompt: "accept")
        XCTAssertThrowsError(try runtime.reject(approved.id))
        try runtime.reject(rejected.id)
        XCTAssertThrowsError(try runtime.reject(rejected.id))
        XCTAssertThrowsError(try runtime.approve(rejected.id))
        XCTAssertFalse(try store.claimQueuedBotRun(rejected))
        let record = try XCTUnwrap(store.botRun(id: rejected.id))
        XCTAssertEqual(record.status, .cancelled)
        XCTAssertNotNil(record.finishedAt)
        XCTAssertEqual(try runtime.runNext()?.id, approved.id)
        XCTAssertNil(try runtime.runNext())
    }

    func testUntrustedTriggerNeedsApprovalEvenIfReasonLooksScheduled() throws {
        let run = BotRunRecord(botId: bot.id, triggerReason: "cron", summary: "literal $(touch injected)")
        try store.upsertBotRun(run)
        XCTAssertNil(try runtime.runNext())
        try runtime.approve(run.id)
        XCTAssertThrowsError(try runtime.approve(run.id))
        XCTAssertFalse(try store.claimQueuedBotRun(run))
        let done = try XCTUnwrap(runtime.runNext())
        XCTAssertEqual(done.id, run.id)
        XCTAssertEqual(done.status, .completed)
        XCTAssertTrue(done.summary.contains(run.summary))
        XCTAssertFalse(FileManager.default.fileExists(atPath: layout.root.appendingPathComponent("injected").path))
        XCTAssertNil(try runtime.runNext())
        XCTAssertEqual(try store.listMailboxMessages(runId: run.id).map(\.kind), [.result])
        XCTAssertTrue(try XCTUnwrap(store.getBot(selector: bot.id)).memoryJournal.contains(run.id))
    }

    func testManualAssignmentRechecksBotBeforeQueueing() throws {
        let expected = try XCTUnwrap(store.getBot(selector: bot.id))
        var changed = expected
        changed.autoApprove.toggle()
        try store.upsertBot(changed)
        XCTAssertThrowsError(try runtime.enqueue(assignmentFor: expected, prompt: "Do not send"))
        changed = expected
        changed.enabled = false
        try store.upsertBot(changed)
        XCTAssertThrowsError(try runtime.enqueue(assignmentFor: expected, prompt: "Do not send"))
        XCTAssertFalse(try runtime.hasQueuedWork())
        try store.upsertBot(expected)
        let run = try runtime.enqueue(assignmentFor: expected, prompt: "Check the latest release")
        let done = try XCTUnwrap(runtime.runNext())
        XCTAssertEqual(done.id, run.id)
        XCTAssertTrue(done.summary.contains("Check the latest release"))
    }

    func testABotChangesFilesOnlyWhenTheOwnerAllowsIt() throws {
        let claude = layout.root.appendingPathComponent("claude")
        try "#!/bin/sh\necho \"$@\"\n".write(to: claude, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: claude.path)
        bot.runner = .claudeCode
        bot.autoApprove = true
        for allowed in [nil, true] as [Bool?] {
            bot.editsFiles = allowed
            try store.upsertBot(bot)
            XCTAssertEqual(try store.getBot(selector: bot.id)?.editsFiles, allowed)
            _ = try runtime.enqueue(assignmentFor: bot, prompt: "go")
            XCTAssertEqual(try XCTUnwrap(runtime.runNext()).summary.contains("acceptEdits"), allowed == true)
        }
        var old = bot!
        old.editsFiles = nil
        XCTAssertThrowsError(try runtime.enqueue(assignmentFor: old, prompt: "go"), "changed since it was confirmed")
    }

    func testCancelAndRetryPreserveInput() throws {
        let run = try runtime.enqueue(bot: bot.id, prompt: "original request")
        try runtime.cancel(run.id)
        XCTAssertNil(try runtime.runNext())
        XCTAssertEqual(try store.botRun(id: run.id)?.status, .cancelled)
        let second = try runtime.retry(run.id)
        XCTAssertNotEqual(second.id, run.id)
        try installFixture("echo offline; exit 9")
        let failed = try XCTUnwrap(runtime.runNext())
        XCTAssertEqual(failed.status, .failed)
        XCTAssertEqual(try store.listMailboxMessages(unresolvedOnly: true).first?.runId, second.id)
        try installFixture("echo \"$2\"")
        _ = try runtime.retry(second.id)
        let done = try XCTUnwrap(runtime.runNext())
        XCTAssertTrue(done.summary.contains("original request"))
        XCTAssertThrowsError(try runtime.retry(done.id))
    }

    func testWatcherAndAppDoNotDuplicateScheduledRun() throws {
        bot.scheduleKind = .interval
        bot.intervalMinutes = 1
        bot.autoApprove = true
        try store.upsertBot(bot)
        let second = BotRuntime(store: try ToolulaDatabase(layout: layout), layout: layout)
        let now = bot.createdAt.addingTimeInterval(61)
        XCTAssertEqual(try runtime.scheduleDue(now: now).count, 1)
        XCTAssertTrue(try second.scheduleDue(now: now).isEmpty)
        XCTAssertTrue(try second.scheduleDue(now: now.addingTimeInterval(61)).isEmpty)
        XCTAssertEqual(try runtime.runNext()?.status, .completed)
        XCTAssertEqual(try second.scheduleDue(now: now.addingTimeInterval(61)).count, 1)
    }

    func testRestsAfterThreeScheduledFailuresInARow() throws {
        try installFixture("echo broken; exit 3")
        bot.scheduleKind = .interval
        bot.intervalMinutes = 1
        bot.autoApprove = true
        try store.upsertBot(bot)
        var now = bot.createdAt
        func round() throws -> BotRunStatus? {
            now += 61
            guard try runtime.scheduleDue(now: now).count == 1 else { return nil }
            return try runtime.runNext()?.status
        }
        func enabled() throws -> Bool { try XCTUnwrap(store.getBot(selector: bot.id)).enabled }
        XCTAssertEqual(try round(), .failed)
        XCTAssertEqual(try round(), .failed)
        // Work the owner asks for says nothing about the schedule when it fails, and ends the row when it succeeds.
        _ = try runtime.enqueue(bot: bot.id, prompt: "by hand")
        XCTAssertEqual(try runtime.runNext()?.status, .failed)
        XCTAssertEqual(try store.scheduledFailures(bot: bot.id), 2)
        XCTAssertTrue(try enabled())
        try installFixture("echo fine")
        XCTAssertEqual(try round(), .completed)
        XCTAssertEqual(try store.scheduledFailures(bot: bot.id), 0)

        try installFixture("echo broken; exit 3")
        for n in 1...3 {
            XCTAssertTrue(try enabled(), "before failure \(n)")
            XCTAssertEqual(try round(), .failed)
        }
        XCTAssertFalse(try enabled())
        XCTAssertNil(try round())
        let open = try store.listMailboxMessages().filter { !$0.resolved && $0.title.contains("3") }
        XCTAssertEqual(open.count, 1)
        XCTAssertEqual(open.first?.kind, .needsYou)

        // Resumed by the owner: three new tries, not one.
        var resumed = try XCTUnwrap(store.getBot(selector: bot.id))
        resumed.enabled = true
        try store.upsertBot(resumed)
        XCTAssertEqual(try round(), .failed)
        XCTAssertEqual(try round(), .failed)
        XCTAssertTrue(try enabled())
        XCTAssertEqual(try round(), .failed)
        XCTAssertFalse(try enabled())
    }

    func testFailuresByHandNeverPause() throws {
        try installFixture("exit 3")
        for _ in 0..<4 {
            _ = try runtime.enqueue(bot: bot.id, prompt: "try")
            XCTAssertEqual(try runtime.runNext()?.status, .failed)
        }
        XCTAssertEqual(try store.getBot(selector: bot.id)?.enabled, true)
    }

    func testScheduledRunWaitsForItsOwner() throws {
        bot.scheduleKind = .interval
        bot.intervalMinutes = 1
        try store.upsertBot(bot)
        XCTAssertFalse(bot.autoApprove)
        let now = bot.createdAt.addingTimeInterval(61)
        let run = try XCTUnwrap(runtime.scheduleDue(now: now).first)
        XCTAssertFalse(try runtime.hasQueuedWork())
        XCTAssertNil(try runtime.runNext())
        XCTAssertEqual(try store.botRun(id: run.id)?.status, .queued)
        // The next time comes and the question is still open: no second one.
        XCTAssertTrue(try runtime.scheduleDue(now: now.addingTimeInterval(61)).isEmpty)
        XCTAssertEqual(try store.listBotRuns(botId: bot.id).count, 1)
        try runtime.approve(run.id)
        XCTAssertEqual(try runtime.runNext()?.status, .completed)
        // The time that passed meanwhile does not come back at once.
        XCTAssertTrue(try runtime.scheduleDue(now: now.addingTimeInterval(62)).isEmpty)
        let second = try XCTUnwrap(runtime.scheduleDue(now: now.addingTimeInterval(122)).first)
        try runtime.reject(second.id)
        XCTAssertNil(try runtime.runNext())
        XCTAssertEqual(try runtime.scheduleDue(now: now.addingTimeInterval(183)).count, 1)
    }

    func testWeeklyTime() {
        XCTAssertEqual(WeeklyTime(cron: "0 9 * * 1-5"), WeeklyTime(days: [2, 3, 4, 5, 6], minute: 540))
        XCTAssertEqual(WeeklyTime(cron: "30 2 * * *")?.days.count, 7)
        XCTAssertEqual(WeeklyTime(cron: "5 18 * * 0,3"), WeeklyTime(cron: "5 18 * * 7,3"))
        for cron in ["0 9 * * 1-5", "30 2 * * *", "5 18 * * 0,3"] { XCTAssertEqual(WeeklyTime(cron: cron)?.cron, cron) }
        for cron in ["*/15 * * * *", "0 9,18 * * *", "0 9 1 * *", "0 9 * 2 *", "0 24 * * *", "0 9 * *", ""] { XCTAssertNil(WeeklyTime(cron: cron), cron) }
    }

    func testChangedTargetAndMissingBinaryFailWithoutLaunching() throws {
        let id = try runtime.enqueue(bot: bot.id).id
        bot.workspaceMode = .isolatedChildWorktree
        try store.upsertBot(bot)
        XCTAssertNil(try runtime.runNext())
        XCTAssertEqual(try store.botRun(id: id)?.status, .failed)
        XCTAssertThrowsError(try runtime.retry(id))
        _ = try runtime.enqueue(bot: bot.id)
        let missing = BotRuntime(store: store, layout: layout, paths: [])
        XCTAssertEqual(try missing.runNext()?.status, .failed)
        XCTAssertEqual(try store.listWorktrees().count, 1)
    }

    func testDeadOwnerDoesNotReplayWork() throws {
        let run = try runtime.enqueue(bot: bot.id)
        try store.db.run("UPDATE bot_runs SET status='running' WHERE id=?", [.text(run.id)])
        try store.db.run("UPDATE runtime_jobs SET owner_pid=2147483647 WHERE run_id=?", [.text(run.id)])
        XCTAssertNil(try runtime.runNext())
        XCTAssertEqual(try store.botRun(id: run.id)?.status, .failed)
        XCTAssertEqual(try store.listMailboxMessages(unresolvedOnly: true).count, 1)
        XCTAssertFalse(try runtime.hasPendingWork())
    }

    func testConcurrentClaimAndCancellation() async throws {
        try installFixture("echo started; sleep 15")
        let first = try runtime.enqueue(bot: bot.id)
        let second = try runtime.enqueue(bot: bot.id)
        let worker = try XCTUnwrap(runtime)
        let task = Task.detached { try worker.runNext() }
        defer { try? worker.cancel(first.id) }
        for _ in 0..<150 {
            if try store.botRun(id: first.id)?.summary == "started" { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(try store.botRun(id: first.id)?.summary, "started")
        let other = BotRuntime(store: try ToolulaDatabase(layout: layout), layout: layout)
        XCTAssertNil(try other.runNext())
        XCTAssertEqual(try store.botRun(id: second.id)?.status, .queued)
        try other.cancel(first.id)
        let done = try await task.value
        XCTAssertEqual(done?.status, .cancelled)
    }
}

extension BotRuntimeTests {
    func testNativeOwnerBlocksBotUsingAnAliasOfTheSameCheckout() throws {
        let alias = layout.root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: layout.root)
        defer { try? FileManager.default.removeItem(at: alias) }
        let other = try ToolulaDatabase(layout: layout)
        let project = try WorkspaceManager(store: other, layout: layout).addProject(path: alias.path, kind: .folder)
        let wt = try XCTUnwrap(other.listWorktrees(projectId: project.id).first)
        let session = AgentSession(worktreeId: wt.id, provider: .claude)
        let agents = AgentRuntime(store: other)
        _ = try agents.submit(session, prompt: "active", launch: {})
        try other.db.run("UPDATE agent_turns SET owner_pid=?", [.int(Int64(getpid()))])
        let waiting = try runtime.enqueue(bot: bot.id)
        XCTAssertNil(try runtime.runNext())
        XCTAssertEqual(try store.botRun(id: waiting.id)?.status, .queued)
        try other.db.exec("UPDATE agent_turns SET owner_pid=2147483647")
        XCTAssertEqual(try runtime.runNext()?.id, waiting.id)
        XCTAssertEqual(try store.botRun(id: waiting.id)?.status, .completed)
        XCTAssertEqual(try other.agentSession(id: session.id, worktreeId: wt.id)?.entries.last?.kind, .interrupted)
    }
}

extension BotRuntimeTests {
    private func teammate(_ name: String) throws -> BotRecord {
        let target = BotRecord(name: name, role: "Reviewer", preamble: "Own policy", projectId: bot.projectId,
                               runner: .codex, workspaceMode: .mainCheckout, autoApprove: true)
        try store.upsertBot(target)
        try store.setTeammate(source: bot.id, target: target.id, allowed: true)
        return target
    }

    private func proposal(_ target: BotRecord, _ task: String = "Inspect import") -> String {
        "ORKYN_DELEGATE {\"bot\":\"\(target.id)\",\"task\":\"\(task)\"}"
    }

    private func propose(_ lines: [String]) throws -> String {
        try installFixture("printf '%s\\n' '" + lines.joined(separator: "\n") + "'")
        let root = try runtime.enqueue(bot: bot.id, prompt: "private instructions")
        XCTAssertEqual(try runtime.runNext()?.status, .completed)
        return root.id
    }

    func testDelegationApprovalRestartAndResult() throws {
        let a = try teammate("Review")
        let b = try teammate("Docs")
        try store.setTeammate(source: a.id, target: bot.id, allowed: true)
        XCTAssertTrue(try store.delegationInstructions(for: bot).contains(a.id))
        let parent = try propose(["Two tasks", proposal(a), proposal(a), proposal(b), proposal(bot), "ORKYN_DELEGATE nonsense"])
        let report = try store.delegationReport(parent: parent)
        XCTAssertEqual(report.total, 2)
        XCTAssertEqual(report.parent.summary, "Two tasks")
        XCTAssertThrowsError(try store.deleteBot(id: bot.id))
        XCTAssertThrowsError(try store.deleteBot(id: a.id))
        XCTAssertFalse(report.readyForReview)
        XCTAssertTrue(report.assignments.allSatisfy(\.awaitingApproval))
        let request = try XCTUnwrap(report.assignments.first { $0.run.botId == a.id })
        XCTAssertFalse(try store.claimQueuedBotRun(request.run))
        XCTAssertNil(try runtime.runNext())
        let rejected = try XCTUnwrap(report.assignments.first { $0.run.botId == b.id })
        try runtime.reject(rejected.id)
        XCTAssertThrowsError(try runtime.approve(rejected.id))
        try installFixture("printf '%s\\n' \"$2\" '" + proposal(bot) + "'")
        try runtime.approve(request.id)
        XCTAssertThrowsError(try runtime.approve(request.id))
        let reopened = try ToolulaDatabase(layout: layout)
        let restarted = BotRuntime(store: reopened, layout: layout, paths: [layout.root.path])
        let done = try XCTUnwrap(restarted.runNext())
        XCTAssertTrue(done.summary.contains("Own policy"))
        XCTAssertTrue(done.summary.contains("Inspect import"))
        XCTAssertFalse(done.summary.contains("private instructions"))
        XCTAssertFalse(done.summary.contains("Available teammates"))
        XCTAssertNil(try restarted.runNext())
        XCTAssertEqual(try reopened.delegations(parent: done.id).count, 0)
        let final = try reopened.delegationReport(parent: parent)
        XCTAssertTrue(final.readyForReview)
        XCTAssertEqual(final.completed, 1)
        let replies = try reopened.listMailboxMessages(runId: parent).filter { $0.toName == bot.name }
        XCTAssertEqual(replies.count, 2)
        XCTAssertTrue(replies.contains { $0.body == done.summary })
    }

    func testDelegationLimitsRevocationAndRebinding() throws {
        let targets = try (1...6).map { try teammate("Tester \($0)") }
        XCTAssertThrowsError(try store.setTeammate(source: bot.id, target: bot.id, allowed: true))
        var other = targets[5]
        other.projectId = nil
        try store.upsertBot(other)
        XCTAssertThrowsError(try store.setTeammate(source: bot.id, target: other.id, allowed: true))
        let parent = try propose([proposal(other), proposal(targets[0], String(repeating: "x", count: 1600))]
                                 + targets.map { proposal($0) })
        let rows = try store.delegations(parent: parent)
        XCTAssertEqual(rows.count, 4)
        XCTAssertTrue(rows.allSatisfy { $0.task == "Inspect import" && $0.run.botId != other.id })
        let first = try XCTUnwrap(rows.first)
        try store.setTeammate(source: bot.id, target: first.run.botId, allowed: false)
        XCTAssertThrowsError(try runtime.approve(first.id))
        let last = try XCTUnwrap(rows.last)
        try runtime.approve(last.id)
        bot.worktreeId = "elsewhere"
        try store.upsertBot(bot)
        XCTAssertTrue(try store.teamIDs(source: bot.id).isEmpty)
        XCTAssertNil(try runtime.runNext())
        XCTAssertEqual(try store.botRun(id: last.id)?.status, .failed)
        XCTAssertThrowsError(try runtime.retry(last.id))
    }

    func testDelegationRetryCountsLatestAttemptOnly() throws {
        let a = try teammate("Review")
        let parent = try propose([proposal(a)])
        let first = try XCTUnwrap(store.delegations(parent: parent).first)
        try runtime.approve(first.id)
        try runtime.cancel(first.id)
        let retry = try runtime.retry(first.id)
        XCTAssertThrowsError(try runtime.retry(first.id))
        XCTAssertFalse(try store.delegationReport(parent: parent).readyForReview)
        try installFixture("echo Passed")
        XCTAssertEqual(try runtime.runNext()?.id, retry.id)
        let report = try store.delegationReport(parent: parent)
        XCTAssertEqual(report.total, 1)
        XCTAssertEqual(report.completed, 1)
        XCTAssertEqual(report.assignments.first?.previous, first.id)
        XCTAssertEqual(report.assignments.first?.run.summary, "Passed")
        XCTAssertTrue(report.readyForReview)
    }
}
