import Foundation
import XCTest
@testable import ToolulaCore

final class BotMemoryTests: XCTestCase {
    let layout = CorePathLayout(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    var db: ToolulaDatabase!
    var bot: BotRecord!
    var memory: BotMemory { BotMemory(bot: bot, layout: layout) }
    var runtime: BotRuntime { BotRuntime(store: db, layout: layout, paths: [layout.root.path]) }

    override func setUpWithError() throws {
        db = try ToolulaDatabase(layout: layout)
        let project = try WorkspaceManager(store: db, layout: layout).addProject(path: layout.root.path, kind: .folder)
        bot = BotRecord(name: "Scout", role: "Reviewer", preamble: "Keep existing rules", projectId: project.id,
                        runner: .codex, workspaceMode: .mainCheckout, memoryJournal: "Prior run")
        try db.upsertBot(bot)
        let exe = layout.root.appendingPathComponent("codex")
        try Data("#!/bin/sh\nprintf '%s' \"$2\"\n".utf8).write(to: exe)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: exe.path)
    }

    override func tearDownWithError() throws {
        db = nil
        try FileManager.default.removeItem(at: layout.root)
    }

    func testRestartAndRetryFreezeAuthorizedMemory() throws {
        XCTAssertTrue(try memory.context().isEmpty)
        try memory.save(.soul, text: "Check photo imports", replacing: memory.read(.soul))
        let first = try memory.save(.memory, text: "Old decision", replacing: memory.read(.memory))
        let original = try runtime.enqueue(bot: bot.id, prompt: "Check now")
        try runtime.cancel(original.id)
        try memory.save(.memory, text: "New decision", replacing: first)
        let reopened = try ToolulaDatabase(layout: layout)
        let worker = BotRuntime(store: reopened, layout: layout, paths: [layout.root.path])
        _ = try worker.retry(original.id)
        let done = try XCTUnwrap(worker.runNext())
        for part in ["Keep existing rules", "Check photo imports", "Old decision", "Prior run", "Check now"] {
            XCTAssertTrue(done.summary.contains(part), part)
        }
        XCTAssertFalse(done.summary.contains("New decision"))
        _ = try worker.enqueue(bot: bot.id)
        XCTAssertTrue(try XCTUnwrap(worker.runNext()).summary.contains("New decision"))
        XCTAssertEqual(try memory.read(.memory).text, "New decision")
    }

    func testBoundWorkspaceIsolationAndJournalRestoration() throws {
        try memory.save(.memory, text: "Scope A", replacing: memory.read(.memory))
        let first = memory.directory
        let request = try runtime.enqueue(bot: bot.id)
        try runtime.cancel(request.id)
        let queued = BotRunRecord(botId: bot.id, triggerReason: "external", summary: "review")
        try db.upsertBotRun(queued)
        let old = try XCTUnwrap(bot)
        bot.worktreeId = "different"
        try db.upsertBot(bot)
        XCTAssertTrue(try XCTUnwrap(db.getBot(selector: bot.id)).memoryJournal.isEmpty)
        XCTAssertNotEqual(memory.directory, first)
        XCTAssertTrue(try memory.context().isEmpty)
        XCTAssertThrowsError(try runtime.retry(request.id))
        XCTAssertThrowsError(try runtime.approve(queued.id))
        try memory.save(.memory, text: "Scope B", replacing: memory.read(.memory))
        bot = old
        bot.name = "Renamed"
        try db.upsertBot(bot)
        XCTAssertEqual(try db.getBot(selector: bot.id)?.memoryJournal, "Prior run")
        XCTAssertEqual(try memory.read(.memory).text, "Scope A")
        bot.projectId = "another-project"
        XCTAssertTrue(try memory.context().isEmpty)
        bot = old
        bot.id = "../imported/Bot"
        XCTAssertTrue(try memory.context().isEmpty)
        XCTAssertTrue(memory.directory.path.hasPrefix(layout.data.path + "/Bots/"))
    }

