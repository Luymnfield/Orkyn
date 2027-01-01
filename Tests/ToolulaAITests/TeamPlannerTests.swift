import XCTest
import ToolulaCore
@testable import ToolulaAI

final class TeamPlannerTests: XCTestCase {
    let member = TeamMember.job(Position(name: "Lead", mission: "Plan releases"))

    func testProposalUntrustedModelOutput() throws {
        let row = #"{"member":"\#(member.id)","task":"Check"}"#
        XCTAssertEqual(try TeamProposal.parse("[\(row)]", roster: [member]).first?.task, "Check")
        for value in ["[]", "[\(row),\(row)]", "[\(row)] garbage", row, #"[{"member":"unknown","task":"Run"}]"#] {
            XCTAssertThrowsError(try TeamProposal.parse(value, roster: [member]))
        }
        XCTAssertFalse(TeamProposal.valid([TeamStep(member: member.id, task: String(repeating: "a", count: 201))], roster: [member]))
    }

    func testRetrySkipsAcceptedSteps() {
        var steps = ["alpha","beta"].map { TeamStep(member: member.id, task: $0) }
        var sent: [String] = []
        TeamProposal.dispatch(&steps) { step in
            sent.append(step.task)
            guard step.task == "alpha" else { throw FleetPlanError.malformed }
            return "1"
        }
        XCTAssertNotNil(steps[1].error)
        TeamProposal.dispatch(&steps) { sent.append($0.task); return "2" }
        XCTAssertEqual(sent, ["alpha","beta","beta"])
        XCTAssertEqual(steps.compactMap(\.receipt), ["1","2"])
        XCTAssertNil(steps[1].error)
    }
}
