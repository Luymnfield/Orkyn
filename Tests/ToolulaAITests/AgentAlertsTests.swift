import XCTest
@testable import ToolulaAI
@testable import ToolulaCore

@MainActor
final class AgentAlertsTests: XCTestCase {
    func testOnlyRealEndingsAreAnnounced() {
        func outcome(_ kind: AgentEntry.Kind, before: AgentRuntime.Active.State = .running, detail: String = "", delegated: Bool = false) -> AgentAlerts.Outcome? {
            AgentAlerts.outcome(before: before, last: AgentEntry(kind, "text", detail: detail), answer: "answer", delegated: delegated)
        }
        XCTAssertEqual(outcome(.assistant), .done("answer"))
        XCTAssertEqual(outcome(.failure), .failed("text"))
        XCTAssertNotNil(outcome(.interrupted), "Its process died")
        XCTAssertNil(outcome(.interrupted, before: .stopping), "The user stopped it")
        XCTAssertNil(outcome(.interrupted, before: .queued))
        XCTAssertNil(outcome(.interrupted, before: .awaitingApproval, detail: "declined"))
        XCTAssertNil(outcome(.assistant, delegated: true), "Its workers go on")
        XCTAssertEqual(AgentAlerts.plain("## Done\n\n- **Fixed** `a.swift`"), "Done Fixed a.swift")
    }

    func testOwnWordsReplaceASingleChoiceAndJoinAMultipleOne() {
        let options = [AgentQuestion.Option(label: "S", detail: ""), .init(label: "M", detail: "")]
        let one = AgentQuestion(question: "q", header: "", options: options, multiple: false)
        let many = AgentQuestion(question: "q", header: "", options: options, multiple: true)
        XCTAssertEqual(AgentAnswerCard.answer(one, picked: ["M"], words: " "), "M")
        XCTAssertEqual(AgentAnswerCard.answer(one, picked: [], words: "XL"), "XL")
        XCTAssertEqual(AgentAnswerCard.answer(many, picked: ["M", "S"], words: "XL"), "S, M, XL")
        XCTAssertEqual(AgentAnswerCard.answer(many, picked: [], words: ""), "")
    }
}
