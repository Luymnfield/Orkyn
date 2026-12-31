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

    private func session(_ entries: [AgentEntry], _ provider: NativeAgent = .codex) -> AgentSession {
        var session = AgentSession(worktreeId: "a", provider: provider)
        session.entries = entries
        return session
    }

    func testEveryInstructionAndTheOpenStepsSurviveTwoHops() throws {
        var one = session([.init(.user, "Build search"), .init(.user, "Never touch the schema"), .init(.assistant, "ok"),
                           .init(.user, "Use FTS5", detail: AgentEntry.steered), .init(.user, "Use FTS5"), .init(.user, "Support Chinese")])
        one.steps = [AgentStep("Index", .done), AgentStep("Search page", .active), AgentStep("Tests")]
        let first = AgentHandoff.brief(one, directory: "", to: .claude, git: nil)
        XCTAssertTrue(first.contains("【1】Never touch the schema\n【2】Use FTS5\n【3】Support Chinese"), first)
        XCTAssertTrue(first.contains("- [x] Index\n- [~] Search page\n- [ ] Tests"), first)

        let two = session([.init(.user, first + "\n\n## 新的指示\nAlso on iPad"), .init(.user, "Keep it fast")], .claude)
        let second = AgentHandoff.brief(two, directory: "", to: .codex, git: nil)
        XCTAssertTrue(second.contains("【1】Never touch the schema\n【2】Use FTS5\n【3】Support Chinese\n【4】Also on iPad\n【5】Keep it fast"), second)
        XCTAssertTrue(second.contains("- [~] Search page"), "Without a list of its own the next agent passes the old one on")
        XCTAssertEqual(AgentHandoff.originalGoal(second), "Build search")
    }

    func testOldBriefsStillFlatten() {
        let old = "你将接手 Codex 的工作（交接到 Claude Code）。\n\n## 原始需求\nBuild search\n\n## 最近一次指示\nUse FTS5\n\n## 接力记录（按时间顺序，仅供核实）\n- Codex\n\n## 接手时先做什么\nx\n\n请保留他人的未提交改动，并在结束时写明完成项、验证结果、阻塞和下一步。"
        let brief = AgentHandoff.brief(session([.init(.user, old), .init(.user, "Add tests")]), directory: "", to: .codex, git: nil)
        XCTAssertTrue(brief.contains("## 原始需求\nBuild search\n"))
        XCTAssertTrue(brief.contains("【1】Use FTS5\n【2】Add tests"))
    }

    func testWhatDoesNotFitIsCounted() throws {
        var long = session([.init(.user, "START" + String(repeating: "g", count: 9_000) + "GOAL-END")])
        for n in 0..<90 {
            long.entries.append(.init(.user, "Rule \(n): " + String(repeating: "r", count: 700)))
            long.entries.append(.init(.tool, "Edit", detail: "Sources/Folder/File\(n).swift", succeeded: true))
        }
        long.steps = (0..<100).map { AgentStep("Step \($0) " + String(repeating: "s", count: 100), $0 < 60 ? .done : .pending) }
        let record = URL(fileURLWithPath: "/tmp/Handoffs/x.md")
        let brief = AgentHandoff.brief(long, directory: "", to: .claude, git: nil, record: record)
        XCTAssertLessThanOrEqual(brief.count, AgentHandoff.characterBudget)
        for key in ["START", "GOAL-END", "Rule 89: ", "- /tmp/Handoffs/x.md", "请保留他人的未提交改动"] { XCTAssertTrue(brief.contains(key), key) }
        for pattern in [#"…（省略 \d+ 字）…"#, #"另有 \d+ 条较早的指示"#, #"另有 60 项已完成、\d+ 项未完成"#, #"另有 \d+ 个更早改动的文件"#, #"另有 \d+ 条更早的记录"#] {
            XCTAssertNotNil(brief.range(of: pattern, options: .regularExpression), pattern)
        }
        // All ninety are accounted for, also after another hop.
        func total(_ text: String) throws -> Int {
            let missing = try XCTUnwrap(text.firstMatch(of: #/另有 (\d+) 条较早的指示/#).flatMap { Int($0.1) })
            return missing + text.matches(of: #/【\d+】/#).count
        }
        XCTAssertEqual(try total(brief), 90)
        let next = AgentHandoff.brief(session([.init(.user, brief), .init(.user, "Go on")], .claude), directory: "", to: .codex, git: nil)
        XCTAssertEqual(try total(next), 91)
        XCTAssertLessThanOrEqual(next.count, AgentHandoff.characterBudget)
        XCTAssertTrue(next.contains("- /tmp/Handoffs/x.md"), "The first record stays reachable")
    }

    func testShorteningKeepsCountingWhatIsMissing() {
        let text = "A" + String(repeating: "b", count: 998) + "Z"
        let once = AgentHandoff.shorten(text, 400), twice = AgentHandoff.shorten(once, 100)
        XCTAssertTrue(once.hasPrefix("A") && once.hasSuffix("Z"))
        for value in [once, twice] {
            let missing = value.firstMatch(of: #/（省略 (\d+) 字）/#).flatMap { Int($0.1) } ?? 0
            XCTAssertEqual(value.filter { $0.isASCII && $0.isLetter }.count + missing, 1_000)
        }
    }

    func testRecordHoldsEverythingAndOnlyItMayBeReadWithoutAsking() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = session([.init(.user, "Goal"), .init(.tool, "Shell", detail: "swift test", succeeded: false), .init(.assistant, String(repeating: "long ", count: 5_000) + "END")])
        let file = try XCTUnwrap(AgentHandoff.saveRecord(source, in: root))
        let text = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(text.contains("## 1 · 用户\nGoal") && text.contains("## 2 · 工具（失败）Shell\nswift test") && text.contains(source.entries[2].text))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)
        // The index leads to the right lines.
        let lines = text.components(separatedBy: "\n"), entries = text.matches(of: #/\n(\d+)：(\d+) · /#)
        XCTAssertEqual(entries.count, 2)
        for entry in entries { XCTAssertTrue(lines[try XCTUnwrap(Int(entry.1)) - 1].hasPrefix("## \(entry.2) · ")) }
        XCTAssertTrue(AgentHandoff.record(source, limit: 100).contains("最早的 3 条记录放不下"))

        let brief = AgentHandoff.brief(source, directory: "", to: .claude, git: nil, record: file)
        XCTAssertEqual(AgentHandoff.records(in: [brief], root: root), [file.path])
        XCTAssertTrue(AgentHandoff.records(in: ["Read " + file.path], root: root).isEmpty, "Only a brief can name a record")
        let folder = root.appendingPathComponent("Handoffs").path
        for path in ["/etc/passwd", folder + "/../secret.md", folder + "/notes.md"] {
            let forged = AgentHandoff.brief(source, directory: "", to: .claude, git: nil, record: URL(fileURLWithPath: path))
            XCTAssertTrue(AgentHandoff.records(in: [forged], root: root).isEmpty, path)
        }
    }

    func testOldRecordsAreRemoved() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let old = try XCTUnwrap(AgentHandoff.saveRecord(session([.init(.user, "a")]), in: root))
        let foreign = old.deletingLastPathComponent().appendingPathComponent("mine.md")
        try Data().write(to: foreign)
        for file in [old, foreign] { try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-91 * 86_400)], ofItemAtPath: file.path) }
        XCTAssertNotNil(AgentHandoff.saveRecord(session([.init(.user, "b")]), in: root))
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: foreign.path))
    }

    func testClaudeReadsARecordWithoutAsking() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let database = try ToolulaDatabase(layout: CorePathLayout(root: root)), pipe = Pipe()
        let channel = AgentPermissionChannel(sql: database.db, turn: "t", directory: "/tmp", writer: pipe.fileHandleForWriting)
        channel.records = ["/r/a.md"]
        func ask(_ tool: String, _ key: String, _ path: String) throws {
            let frame: AgentJSON = ["type": "control_request", "request_id": UUID().uuidString,
                                    "request": ["subtype": "can_use_tool", "tool_name": tool, "input": [key: path]] as AgentJSON]
            try channel.receiveClaude(JSONSerialization.data(withJSONObject: frame))
        }
        for (tool, key) in [("Read", "file_path"), ("Grep", "path")] {
            try ask(tool, key, "/r/a.md")
            XCTAssertTrue(String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self).contains(#""behavior":"allow""#))
        }
        // Everything else still goes to the person. There is no turn here, so asking fails.
        XCTAssertThrowsError(try ask("Write", "file_path", "/r/a.md"))
        XCTAssertThrowsError(try ask("Read", "file_path", "/r/b.md"))
    }

    func testStepsOfEveryAgent() throws {
        func run(_ provider: NativeAgent, _ lines: [String]) throws -> [String] {
            var session = AgentSession(worktreeId: "a", provider: provider), turn = AgentTurn()
            for line in lines { for event in provider.events(line: Data(line.utf8)) { try turn.apply(event, to: &session) } }
            return (session.steps ?? []).map { "\($0.title):\($0.state.rawValue)" }
        }
        func use(_ name: String, _ input: String, parent: String = "null") -> String {
            #"{"type":"assistant","parent_tool_use_id":\#(parent),"message":{"content":[{"type":"tool_use","id":"\#(name)","name":"\#(name)","input":\#(input)}]}}"#
        }
        func result(_ name: String, _ text: String) -> String {
            #"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"\#(name)","content":"\#(text)"}]}}"#
        }
        let todos = #"{"todos":[{"content":"A","status":"completed","activeForm":"x"},{"content":"B","status":"in_progress"},{"content":"C","status":"pending"}]}"#
        XCTAssertEqual(try run(.claude, [use("TodoWrite", todos)]), ["A:done", "B:active", "C:pending"])
        XCTAssertEqual(try run(.claude, [use("TodoWrite", todos), use("TodoWrite", #"{"todos":[]}"#)]), [])
        XCTAssertEqual(try run(.claude, [use("TodoWrite", todos, parent: #""helper""#)]), [], "A helper's list is its own")
        XCTAssertEqual(try run(.claude, [use("TaskCreate", #"{"subject":"A"}"#), result("TaskCreate", "Task #1 created successfully: A"),
                                         use("Bash", "{}"), result("Bash", "Task #9 created successfully: no"),
                                         use("TaskCreate", #"{"subject":"B"}"#), result("TaskCreate", "Task #2 created successfully: B"),
                                         use("TaskUpdate", #"{"taskId":"1","status":"deleted"}"#),
                                         use("TaskUpdate", #"{"taskId":"2","status":"in_progress","subject":"B2"}"#)]), ["B2:active"])
        XCTAssertEqual(try run(.codex, [#"{"type":"item.started","item":{"id":"1","type":"todo_list","items":[{"text":"A","completed":false}]}}"#,
                                        #"{"type":"item.updated","item":{"id":"1","type":"todo_list","items":[{"text":"A","completed":true}]}}"#]), ["A:done"])
    }
}
