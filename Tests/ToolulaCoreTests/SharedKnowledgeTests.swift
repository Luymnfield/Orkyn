import Foundation
import XCTest
@testable import ToolulaCore

final class SharedKnowledgeTests: XCTestCase {
    private let layout = CorePathLayout(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    private var db: ToolulaDatabase!
    private var tree: WorktreeRecord!
    private var runtime: AgentRuntime { AgentRuntime(store: db) }

    override func setUpWithError() throws {
        db = try ToolulaDatabase(layout: layout)
        let project = try WorkspaceManager(store: db, layout: layout).addProject(path: layout.root.path, kind: .folder)
        tree = try XCTUnwrap(db.listWorktrees(projectId: project.id).first)
    }

    override func tearDownWithError() throws {
        db = nil
        try FileManager.default.removeItem(at: layout.root)
    }

    private func write(_ value: Any, _ name: String) throws {
        try JSONSerialization.data(withJSONObject: value).write(to: layout.data.appendingPathComponent(name))
    }

    private func remember(_ notes: String...) throws { try write(notes.map { ["text": $0] }, "memory.json") }

    private func saveSkills() throws {
        try write([["name": "Code", "description": "short", "instructions": "STEPS-CODE", "enabled": true],
                   ["name": "Code review", "description": "find bugs", "instructions": "STEPS-REVIEW", "enabled": true, "folder": "/tmp/skill"],
                   ["name": "Hidden", "description": "off", "instructions": "STEPS-HIDDEN", "enabled": false]], "skills.json")
    }

    func testMemoryNeedsTheUsersConsent() throws {
        try remember("likes tea")
        XCTAssertEqual(SharedKnowledge(layout: layout).reference(tools: true), "")
        try SharedKnowledge.shareMemory(true, layout: layout)
        XCTAssertTrue(SharedKnowledge(layout: layout).reference(tools: false).contains("likes tea"))
        try SharedKnowledge.shareMemory(false, layout: layout)
        XCTAssertEqual(SharedKnowledge(layout: layout).briefing(for: "x", memory: true), "")
    }

    func testConversationsSeeNamesAndNotSteps() throws {
        try saveSkills()
        let text = SharedKnowledge(layout: layout).reference(tools: true)
        XCTAssertTrue(text.contains(#"["Code review","find bugs"]"#))
        XCTAssertFalse(text.contains("STEPS"))
        XCTAssertFalse(text.contains("Hidden"))
        // Without the tool the steps could not be read.
        XCTAssertEqual(SharedKnowledge(layout: layout).reference(tools: false), "")
    }

    func testABotGetsTheStepsOfTheSkillsItNames() throws {
        try saveSkills()
        func steps(_ text: String) -> String { SharedKnowledge(layout: layout).briefing(for: text, memory: false) }
        let review = steps("每天 /code review。")
        XCTAssertTrue(review.contains("STEPS-REVIEW") && review.contains("/tmp/skill"))
        XCTAssertFalse(review.contains("STEPS-CODE"))
        XCTAssertTrue(steps("用/Code.").contains("STEPS-CODE"))
        for other in ["Review the code", "src/Code", "/Code/main.swift", "/Codec", "/Hidden", "/"] { XCTAssertEqual(steps(other), "", other) }
    }

    /// Answers with what it was sent, and keeps one thread.
    private func echo(_ thread: UUID) throws -> String {
        let cli = layout.root.appendingPathComponent("cli")
        try """
        #!/bin/sh
        IFS= read -r line
        printf '%s\\n' "$line" >> '\(layout.root.path)/log'
        echo '{"type":"system","subtype":"init","session_id":"\(thread.uuidString)"}'
        echo '{"type":"result","is_error":false,"result":"ok"}'
        """.write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        return cli.path
    }

    func testAThreadIsToldOnceAndAgainAfterAChangeOrCompaction() async throws {
        try remember("likes tea")
        try SharedKnowledge.shareMemory(true, layout: layout)
        let cli = try echo(UUID())
        var session = AgentSession(worktreeId: tree.id, provider: .claude)
        func turn(_ prompt: String) async throws -> String {
            _ = try runtime.submit(session, prompt: prompt, launch: {})
            try await runtime.drain(executable: cli)
            session = try XCTUnwrap(db.agentSession(id: session.id, worktreeId: tree.id))
            XCTAssertEqual(session.entries.last { $0.kind == .user }?.text, prompt)
            return String(try String(contentsOf: layout.root.appendingPathComponent("log"), encoding: .utf8).split(separator: "\n").last ?? "")
        }
        let first = try await turn("one"); XCTAssertTrue(first.contains("likes tea"))
        let second = try await turn("two"); XCTAssertFalse(second.contains("likes tea"))
        try remember("likes coffee")
        let third = try await turn("three"); XCTAssertTrue(third.contains("likes coffee"))
        var turnState = AgentTurn()
        try turnState.apply(.compacted(before: 9, after: 1), to: &session)
        try db.saveAgentSession(session)
        let fourth = try await turn("four"); XCTAssertTrue(fourth.contains("likes coffee"))
        let fifth = try await turn("five"); XCTAssertFalse(fifth.contains("likes coffee"))
    }

    func testAPickedSkillGoesAlongWithItsStepsAndNoLeadingSlash() async throws {
        try saveSkills()
        let cli = try echo(UUID())
        var session = try runtime.submit(AgentSession(worktreeId: tree.id, provider: .claude), prompt: "/Code review main.swift", launch: {})
        // What the user sent counts, also when the skill changes before the CLI starts.
        try write([["name": "Code review", "description": "", "instructions": "CHANGED", "enabled": true]], "skills.json")
        try await runtime.drain(executable: cli)
        let log = layout.root.appendingPathComponent("log")
        let sent = try String(contentsOf: log, encoding: .utf8)
        XCTAssertTrue(sent.contains("STEPS-REVIEW") && sent.contains("My request\\nmain.swift"), sent)
        XCTAssertFalse(sent.contains("CHANGED") || sent.contains("\"/Code review"))
        session = try XCTUnwrap(db.agentSession(id: session.id, worktreeId: tree.id))
        XCTAssertEqual(session.entries.first?.text, "/Code review main.swift")
        _ = try runtime.submit(session, prompt: "/code review", launch: {})
        try await runtime.drain(executable: cli)
        XCTAssertFalse(try XCTUnwrap(String(contentsOf: log, encoding: .utf8).split(separator: "\n").last).contains("CHANGED"))
    }

    func testAReviewShowsTheStepsOfAPickedSkill() throws {
        try saveSkills()
        _ = try runtime.submit(AgentSession(worktreeId: tree.id, provider: .codex), prompt: "/Code review", requireApproval: true, launch: {})
        XCTAssertTrue(try XCTUnwrap(runtime.reviews().first).detail.contains("STEPS-REVIEW"))
    }

    func testSkillMentions() {
        let names = ["Code", "Code review", "网页调研"]
        func found(_ text: String) -> [String] { SkillMention.find(in: text, names: names, exact: true).map(\.name) }
        XCTAssertEqual(found("/Code review then /Code, 再用/网页调研整理"), ["Code review", "Code", "网页调研"])
        XCTAssertEqual(found("/code /Code/main.swift src/Code /Code.swift /Codec"), [])
        XCTAssertEqual(SkillMention.leading(in: "  /Code x", names: names)?.name, "Code")
        XCTAssertNil(SkillMention.leading(in: "see /Code", names: names))
    }

    func testAReviewShowsWhatIsSentAndALaterChangeIsNotSent() throws {
        try remember("likes tea")
        try SharedKnowledge.shareMemory(true, layout: layout)
        let pending = try runtime.submit(AgentSession(worktreeId: tree.id, provider: .claude), prompt: "go", requireApproval: true, launch: {})
        XCTAssertTrue(try XCTUnwrap(runtime.reviews().first).detail.contains("likes tea"))
        try remember("not reviewed")
        XCTAssertNotEqual(SharedKnowledge.digest(db.sharedKnowledge(for: pending)), pending.knowledge)
    }

    func testOnlyTheOwnersRequestsCarryMemoryToABot() throws {
        try saveSkills()
        try remember("likes tea")
        try SharedKnowledge.shareMemory(true, layout: layout)
        let bot = BotRecord(name: "Scout", role: "Reviewer", preamble: "Do /Code", projectId: tree.projectId, runner: .codex, workspaceMode: .mainCheckout)
        try db.upsertBot(bot)
        let bots = BotRuntime(store: db, layout: layout, paths: [layout.root.path])
        func prompt(_ id: String) throws -> String { try XCTUnwrap(db.db.query("SELECT prompt FROM runtime_jobs WHERE run_id=?", [.text(id)]).first?.string("prompt")) }
        let own = try prompt(bots.enqueue(bot: bot.id, prompt: "and /Code review").id)
        for part in ["likes tea", "STEPS-CODE", "STEPS-REVIEW"] { XCTAssertTrue(own.contains(part), part) }
        let outside = try prompt(bots.enqueue(bot: bot.id, prompt: "and /Code review", reason: "github:a/b#1").id)
        XCTAssertTrue(outside.contains("STEPS-CODE"))
        XCTAssertFalse(outside.contains("likes tea") || outside.contains("STEPS-REVIEW"))
    }
}
