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
}
