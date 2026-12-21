import Foundation
import XCTest
@testable import ToolulaCore

final class CodexSwitchingTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var layout: CorePathLayout { CorePathLayout(root: root.appendingPathComponent("orkyn")) }
    private var system: URL { root.appendingPathComponent("system-codex") }
    private var profiles: BotProfiles { BotProfiles(layout: layout, defaultHome: system) }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func register(_ name: String) throws -> URL {
        let home = layout.root.appendingPathComponent("BotProfiles/\(name)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try Data().write(to: home.appendingPathComponent(".registered"))
        return home
    }

    private func event(_ payload: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: ["timestamp": "2026-12-21T10:00:00Z", "type": "event_msg", "payload": payload]), as: UTF8.self)
    }

    private func tokens(_ input: Int, used: Double = 10, resets: Double? = nil) -> String {
        var window: [String: Any] = ["used_percent": used, "window_minutes": 300]
        window["resets_at"] = resets ?? Date().addingTimeInterval(3600).timeIntervalSince1970
        return event(["type": "token_count", "info": ["last_token_usage": ["input_tokens": input]],
                      "rate_limits": ["primary": window]])
    }

    private let limited = #"{"type":"event_msg","payload":{"type":"task_complete","error":{"message":"You've hit your usage limit.","codex_error_info":"usage_limit_exceeded"}}}"#
    private let finished = #"{"type":"event_msg","payload":{"type":"task_complete","last_agent_message":"ok"}}"#

    @discardableResult
    private func rollout(_ home: URL, thread: UUID = UUID(), _ lines: [String]) throws -> URL {
        let dir = home.appendingPathComponent("sessions/2026/12/21")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("rollout-2026-12-21T10-00-00-\(thread.uuidString.lowercased()).jsonl")
        try (lines.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
        return file
    }

    func testInspectReadsNewestTurnContextAndThread() throws {
        let thread = UUID()
        let file = try rollout(system, thread: thread, [tokens(1_000), limited, tokens(88_715, used: 100), limited])
        var state = CodexRollouts.inspect(file)
        XCTAssertEqual(state.thread, thread)
        XCTAssertTrue(state.limited)
        XCTAssertEqual(state.context, 88_715)
        XCTAssertNotNil(state.resetsAt)
        try rollout(system, thread: thread, [limited, tokens(2_000), finished])
        state = CodexRollouts.inspect(file)
        XCTAssertFalse(state.limited, "A later successful turn clears an older limit")
        XCTAssertEqual(CodexRollouts.find(thread, in: system)?.resolvingSymlinksInPath(), file.resolvingSymlinksInPath())
    }

    func testTransferClonesIntoSamePathAndLeavesSource() throws {
        let target = try register("b")
        let file = try rollout(system, [tokens(10)])
        let original = try Data(contentsOf: file)
        let copy = try CodexRollouts.transfer(file, from: system, to: target)
        XCTAssertEqual(copy.resolvingSymlinksInPath().path,
                       target.appendingPathComponent("sessions/2026/12/21/" + file.lastPathComponent).resolvingSymlinksInPath().path)
        XCTAssertEqual(try Data(contentsOf: copy), original)
        try "more\n".write(to: copy, atomically: true, encoding: .utf8)
        XCTAssertEqual(try Data(contentsOf: file), original)
        XCTAssertThrowsError(try CodexRollouts.transfer(file, from: target, to: system))
        // A shared sessions folder needs no copy.
        let shared = try register("shared")
        try FileManager.default.createSymbolicLink(at: shared.appendingPathComponent("sessions"),
                                                   withDestinationURL: system.appendingPathComponent("sessions"))
        XCTAssertEqual(try CodexRollouts.transfer(file, from: system, to: shared).resolvingSymlinksInPath(), file.resolvingSymlinksInPath())
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testChoosePrefersSelectedThenKnownGoodThenUnknown() throws {
        let a = try register("a"), b = try register("b")
        _ = try register("c")
        var settings = CodexSwitching()
        XCTAssertEqual(try profiles.choose(), "default", "Switching is off by default")
        try rollout(system, [tokens(1, used: 95)])
        XCTAssertEqual(try profiles.choose(), "default")
        settings.enabled = true
        try profiles.saveSwitching(settings)
        try rollout(a, [tokens(1, used: 92)])
        try rollout(b, [tokens(1, used: 20)])
        XCTAssertEqual(try profiles.choose(), "b", "Known quota beats an unknown identity")
        try profiles.markExhausted("b", until: Date().addingTimeInterval(600))
        XCTAssertEqual(try profiles.choose(), "c", "Unknown is still better than over the limit")
        XCTAssertNil(profiles.next(excluding: ["default", "a", "b", "c"]))
        try rollout(system, [tokens(1, used: 30)])
        XCTAssertEqual(try profiles.choose(), "default")
        try profiles.select("a")
        XCTAssertEqual(try profiles.choose(), "default", "Over-limit selection falls through to the next with quota")
        XCTAssertEqual(try profiles.choose(current: "c"), "c", "A thread stays where it lives while that identity is usable")
    }

    // MARK: - Background Bot

    private func botRun(context: Int, rejectResume: Bool = false) throws -> (BotRunRecord, URL, String) {
        let db = try ToolulaDatabase(layout: layout)
        let project = root.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let added = try WorkspaceManager(store: db, layout: layout).addProject(path: project.path, kind: .folder)
        let b = try register("b")
        var settings = CodexSwitching()
        settings.enabled = true
        try profiles.saveSwitching(settings)
        let thread = UUID()
        let bin = root.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let dir = "$CODEX_HOME/sessions/2026/12/21"
        let script = """
        #!/bin/sh
        if [ "$CODEX_HOME" = "\(system.path)" ]; then
          mkdir -p \(dir)
          cat > \(dir)/rollout-2026-12-21T10-00-00-\(thread.uuidString.lowercased()).jsonl <<'JSON'
        \(tokens(context))
        \(limited)
        JSON
          echo "You've hit your usage limit." >&2
          exit 1
        fi
        if [ "\(rejectResume)" = true ] && [ "$2" = resume ]; then echo "thread belongs to another account" >&2; exit 1; fi
        printf '%s\\n' "$@" > \(root.path)/args
        echo done
        """
        try script.write(to: bin.appendingPathComponent("codex"), atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: bin.appendingPathComponent("codex").path)
        let bot = BotRecord(name: "Builder", role: "Test", preamble: "x", projectId: added.id, runner: .codex, workspaceMode: .mainCheckout)
        try db.upsertBot(bot)
        setenv("CODEX_HOME", system.path, 1)
        defer { unsetenv("CODEX_HOME") }
        let runtime = BotRuntime(store: db, layout: layout, paths: [bin.path, "/usr/bin", "/bin"])
        _ = try runtime.enqueue(bot: bot.id, prompt: "build the thing")
        let run = try XCTUnwrap(runtime.runNext())
        let args = (try? String(contentsOf: root.appendingPathComponent("args"), encoding: .utf8)) ?? ""
        _ = b
        return (run, root.appendingPathComponent("orkyn/BotProfiles/b/sessions/2026/12/21/rollout-2026-12-21T10-00-00-\(thread.uuidString.lowercased()).jsonl"), args + "|" + thread.uuidString.lowercased())
    }

    func testBotResumesSmallThreadOnNextIdentity() throws {
        let (run, copied, output) = try botRun(context: 8_000)
        let parts = output.components(separatedBy: "|")
        XCTAssertEqual(run.status, .completed)
        XCTAssertEqual(Array(parts[0].split(separator: "\n").prefix(3)), ["exec", "resume", Substring(parts[1])])
        XCTAssertTrue(parts[0].contains("切换账号"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: copied.path), "The thread was cloned into the next home")
    }

    func testBotFallsBackToBriefWhenNextIdentityCannotResume() throws {
        let (run, copied, output) = try botRun(context: 8_000, rejectResume: true)
        let args = output.components(separatedBy: "|")[0]
        XCTAssertEqual(run.status, .completed)
        XCTAssertTrue(args.hasPrefix("exec\n"))
        XCTAssertFalse(args.contains("resume"))
        XCTAssertTrue(args.contains("build the thing"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: copied.path))
    }

    func testBotHandsOffLargeThreadWithBrief() throws {
        let (run, copied, output) = try botRun(context: 120_000)
        let args = output.components(separatedBy: "|")[0]
        XCTAssertEqual(run.status, .completed)
        XCTAssertTrue(args.hasPrefix("exec\n"))
        XCTAssertFalse(args.contains("resume"))
        XCTAssertTrue(args.contains("build the thing"), "The brief carries the original request")
        XCTAssertFalse(FileManager.default.fileExists(atPath: copied.path), "A large thread is not replayed")
    }
}
