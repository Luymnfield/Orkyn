import XCTest
import ToolulaCore
@testable import ToolulaAI

final class MemberTests: XCTestCase {
    let member = TeamMember.job(Position(name: "Market Lead", mission: "Plan releases"))

    func testNamesWithSpacesAndFilePrefixes() {
        XCTAssertTrue(member.matchesMention("@"))
        XCTAssertTrue(member.matchesMention("@lead"))
        XCTAssertFalse(member.matchesMention("mail@"))
        XCTAssertFalse(member.matchesMention("@Market Lead.swift"))
        XCTAssertEqual(member.body(in: "@Market Lead   Plan"), "Plan")
        XCTAssertNil(member.body(in: "@Market Lead.swift"))
        XCTAssertNil(member.body(in: "mail@Market Lead"))
        XCTAssertNil(member.body(in: "@Market Leader"))
    }

    func testDisabledBotNotAnAssignee() {
        var b = BotRecord(name: member.name, role: "write", preamble: "")
        b.enabled = false
        XCTAssertTrue(TeamMember.roster([], [b]).isEmpty)
        b.enabled = true
        XCTAssertNotEqual(TeamMember.roster([], [b]).first?.id, member.id)
    }

    func testSeparateMemberHistoriesAndContextWindow() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let history = MemberHistory(file: file)
        let other = TeamMember.job(Position(name: member.name, mission: "Other"))
        try history.update(other.id, adding: MemberTurn(question: "private", reply: "secret", model: "m"))
        for i in 0..<8 {
            try history.update(member.id, adding: MemberTurn(question: String(i), reply: "reply", model: "m"))
        }
        let turns = try XCTUnwrap(history.read()[member.id])
        let messages = MemberHistory.prompt(member, history: turns, question: "next")
        XCTAssertEqual(messages.count, 14)
        XCTAssertEqual(messages[1]["content"] as? String, "2")
        XCTAssertFalse(messages.description.contains("secret"))
        try history.update(member.id, adding: nil)
        XCTAssertEqual(try history.read().keys.sorted(), [other.id])
        try Data("broken".utf8).write(to: file)
        XCTAssertThrowsError(try history.update(other.id, adding: nil))
        XCTAssertEqual(try String(contentsOf: file), "broken")
    }

    func testWorkHandedOverInAConversation() throws {
        let short = try member.assignment("  Check the links ")
        XCTAssertEqual(short.goal, "Check the links")
        XCTAssertNil(short.current.brief)
        XCTAssertTrue(short.current.check.owner)

        let long = "Check every link\n" + String(repeating: "x", count: 2900)
        let run = try member.assignment(long, proposal: String(repeating: "y", count: 3000))
        let brief = try XCTUnwrap(run.current.brief)
        XCTAssertEqual(run.current.task, "Check every link")
        XCTAssertTrue(brief.contains(long))
        XCTAssertTrue(brief.hasSuffix("…"))
        XCTAssertLessThanOrEqual(brief.count, TeamWorkflow.Step.briefLimit)
        XCTAssertTrue(run.current.detail.hasPrefix(brief))
        XCTAssertEqual(try JSONDecoder().decode(TeamWorkflow.self, from: JSONEncoder().encode(run)), run)
        XCTAssertEqual(TeamStep(run.current).brief, brief)
        XCTAssertThrowsError(try member.assignment(String(repeating: "x", count: 3001)))
        XCTAssertThrowsError(try member.assignment(" "))
    }

    func testOnlyAcceptedResultsReachTheConversation() throws {
        var run = try member.assignment("Check the links")
        let turn = MemberTurn(question: run.goal, reply: "", model: "", workflow: run.id)
        try run.begin(); try run.accepted("1"); try run.finish("All fine")
        XCTAssertFalse(turn.answered([run]).reply.contains("All fine"))
        try run.accept(run.current.id)
        XCTAssertTrue(turn.answered([run]).reply.contains("All fine"))
        XCTAssertFalse(turn.answered([]).reply.isEmpty)
    }

    func testConversationsFromEarlierVersions() throws {
        let old = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","question":"q","reply":"r","model":"m","date":0}"#
        XCTAssertNil(try JSONDecoder().decode(MemberTurn.self, from: Data(old.utf8)).workflow)
    }

    func testWhatWaitsForTheOwnerComesFirst() throws {
        let running = try member.assignment("one")
        var waiting = try member.assignment("two")
        try waiting.begin(); try waiting.accepted("1"); try waiting.finish("done")
        XCTAssertEqual(WorkflowList.ordered([running, waiting]).map(\.goal), ["two", "one"])
    }

    func testHandedOverWorkIsNoEmptyResult() throws {
        let layout = CorePathLayout(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: layout.root) }
        let db = try ToolulaDatabase(layout: layout), bot = BotRecord(name: "Scout", role: "", preamble: "x")
        try db.upsertBot(bot)
        let history = MemberHistory(file: layout.root.appendingPathComponent("chats.json"))
        let id = TeamMember.bot(bot).id
        try history.update(id, adding: MemberTurn(question: "q", reply: "answer", model: "m"))
        try history.update(id, adding: MemberTurn(question: "work", reply: "", model: "", workflow: UUID()))
        XCTAssertEqual(try TeamArtifact.collect(db, history: history).map(\.text), ["answer"])
        XCTAssertFalse(TeamMember.bot(bot).waitsForShift)
        XCTAssertTrue(member.waitsForShift)
    }
}
