import XCTest
import ToolulaCore
@testable import ToolulaAI

final class WorkflowConfigurationTests: XCTestCase {
    func testStableJobAcrossReloadsButScheduleAndPermissionsInvalidate() throws {
        var job = Position(name: "Engineer", mission: "Review")
        let data = try JSONEncoder().encode(job)
        let expected = try TeamMember.job(job).configuration()
        for _ in 0..<20 {
            let reloaded = try JSONDecoder().decode(Position.self, from: data)
            XCTAssertEqual(try TeamMember.job(reloaded).configuration(), expected)
        }
        job.weekdays.insert(7)
        XCTAssertNotEqual(try TeamMember.job(job).configuration(), expected)
        job.weekdays.remove(7)
        job.web.toggle()
        XCTAssertNotEqual(try TeamMember.job(job).configuration(), expected)
    }

    func testBotProgressDoesNotInvalidateButExpandedAccessDoes() throws {
        var bot = BotRecord(name: "Writer", role: "write", preamble: "test")
        let expected = try TeamMember.bot(bot).configuration()
        bot.lastRunAt = Date()
        bot.updatedAt = Date()
        bot.memoryJournal = "new history"
        XCTAssertEqual(try TeamMember.bot(bot).configuration(), expected)
        bot.autoApprove.toggle()
        XCTAssertNotEqual(try TeamMember.bot(bot).configuration(), expected)
    }
}
