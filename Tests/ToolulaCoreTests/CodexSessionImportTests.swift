import Foundation
import XCTest
@testable import ToolulaCore

final class CodexSessionImportTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var layout: CorePathLayout { CorePathLayout(root: root.appendingPathComponent("orkyn")) }
    private var system: URL { root.appendingPathComponent("codex") }
    private var project: URL { root.appendingPathComponent("工程") }
    private var profiles: BotProfiles { BotProfiles(layout: layout, defaultHome: system) }
    private var db: ToolulaDatabase!
    private var tree: WorktreeRecord!

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        db = try ToolulaDatabase(layout: layout)
        let added = try WorkspaceManager(store: db, layout: layout).addProject(path: project.path, kind: .folder)
        tree = try XCTUnwrap(db.listWorktrees(projectId: added.id).first)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func line(_ type: String, _ payload: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: ["type": type, "payload": payload]), as: UTF8.self)
    }

    @discardableResult
    private func rollout(_ home: URL, id: UUID = UUID(), cwd: String? = nil, day: String = "21", legacy: Bool = false,
                         subagent: Bool = false, parent: UUID? = nil) throws -> UUID {
        var meta: [String: Any] = ["id": id.uuidString.lowercased(), "cwd": cwd ?? project.path]
        if subagent { meta["thread_source"] = "subagent" }
        if let parent { meta["source"] = ["subagent": ["thread_spawn": ["parent_thread_id": parent.uuidString]]] }
        var lines = [line("session_meta", meta),
                     line("response_item", ["type": "message", "role": "user", "content": [["type": "input_text", "text": "<environment_context>x"]]])]
        if legacy {
            lines += [line("event_msg", ["type": "user_message", "message": "修复构建"]),
                      line("event_msg", ["type": "exec_command_begin", "command": ["/bin/zsh", "-lc", "swift build"]]),
                      line("event_msg", ["type": "agent_message", "message": "已修复"])]
        } else {
            func item(_ value: [String: Any]) -> String { line("event_msg", ["type": "item_completed", "item": value]) }
            lines += [item(["type": "UserMessage", "content": [["type": "text", "text": "修复构建"]]]),
                      item(["type": "Reasoning", "summary_text": ["secret"]]),
                      item(["type": "CommandExecution", "command": ["/bin/zsh", "-lc", "swift build"], "exit_code": 1]),
                      item(["type": "FileChange", "changes": ["/p/Package.swift": ["type": "update"]]]),
                      item(["type": "AgentMessage", "content": [["type": "Text", "text": "已修复"]]])]
        }
        let dir = home.appendingPathComponent("sessions/2026/12/\(day)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try (lines.joined(separator: "\n") + "\n").write(
            to: dir.appendingPathComponent("rollout-2026-12-\(day)T10-00-00-\(id.uuidString.lowercased()).jsonl"), atomically: true, encoding: .utf8)
        return id
    }

    func testListsThreadsFromEveryIdentityAndImportsItems() throws {
        let home = layout.root.appendingPathComponent("BotProfiles/b")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try Data().write(to: home.appendingPathComponent(".registered"))
        let mine = try rollout(system)
        let moved = try rollout(home, day: "22")
        try rollout(system, cwd: "/elsewhere")
        try rollout(system, subagent: true)
        let importer = CodexSessionImport(profiles: profiles)
        let found = importer.sessions(in: project.path, store: db)
        XCTAssertEqual(Set(found.map(\.id)), [mine, moved])
        XCTAssertEqual(found.first { $0.id == moved }?.codexProfile, "b")
        XCTAssertEqual(found.first?.title, "修复构建")

        let session = try importer.importSession(try XCTUnwrap(found.first { $0.id == mine }), worktree: tree, into: db)
        XCTAssertEqual(session.provider, .codex)
        XCTAssertEqual(session.remoteID, mine)
        XCTAssertEqual(session.codexProfile, "default")
        XCTAssertEqual(session.entries.map(\.kind), [.user, .tool, .tool, .assistant])
        XCTAssertEqual(session.entries[1].detail, "swift build")
        XCTAssertEqual(session.entries[1].succeeded, false)
        XCTAssertEqual(session.entries[2].text, "fileChange")
        XCTAssertFalse(session.entries.contains { $0.text.contains("secret") || $0.text.contains("environment_context") })
        XCTAssertEqual(importer.sessions(in: project.path, store: db).first { $0.id == mine }?.imported, true)
        XCTAssertEqual(AgentHandoff.editedFiles(session.entries), ["/p/Package.swift"])
    }

    func testLegacyEventsAndStartedThreadsAreSkipped() throws {
        let legacy = try rollout(system, legacy: true)
        let importer = CodexSessionImport(profiles: profiles)
        let session = try importer.importSession(try XCTUnwrap(importer.sessions(in: project.path, store: db).first),
                                                 worktree: tree, into: db)
        XCTAssertEqual(session.id, legacy)
        XCTAssertEqual(session.entries.map(\.text), ["修复构建", "command", "已修复"])
        var native = AgentSession(worktreeId: tree.id, provider: .codex)
        native.remoteID = try rollout(system)
        try db.saveAgentSession(native)
        XCTAssertFalse(importer.sessions(in: project.path, store: db).contains { $0.id == native.remoteID })
    }

    /// `ORKYN_REAL_CODEX_DIR=/path swift test --filter CodexSessionImport`
    func testRealRolloutsParse() throws {
        guard let dir = ProcessInfo.processInfo.environment["ORKYN_REAL_CODEX_DIR"] else { throw XCTSkip("Set ORKYN_REAL_CODEX_DIR") }
        let found = CodexSessionImport().sessions(in: dir)
        XCTAssertFalse(found.isEmpty)
        for item in found.prefix(3) {
            let entries = try CodexSessionImport.entries(from: item.file)
            XCTAssertEqual(entries.first?.kind, .user)
            print("REAL", item.title, item.codexProfile ?? "-", entries.count, entries.filter { $0.kind == .tool }.count)
        }
    }
}

extension CodexSessionImportTests {
    func testLocalChildStaysInProfile() throws {
        let parent = try rollout(system)
        try rollout(system, parent: parent)
        try rollout(system, parent: UUID())
        let items = CodexSessionImport(profiles: profiles).allSessions()
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.children.count, 1)
        XCTAssertEqual(try items.first?.children.first?.read().first?.text, "修复构建")
    }
}
