import XCTest
@testable import ToolulaCore

final class TeamWorkflowTests: XCTestCase {
    func step(approval: Bool = false, condition: String = "") -> TeamWorkflow.Step {
        .init(member: "task-1", name: "Test", task: "check", configuration: "fixed", approval: approval, condition: condition)
    }

    func testDurableClaimAndRecovery() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let layout = CorePathLayout(root: root)
        let store = try WorkflowStore(ToolulaDatabase(layout: layout))
        var run = try TeamWorkflow(goal: "goal", steps: [step(), step(approval: true, condition: "ok")])
        try store.save(&run)
        var stale = run
        try run.begin()
        try store.save(&run)
        try stale.begin()
        XCTAssertThrowsError(try store.save(&stale))
        let reopened = try WorkflowStore(ToolulaDatabase(layout: layout))
        var interrupted = try XCTUnwrap(reopened.list(activeOnly: true).first)
        XCTAssertEqual(interrupted.state, .sending)
        XCTAssertThrowsError(try interrupted.begin())
        try run.accepted("32")
        try store.save(&run)
        var restored = try XCTUnwrap(reopened.list().first)
        XCTAssertEqual(restored.current.receipt, "32")
        try restored.finish("OK")
        XCTAssertEqual(restored.state, .waiting)
        XCTAssertThrowsError(try restored.decide(restored.steps[0].id, allow: true))
        try restored.decide(restored.current.id, allow: true)
        XCTAssertThrowsError(try restored.decide(restored.current.id, allow: true))
        try restored.begin()
        try restored.accepted("33")
        try restored.finish("Done")
        try reopened.save(&restored)
        XCTAssertEqual(try store.list().first?.state, .completed)
        XCTAssertTrue(try store.list(activeOnly: true).isEmpty)
    }

    func testFailedConditionsAndRejectionBlockDispatch() throws {
        XCTAssertThrowsError(try TeamWorkflow(goal: "", steps: []))
        var run = try TeamWorkflow(goal: "goal", steps: [step(), step(condition: "accepted")])
        try run.begin()
        try run.accepted("1")
        try run.finish("needs changes")
        XCTAssertEqual(run.state, .unmatched)
        XCTAssertThrowsError(try run.begin())
        var rejected = try TeamWorkflow(goal: "goal", steps: [step(approval: true)])
        try rejected.decide(rejected.current.id, allow: false)
        XCTAssertEqual(rejected.state, .stopped)
        XCTAssertThrowsError(try rejected.begin())
    }
}
