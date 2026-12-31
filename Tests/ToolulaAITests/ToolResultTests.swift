import XCTest
@testable import ToolulaAI

@MainActor
final class ToolResultTests: XCTestCase {
    private func call(_ id: String, _ name: String = "run_shell") -> ToolCall { ToolCall(id: id, name: name, arguments: "{}") }
    private func answer(_ id: String, _ text: String, _ name: String = "run_shell") -> ChatMessage { ChatMessage(role: "tool", text: text, toolCallId: id, toolName: name) }

    func testAReusedIdDoesNotTakeTheEarlierResult() {
        var c = Conversation(model: "m")
        let first = ChatMessage(role: "assistant", toolCalls: [call("c1")]), second = ChatMessage(role: "assistant", toolCalls: [call("c1"), call("c2")])
        c.messages = [first, answer("c1", "退出码 0\nok"), ChatMessage(role: "assistant", text: "ok"), ChatMessage(role: "user", text: "again"), second]
        let asking = ToolResult.all(c, running: true, asking: ["c1"])
        XCTAssertEqual(asking[first.id]?["c1"]?.state, .done, "the question is about the later call")
        XCTAssertEqual(asking[second.id]?["c1"], ToolResult(state: .waiting))
        XCTAssertEqual(asking[second.id]?["c2"], ToolResult(state: .running))
        XCTAssertEqual(ToolResult.all(c, running: false)[second.id]?["c1"], ToolResult(state: .stopped))
    }

    func testStates() {
        func state(_ text: String, _ name: String = "run_shell", refused: Bool? = nil) -> ToolResult.State? {
            var c = Conversation(model: "m"), a = answer("1", text, name)
            a.refused = refused
            c.messages = [ChatMessage(role: "assistant", toolCalls: [call("1", name)]), a]
            return ToolResult.all(c, running: false)[c.messages[0].id]?["1"]?.state
        }
        XCTAssertEqual(state("Exit code 0\nError: only text"), .done)
        XCTAssertEqual(state("Exit-Code 2\nx"), .failed)
        XCTAssertEqual(state("The user declined.", refused: true), .refused)
        XCTAssertEqual(state("错误：Google sign-in failed", "mail_search"), .failed)
        XCTAssertEqual(state("- [unread] Error: build failed", "mail_search"), .done)
        XCTAssertEqual(state("Error: line of a log file", "read_file"), .done)
        XCTAssertEqual(state("错误：找不到文件 /x。", "read_file"), .failed)
        XCTAssertEqual(state(ToolResult.leftOff + "，这一步没有执行）"), .stopped)
    }

    func testOldConversationsStillOpen() throws {
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(answer("1", "x"))) as? [String: Any])
        json["refused"] = nil
        XCTAssertNil(try JSONDecoder().decode(ChatMessage.self, from: JSONSerialization.data(withJSONObject: json)).refused)
    }
}
