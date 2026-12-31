import XCTest
@testable import ToolulaCore

final class AgentHandoffTests: XCTestCase {
    func testMultipleHopsKeepGoalSteeringAndProgressWithoutNestingBriefs() {
        var session = AgentSession(worktreeId: "a", provider: .codex)
        session.entries = [.init(.user, "Build search"), .init(.user, "Keep offline support"),
                           .init(.assistant, "Index built, UI still pending"), .init(.interrupted)]
        let first = AgentHandoff.brief(session, directory: "", to: .claude, git: nil)
        XCTAssertTrue(first.contains("中断或出错"))
        var second = AgentSession(worktreeId: "a", provider: .claude)
        second.entries = [.init(.user, first + "\n\n## 交接人的补充说明\nCheck iPad"),
                          .init(.assistant, "Search UI added"), .init(.user, ClaudeAccounts.continuation)]
        XCTAssertEqual(second.title, "Build search")
        let handoff = AgentHandoff.brief(second, directory: "", to: .gemini, git: nil)
        var third = AgentSession(worktreeId: "a", provider: .gemini)
        third.entries = [.init(.user, handoff), .init(.assistant, "Tested iPad"),
                         .init(.user, Orchestration.mark + "background result")]
        let final = AgentHandoff.brief(third, directory: "", to: .codex, git: nil)
        for text in ["Build search", "Keep offline support", "Index built", "Search UI added", "Check iPad", "Tested iPad"] {
            XCTAssertTrue(final.contains(text), text)
        }
        XCTAssertEqual(final.components(separatedBy: "你将接手 ").count, 2)
        XCTAssertFalse(final.contains(ClaudeAccounts.continuation))
        XCTAssertEqual(AgentHandoff.originalGoal(final), "Build search")
    }

    func testLongTranscriptKeepsFailureAndResumeGuidance() {
        var session = AgentSession(worktreeId: "a", provider: .codex)
        session.entries.append(.init(.user, String(repeating: "A", count: 8000)))
        for n in 0..<90 {
            session.entries.append(.init(.tool, "Edit", detail: "\(n)" + String(repeating: "b", count: 300), succeeded: true))
        }
        session.entries.append(.init(.user, "Use Swift"))
        session.entries.append(.init(.assistant, String(repeating: "c", count: 14000) + "Remaining risk: offline sync"))
        session.entries.append(.init(.tool, "Write", detail: "NotWritten", succeeded: false))
        session.entries.append(.init(.failure, "network offline"))
        let brief = AgentHandoff.brief(session, directory: "", to: .claude, git: nil)
        XCTAssertLessThanOrEqual(brief.count, AgentHandoff.characterBudget)
        XCTAssertFalse(AgentHandoff.editedFiles(session.entries).contains("NotWritten"))
        for key in ["Use Swift", "Remaining risk: offline sync", "network offline", "Write（失败）", "请保留他人的未提交改动"] {
            XCTAssertTrue(brief.contains(key), key)
        }
    }
}
