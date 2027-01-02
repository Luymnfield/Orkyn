import XCTest
import ToolulaCore
@testable import ToolulaAI

final class WorkflowPushTests: XCTestCase {
    func testNoSensitiveContentOrDuplicatePush() throws {
        for invalid in ["http://localhost/topic","https://user:pass@example.org/x","https://example.org/a?token=x","https://example.org/"] {
            XCTAssertNil(WorkflowPush(invalid))
        }
        var push = try XCTUnwrap(WorkflowPush("https://example.org/private-topic"))
        var run = try TeamWorkflow(goal: "SECRET", steps: [
            .init(member: "SECRET", name: "SECRET", task: "SECRET", configuration: "SECRET", approval: true, condition: "")
        ])
        let request = try XCTUnwrap(push.next([run]))
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertFalse(String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self).contains("SECRET"))
        XCTAssertNil(push.next([run]))
        try run.decide(run.current.id, allow: true)
        XCTAssertNil(push.next([run]))
        run.stop()
        XCTAssertNotNil(push.next([run]))
        XCTAssertNil(push.next([run]))
    }

    func testOneNoticeForAllWorkflows() throws {
        func run(_ n: Int) throws -> TeamWorkflow {
            try TeamWorkflow(goal: "g", steps: (0..<n).map { .init(member: "m\($0)", name: "m", task: "t", configuration: "", approval: false, condition: "", check: .init(owner: true), after: []) })
        }
        var push = try XCTUnwrap(WorkflowPush("https://example.org/topic"))
        var old = try run(1), a = try run(2), b = try run(1)
        old.stop()
        XCTAssertNil(push.next([old, a, b]), "What ended before is no news")
        func hand(_ flow: inout TeamWorkflow, _ i: Int) throws {
            let id = flow.steps[i].id
            try flow.begin(id); try flow.accepted("1", id); try flow.finish("r", id)
        }
        try hand(&a, 0); try hand(&b, 0)
        XCTAssertNotNil(push.next([old, a, b]))
        XCTAssertNil(push.next([old, a, b]))
        try hand(&a, 1)
        XCTAssertNotNil(push.next([old, a, b]), "A second branch is waiting too")
        try a.sendBack(a.steps[0].id, reason: "shorter")
        XCTAssertNil(push.next([old, a, b]))
        try hand(&a, 0)
        XCTAssertNotNil(push.next([old, a, b]), "The next attempt is ready")
        try b.accept(b.steps[0].id)
        XCTAssertNotNil(push.next([old, a, b]))
        XCTAssertNil(push.next([old, a, b]))
    }

    func testOwnTopicStaysTheSame() throws {
        let name = UUID().uuidString, defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let first = WorkflowPush.own(defaults)
        XCTAssertEqual(first.topic.count, 38)
        XCTAssertEqual(WorkflowPush.own(defaults).endpoint, first.endpoint)
        defaults.removeObject(forKey: "workflowPushTopic")
        XCTAssertNotEqual(WorkflowPush.own(defaults).endpoint, first.endpoint)
    }
}
