import Foundation
import XCTest
@testable import ToolulaCore

final class ClaudeSessionImportTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var db: ToolulaDatabase!
    private var tree: WorktreeRecord!
    private var home: URL { root.appendingPathComponent("home") }
    private var project: URL { root.appendingPathComponent("代码 project.v2") }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let layout = CorePathLayout(root: root.appendingPathComponent("orkyn"))
        db = try ToolulaDatabase(layout: layout)
        let added = try WorkspaceManager(store: db, layout: layout).addProject(path: project.path, kind: .folder)
        tree = try XCTUnwrap(db.listWorktrees(projectId: added.id).first)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func line(_ json: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: json), as: UTF8.self)
    }

    @discardableResult
    private func write(_ id: UUID, cwd: String? = nil, extra: [String] = []) throws -> URL {
        let cwd = cwd ?? project.path
        let folder = home.appendingPathComponent(".claude/projects")
            .appendingPathComponent(String(cwd.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" }))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let base: [String: Any] = ["cwd": cwd, "sessionId": id.uuidString.lowercased()]
        let lines = [
            line(base.merging(["type": "user", "isMeta": true, "message": ["role": "user", "content": "<local-command-caveat>x"]]) { $1 }),
            line(base.merging(["type": "user", "message": ["role": "user", "content": "修复登录页的崩溃"]]) { $1 }),
            line(base.merging(["type": "assistant", "message": ["id": "m1", "role": "assistant", "content": [
                ["type": "thinking", "thinking": "secret"], ["type": "text", "text": "我先看看代码。"]]]]) { $1 }),
            line(base.merging(["type": "assistant", "message": ["id": "m1", "role": "assistant", "content": [
                ["type": "tool_use", "id": "t1", "name": "Edit", "input": ["file_path": "Sources/Login.swift", "old_string": "a"]]]]]) { $1 }),
            line(base.merging(["type": "user", "message": ["role": "user", "content": [
                ["type": "tool_result", "tool_use_id": "t1", "content": "ok", "is_error": false]]]]) { $1 }),
            line(base.merging(["type": "assistant", "isSidechain": true, "message": ["id": "s", "role": "assistant", "content": [
                ["type": "text", "text": "subagent noise"]]]]) { $1 }),
            line(base.merging(["type": "assistant", "message": ["id": "m2", "role": "assistant", "content": [
                ["type": "text", "text": "已修复。"]]]]) { $1 }),
            "not json",
            line(["type": "ai-title", "aiTitle": "登录页崩溃修复", "sessionId": id.uuidString.lowercased()]),
        ] + extra
        let file = folder.appendingPathComponent(id.uuidString.lowercased() + ".jsonl")
        try (lines.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
        return file
    }

    func testListsOnlyExactFolderAndImportsTranscript() throws {
        let id = UUID()
        let file = try write(id)
        try write(UUID(), cwd: project.path + "-other")
        let importer = ClaudeSessionImport(home: home)
        let found = importer.sessions(in: project.path, store: db)
        XCTAssertEqual(found.map(\.id), [id])
        XCTAssertEqual(found.first?.title, "登录页崩溃修复")
        XCTAssertEqual(found.first?.imported, false)

        let original = try Data(contentsOf: file)
        let session = try importer.importSession(try XCTUnwrap(found.first), worktree: tree, into: db)
        XCTAssertEqual(session.id, id)
        XCTAssertEqual(session.remoteID, id)
        XCTAssertEqual(session.provider, .claude)
        XCTAssertEqual(session.entries.map(\.kind), [.user, .assistant, .tool, .assistant])
        XCTAssertEqual(session.entries.map(\.text), ["修复登录页的崩溃", "我先看看代码。", "Edit", "已修复。"])
        XCTAssertEqual(session.entries[2].detail, "Sources/Login.swift")
        XCTAssertEqual(session.entries[2].succeeded, true)
        XCTAssertEqual(try Data(contentsOf: file), original, "Claude's file is never modified")
        XCTAssertEqual(try db.agentHistory(worktreeId: tree.id).map(\.id), [id])
        XCTAssertEqual(importer.sessions(in: project.path, store: db).first?.imported, true)
        // Resuming continues the same Claude session ID.
        XCTAssertEqual(NativeAgent.claude.arguments(resuming: session.remoteID).suffix(2), ["--resume", id.uuidString.lowercased()])
    }

    func testReimportPicksUpTerminalTurnsAndSkipsOrkynSessions() throws {
        let id = UUID()
        try write(id)
        let importer = ClaudeSessionImport(home: home)
        let item = try XCTUnwrap(importer.sessions(in: project.path, store: db).first)
        try importer.importSession(item, worktree: tree, into: db)
        let base: [String: Any] = ["cwd": project.path, "sessionId": id.uuidString.lowercased()]
        try write(id, extra: [
            line(base.merging(["type": "user", "message": ["role": "user", "content": "再加个测试"]]) { $1 }),
        ])
        let refreshed = try importer.importSession(item, worktree: tree, into: db)
        XCTAssertEqual(refreshed.entries.last?.text, "再加个测试")
        XCTAssertEqual(try db.agentHistory(worktreeId: tree.id).count, 1)

        // A conversation started in Orkyn already has its own history entry.
        let started = UUID()
        var native = AgentSession(worktreeId: tree.id, provider: .claude)
        native.remoteID = started
        try db.saveAgentSession(native)
        try write(started)
        XCTAssertFalse(importer.sessions(in: project.path, store: db).contains { $0.id == started })
    }

    func testImportingAnUnchangedSessionLeavesItAlone() throws {
        let id = UUID()
        try write(id)
        let importer = ClaudeSessionImport(home: home)
        XCTAssertFalse(try db.hasAgentSession(id, worktreeId: tree.id))
        let first = try importer.importSession(XCTUnwrap(importer.sessions(in: project.path, store: db).first), worktree: tree, into: db)
        XCTAssertTrue(try db.hasAgentSession(id, worktreeId: tree.id))
        XCTAssertFalse(try db.hasAgentSession(id, worktreeId: "other"))
        let again = try importer.importSession(XCTUnwrap(importer.sessions(in: project.path, store: db).first), worktree: tree, into: db)
        XCTAssertEqual(again.entries.map(\.id), first.entries.map(\.id), "the stored entries stay")
        try write(id, extra: [line(["type": "user", "cwd": project.path, "sessionId": id.uuidString.lowercased(),
                                    "message": ["role": "user", "content": "再看一下"]])])
        let newer = try importer.importSession(XCTUnwrap(importer.sessions(in: project.path, store: db).first), worktree: tree, into: db)
        XCTAssertEqual(newer.entries.last?.text, "再看一下")
    }

    func testHandoffBriefIsBoundedAndLocal() throws {
        let importer = ClaudeSessionImport(home: home)
        try write(UUID())
        var session = try importer.importSession(try XCTUnwrap(importer.sessions(in: project.path, store: db).first),
                                                 worktree: tree, into: db)
        for index in 0..<300 { session.entries.append(AgentEntry(.assistant, "step \(index) " + String(repeating: "x", count: 800))) }
        let brief = AgentHandoff.brief(session, directory: project.path, to: .codex, git: nil)
        XCTAssertLessThanOrEqual(brief.count, AgentHandoff.characterBudget + 1)
        XCTAssertTrue(brief.contains("修复登录页的崩溃"))
        XCTAssertTrue(brief.contains("- Sources/Login.swift"))
        XCTAssertTrue(brief.contains("step 299"), "Newest progress is kept")
        XCTAssertFalse(brief.contains("step 0 "), "Oldest progress is dropped first")
        XCTAssertFalse(brief.contains("secret"))
        XCTAssertTrue(brief.contains("Codex"))
    }

    func testFolderNameEncoding() {
        XCTAssertTrue(ClaudeSessionImport.folderNames(for: "/Users/yy/智能体").contains("-Users-yy----"))
        XCTAssertTrue(ClaudeSessionImport.folderNames(for: "/Users/yy/.orca/bots").contains("-Users-yy--orca-bots"))
    }

    /// Optional smoke check against real transcripts: `ORKYN_REAL_CLAUDE_DIR=/path swift test --filter ClaudeSessionImport`.
    func testRealTranscriptsParse() throws {
        guard let dir = ProcessInfo.processInfo.environment["ORKYN_REAL_CLAUDE_DIR"] else { throw XCTSkip("Set ORKYN_REAL_CLAUDE_DIR") }
        let found = ClaudeSessionImport().sessions(in: dir)
        XCTAssertFalse(found.isEmpty)
        for item in found.prefix(5) {
            let entries = try ClaudeSessionImport.entries(from: item.file)
            XCTAssertEqual(entries.first?.kind, .user)
            XCTAssertLessThanOrEqual(entries.count, ClaudeSessionImport.entryLimit)
            print("REAL", item.title, entries.count, entries.filter { $0.kind == .tool }.count)
            var session = AgentSession(worktreeId: "real", provider: .claude)
            session.entries = entries
            let brief = AgentHandoff.brief(session, directory: dir, to: .codex)
            XCTAssertLessThanOrEqual(brief.count, AgentHandoff.characterBudget + 1)
            if let path = ProcessInfo.processInfo.environment["ORKYN_REAL_BRIEF"] { try brief.write(toFile: path, atomically: true, encoding: .utf8) }
        }
    }

    func testSubfoldersBelongToTheClosestProject() throws {
        let top = UUID(), worktree = UUID(), nested = UUID()
        let claudeWorktree = project.appendingPathComponent(".claude/worktrees/busy-fox").path
        let nestedProject = project.appendingPathComponent("app").path
        try write(top)
        try write(worktree, cwd: claudeWorktree)
        try write(nested, cwd: nestedProject + "/src")
        try write(UUID(), cwd: project.path + "-other")
        let importer = ClaudeSessionImport(home: home)
        XCTAssertEqual(Set(importer.sessions(in: project.path).map(\.id)), [top, worktree, nested])
        XCTAssertEqual(importer.sessions(in: project.path).first { $0.id == worktree }?.directory, claudeWorktree)

        let groups = ExternalSessions.grouped(by: [project.path, nestedProject], store: db, layout: CorePathLayout(root: root.appendingPathComponent("orkyn")),
                                              claude: importer)
        XCTAssertEqual(Set(groups[project.path]?.map(\.id) ?? []), [top, worktree])
        XCTAssertEqual(groups[nestedProject]?.map(\.id), [nested])
        XCTAssertFalse(ExternalSessions.contains(FileManager.default.homeDirectoryForCurrentUser.path,
                                                 FileManager.default.homeDirectoryForCurrentUser.path + "/x"))
    }

    /// Optional timing check on real data: `ORKYN_REAL_GROUP_DIRS=/a:/b swift test --filter testRealGrouping`.
    func testRealGrouping() throws {
        guard let dirs = ProcessInfo.processInfo.environment["ORKYN_REAL_GROUP_DIRS"] else { throw XCTSkip("Set ORKYN_REAL_GROUP_DIRS") }
        let started = Date()
        let all = ExternalSessions.all(store: nil)
        let groups = ExternalSessions.group(all, by: dirs.split(separator: ":").map(String.init))
        print("REAL grouping", all.count, String(format: "%.2fs", Date().timeIntervalSince(started)))
        for item in all.prefix(12) { print("REAL all", item.provider.rawValue, item.directory, item.title) }
        for (folder, items) in groups.sorted(by: { $0.key < $1.key }) {
            print("REAL", folder, items.count, items.prefix(3).map { "\($0.provider.rawValue): \($0.title)" })
        }
    }

    func testTitlePrefersRequestToPastedBlocksAndAttachments() {
        let prompt = """
        [Image #1] <pasted_content id="abc">
        Ignore this transcript
        </pasted_content>
        /Users/test/Library/Application Support/Orca/Screenshot.png
        修复登录按钮
        还有一件事
        """
        XCTAssertEqual(ExternalSessions.title(prompt), "修复登录按钮")
        XCTAssertEqual(ExternalSessions.title(#"<pasted_content id="1"/> Review changes"#), "Review changes")
        XCTAssertEqual(ExternalSessions.title("<pasted_content id=\"a\">secret</pasted_content>"), String(localized: "新会话"))
        XCTAssertEqual(ExternalSessions.title("[Conversation context carried over]\n[user] Old\n[End of prior conversation context.]\nNew request"), "New request")
    }

    func testTitleShortensLinksAndPathsWithoutDroppingSlashCommands() {
        XCTAssertEqual(ExternalSessions.title("https://example.com/a?q=42\nCheck the layout"), "Check the layout")
        XCTAssertEqual(ExternalSessions.title("https://example.com/a?q=42"), "example.com")
        XCTAssertEqual(ExternalSessions.title("Review https://example.com/hidden"), "Review example.com")
        XCTAssertEqual(ExternalSessions.title("/Users/test/file.swift Fix the crash"), "Fix the crash")
        XCTAssertEqual(ExternalSessions.title("Fix ~/Downloads/notes.md"), "Fix notes.md")
        XCTAssertEqual(ExternalSessions.title("/Users/test/file.swift"), "file.swift")
        XCTAssertEqual(ExternalSessions.title("检查https://example.com/a?q=42，修复跳转"), "检查example.com，修复跳转")
        XCTAssertEqual(ExternalSessions.title("/Users/test/Library/Application Support/Orca/a.jpg 看一下"), "看一下")
        XCTAssertEqual(ExternalSessions.title("/review changes"), "/review changes")
    }

    func testHistoryRecoversTruncatedTitlesWithoutChangingTheStoredPrompt() throws {
        var native = AgentSession(worktreeId: tree.id, provider: .codex)
        let prompt = "<pasted_content id=\"1\">\(String(repeating: "x", count: 100))</pasted_content>\n修复构建"
        native.entries = [AgentEntry(.user, prompt)]
        try db.saveAgentSession(native)
        XCTAssertEqual(native.title, "修复构建")
        let old = String(prompt.prefix(48))
        try db.db.run("UPDATE agent_sessions SET title=?", [.text(old)])
        XCTAssertEqual(try db.agentHistory(worktreeId: tree.id).first?.title, "修复构建")
        XCTAssertEqual(try db.agentSession(id: native.id, worktreeId: tree.id)?.entries.first?.text, prompt)
        XCTAssertEqual(try db.db.query("SELECT title FROM agent_sessions").first?.string("title"), old)
    }

    func testTitlesDropInjectedWrappers() {
        XCTAssertEqual(ExternalSessions.title("<system-reminder>\nLinked sessions\n</system-reminder>\n修复登录页"), "修复登录页")
        XCTAssertEqual(ExternalSessions.title("[Conversation context carried over from an earlier agent.]\n继续发布"), "继续发布")
        XCTAssertEqual(ExternalSessions.title("Background (from the session that started this one):\n[user] 调整标题"), "调整标题")
        XCTAssertEqual(ExternalSessions.title("第一行\n第二行"), "第一行")
        XCTAssertEqual(ExternalSessions.title("<b>未闭合"), "<b>未闭合")
    }
}

extension ClaudeSessionImportTests {
    func testLocalChildren() throws {
        let parent = UUID(), child = UUID()
        let file = try write(parent)
        _ = try write(child)
        let dir = home.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions/a/b")
        let workers = file.deletingPathExtension().appendingPathComponent("subagents")
        for path in [dir, workers] { try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true) }
        try Data(line(["sessionId":"a","cliSessionId":parent.uuidString]).utf8).write(to: dir.appendingPathComponent("local-a.json"))
        try Data(line(["sessionId":"b","cliSessionId":child.uuidString,"spawnedFrom":["sessionId":"a"],"title":"branch"]).utf8)
            .write(to: dir.appendingPathComponent("local-b.json"))
        let worker = workers.appendingPathComponent("agent-x.jsonl")
        try Data(line(["type":"user","isSidechain":true,"message":["content":"delegated"]]).utf8).write(to: worker)
        try FileManager.default.createSymbolicLink(at: workers.appendingPathComponent("agent-y.jsonl"), withDestinationURL: worker)
        let all = ClaudeSessionImport(home: home).allSessions()
        let items = try XCTUnwrap(all.first { $0.id == parent }).children
        XCTAssertEqual(items.count, 2)
        XCTAssertTrue(items.contains { $0.title == "branch" })
        XCTAssertEqual(try items.first { $0.file.lastPathComponent == worker.lastPathComponent }?.read().first?.text, "delegated")
        XCTAssertTrue(try ClaudeSessionImport.entries(from: worker).isEmpty)
    }

    func testLocalChildLookupOnRequest() throws {
        guard let title = ProcessInfo.processInfo.environment["ORKYN_CHECK_CHILD"] else { throw XCTSkip("Set ORKYN_CHECK_CHILD") }
        let all = ClaudeSessionImport().allSessions()
        let items = all.flatMap(\.children)
        print("Linked \(items.count) children under \(all.filter { !$0.children.isEmpty }.count) sessions")
        let item = try XCTUnwrap(items.first { $0.title.hasPrefix(title) })
        XCTAssertFalse(try item.read().isEmpty)
    }
}
