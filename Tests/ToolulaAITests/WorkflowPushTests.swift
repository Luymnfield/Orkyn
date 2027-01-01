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
        let request = try XCTUnwrap(push.next(run))
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertFalse(String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self).contains("SECRET"))
        XCTAssertNil(push.next(run))
        try run.decide(run.current.id, allow: true)
        XCTAssertNil(push.next(run))
        run.stop()
        XCTAssertNotNil(push.next(run))
        XCTAssertNil(push.next(run))
    }
}
