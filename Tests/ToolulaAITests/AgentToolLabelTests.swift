import XCTest
@testable import ToolulaCore
@testable import ToolulaAI

final class AgentToolLabelTests: XCTestCase {
    private func label(_ text: String, _ detail: String = "") -> AgentToolLabel { AgentToolLabel(AgentEntry(.tool, text, detail: detail)) }

    func testDifferentAgentsReadTheSame() {
        XCTAssertEqual(label("Edit", "/p/Sources/App.swift\nThe file has been updated."), label("fileChange", "/p/Sources/App.swift"))
        XCTAssertEqual(label("Diff", "#1  UPDATE  \"/p/Sources/App.swift\"\n\n── #1 ──\n+a"), label("Edit", "/p/Sources/App.swift"))
        XCTAssertEqual(label("Diff", "#1  UPDATE  \"a/Old.swift\" → \"a/New.swift\"").target, "New.swift")
        XCTAssertEqual(label("Edit", "/p/Sources/App.swift").target, "App.swift")
        XCTAssertEqual(label("Bash", "swift test\nall ok"), label("/bin/zsh -lc 'swift test'", "all ok"))
        XCTAssertEqual(label("Bash", "swift test\nall ok"), label("command", "swift test"))
        XCTAssertEqual(label("Grep", "import Photos\n3 files").target, "import Photos")
    }

    func testUnknownToolsKeepTheirOwnWords() {
        XCTAssertNil(label("ls -la").title)
        XCTAssertEqual(label("ls -la").target, "ls -la")
        XCTAssertEqual(label("mcp__linear__get_issue", "ABC-1").target, "linear · get issue")
        XCTAssertNil(label("computer").title, "only our own tool may claim to use the Mac")
        XCTAssertNotNil(label("Orkyn · computer").title)
        XCTAssertFalse(label("").target.isEmpty)
    }

    func testUnwrapKeepsQuotesInsideTheCommand() {
        XCTAssertEqual(AgentToolLabel.unwrap("/bin/zsh -lc \"git commit -m 'x'\""), "git commit -m 'x'")
        XCTAssertEqual(AgentToolLabel.unwrap("bash -c pwd"), "pwd")
        XCTAssertNil(AgentToolLabel.unwrap("bashful -c pwd"))
    }
}