    func testStaleEditsLimitsAndLinks() throws {
        let base = try memory.read(.soul)
        let current = try memory.save(.soul, text: "尊重草稿", replacing: base)
        XCTAssertThrowsError(try memory.save(.soul, text: "stale", replacing: base))
        XCTAssertThrowsError(try memory.save(.memory, text: "cross file", replacing: current))
        XCTAssertThrowsError(try memory.save(.soul, text: String(repeating: "图", count: 6000), replacing: current))
        XCTAssertThrowsError(try memory.save(.soul, text: "nul\0", replacing: current))
        XCTAssertEqual(try memory.read(.soul).text, "尊重草稿")
        let path = memory.directory.appendingPathComponent("MEMORY.md")
        let outside = layout.root.appendingPathComponent("outside.txt")
        try Data("outside".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: path, withDestinationURL: outside)
        XCTAssertThrowsError(try memory.context())
        XCTAssertThrowsError(try runtime.enqueue(bot: bot.id))
        XCTAssertTrue(try db.listBotRuns().isEmpty)
        try FileManager.default.removeItem(at: path)
        try FileManager.default.linkItem(at: outside, to: path)
        XCTAssertThrowsError(try memory.read(.memory))
        XCTAssertEqual(try String(contentsOf: outside), "outside")
    }

    func testMalformedMemoryDoesNotBlockOtherSchedules() throws {
        bot.scheduleKind = .interval
        bot.autoApprove = true
        bot.nextRunAt = .distantPast
        try db.upsertBot(bot)
        var good = try XCTUnwrap(bot)
        good.id = "second"
        try db.upsertBot(good)
        _ = try memory.context()
        try Data([0xff]).write(to: memory.directory.appendingPathComponent("SOUL.md"))
        let runs = try runtime.scheduleDue()
        XCTAssertEqual(runs.map(\.botId), [good.id])
        XCTAssertEqual(try db.listBotRuns(botId: bot.id).first?.status, .failed)
        XCTAssertEqual(try db.listMailboxMessages(unresolvedOnly: true).count, 1)
        XCTAssertTrue(try runtime.scheduleDue().isEmpty)
    }

    func testConfigurationChangePreservesOtherProcessJournal() throws {
        let run = try runtime.enqueue(bot: bot.id, prompt: "Background result")
        _ = try runtime.runNext()
        bot.name = "Changed in app"
        try db.upsertBot(bot)
        let updated = try XCTUnwrap(db.getBot(selector: bot.id))
        XCTAssertTrue(updated.memoryJournal.contains(run.id))
        XCTAssertEqual(updated.name, bot.name)
    }

    func testMigrationRetainsPendingRequest() throws {
        let request = BotRunRecord(botId: bot.id, triggerReason: "external", summary: "old request")
        try db.upsertBotRun(request)
        try db.db.exec("DROP TRIGGER track_bot_memory; DROP TRIGGER switch_bot_journal; DROP TABLE bot_memory_runs; DROP TABLE bot_journals")
        try db.db.setUserVersion(17)
        db = try ToolulaDatabase(layout: layout)
        XCTAssertEqual(try db.db.userVersion, 40)
        try runtime.approve(request.id)
        XCTAssertEqual(try runtime.runNext()?.id, request.id)
    }

    func testRememberAddsOneLineAndNeverCuts() throws {
        try memory.save(.memory, text: "# Rules", replacing: memory.read(.memory))
        try memory.remember("Short titles,\nno emoji")
        try memory.remember("Short titles, no emoji")
        XCTAssertEqual(try memory.read(.memory).text, "# Rules\n- Short titles, no emoji\n")
        let full = String(repeating: "x", count: BotMemory.limit - 2)
        try memory.save(.memory, text: full, replacing: memory.read(.memory))
        XCTAssertThrowsError(try memory.remember("One more"))
        XCTAssertEqual(try memory.read(.memory).text, full)
    }
}
