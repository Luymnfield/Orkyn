import XCTest
@testable import ToolulaAI
@testable import ToolulaCore

final class WorkflowTemplateTests: XCTestCase {
    private var layout: CorePathLayout!
    private var store: ToolulaDatabase!
    private var job: Position!
    private let calendar = Calendar.current
    /// A Monday at noon.
    private lazy var noon = calendar.date(from: DateComponents(year: 2027, month: 1, day: 4, hour: 12))!

    override func setUpWithError() throws {
        layout = CorePathLayout(root: FileManager.default.temporaryDirectory.appendingPathComponent("orkyn-templates-\(UUID())"))
        store = try ToolulaDatabase(layout: layout)
        job = try Positions(store: store).save(Position(name: "Writer", mission: "Write"))
    }

    override func tearDownWithError() throws { store = nil; try FileManager.default.removeItem(at: layout.root) }

    private func template(days: Set<Int> = [2], minute: Int = 540) -> WorkflowTemplate {
        let first = TeamStep(member: "task-" + job.id, task: "a")
        let second = TeamStep(member: "task-" + job.id, task: "b", criteria: "short", checker: TeamStep.owner, handoff: true, after: [first.id])
        return WorkflowTemplate(name: "Weekly", goal: "g", steps: [first, second], model: "", days: days, minute: minute, since: noon.addingTimeInterval(-86400))
    }

    func testStartsOncePerDayAlsoWhenLateButNeverOnAnotherDay() throws {
        XCTAssertNil(template(minute: 780).due(noon), "not yet")
        XCTAssertNil(template(days: [3]).due(noon))
        XCTAssertNil(template(days: []).due(noon))
        XCTAssertNil(template().due(noon.addingTimeInterval(86400)), "a missed Monday is not made up for on Tuesday")
        var late = template()
        late.since = noon.addingTimeInterval(-3600)
        XCTAssertNil(late.due(noon), "saved after the time had passed")

        let saved = try WorkflowTemplates(store)
        var template = template()
        try saved.save(&template)
        XCTAssertEqual(try saved.startDue(store, now: noon).count, 1)
        XCTAssertEqual(try saved.startDue(store, now: noon.addingTimeInterval(60)).count, 0)
        let runs = try WorkflowStore(store).list()
        XCTAssertEqual(runs.count, 1)
        XCTAssertEqual(runs[0].steps[1].after, [runs[0].steps[0].id])
        XCTAssertNotEqual(runs[0].steps[0].id, template.steps[0].id)
        XCTAssertTrue(runs[0].steps[1].handoff && runs[0].steps[1].check.owner)
    }

    func testWaitsForTheLastRunAndTellsWhy() throws {
        let saved = try WorkflowTemplates(store)
        var template = template()
        try saved.save(&template)
        try saved.start(&template, store)
        XCTAssertNotNil(try saved.startDue(store, now: noon).first?.problem)
        XCTAssertEqual(try WorkflowStore(store).list().count, 1)
        var run = try XCTUnwrap(WorkflowStore(store).list().first)
        run.stop()
        try WorkflowStore(store).save(&run)
        XCTAssertEqual(try saved.startDue(store, now: noon.addingTimeInterval(7 * 86400)).first.map { $0.problem == nil }, true)
        XCTAssertEqual(try WorkflowStore(store).list().count, 2)
    }

    func testAMissingMemberIsReportedAndNotRetriedAllDay() throws {
        let saved = try WorkflowTemplates(store)
        var template = template()
        template.steps[1].member = "task-gone"
        try saved.save(&template)
        XCTAssertNotNil(try saved.startDue(store, now: noon).first?.problem)
        XCTAssertEqual(try saved.startDue(store, now: noon).count, 0)
        XCTAssertEqual(try WorkflowStore(store).list().count, 0)
        XCTAssertNotNil(try saved.list().first?.problem)
    }

    func testTwoCopiesOfTheAppCannotBothClaimATime() throws {
        let saved = try WorkflowTemplates(store)
        var template = template()
        try saved.save(&template)
        var other = template
        try saved.save(&template)
        XCTAssertThrowsError(try saved.save(&other))
    }

    func testAnEarlierWorkflowBecomesAPlanAgain() throws {
        let roster = [TeamMember.job(job)], plan = template()
        let run = try TeamWorkflow(goal: "g", steps: plan.steps, roster: roster, model: "")
        XCTAssertEqual(run.steps.map(TeamStep.init).map { [$0.task, $0.criteria, $0.checker, "\($0.handoff)"] }, plan.steps.map { [$0.task, $0.criteria, $0.checker, "\($0.handoff)"] })
        XCTAssertEqual(try TeamWorkflow(goal: "g", steps: run.steps.map(TeamStep.init), roster: roster, model: "").steps, run.steps)
        var cut = plan
        cut.steps.removeFirst()
        XCTAssertNil(cut.fresh()[0].after)
    }
}
