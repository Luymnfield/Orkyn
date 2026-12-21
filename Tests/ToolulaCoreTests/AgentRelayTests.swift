import Foundation
import XCTest
@testable import ToolulaCore

final class AgentRelayTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var layout: CorePathLayout { CorePathLayout(root: root.appendingPathComponent("orkyn")) }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    func testOrderSkipsCurrentAndMissingCLIs() {
        var relay = AgentRelay()
        XCTAssertNil(relay.next(after: .claude, installed: { _ in true }), "Off by default")
        relay.enabled = true
        relay.order = [.claude, .codex, .gemini]
        XCTAssertEqual(relay.next(after: .claude, installed: { _ in true }), .codex)
        XCTAssertEqual(relay.next(after: .codex, installed: { _ in true }), .gemini)
        XCTAssertEqual(relay.next(after: .gemini, installed: { _ in true }), .claude)
        XCTAssertEqual(relay.next(after: .claude, installed: { $0 == .gemini }), .gemini)
        XCTAssertNil(relay.next(after: .claude, installed: { $0 == .claude }))
        let marker = AgentRelay.marker(.gemini, session: UUID())
        XCTAssertEqual(AgentRelay.relayed(marker)?.0, .gemini)
        XCTAssertNil(AgentRelay.relayed(AgentEntry(.interrupted, detail: "omitted")))
        XCTAssertTrue(AgentRelay.geminiExhausted("Quota exceeded for quota metric 'Gemini 2.5 Pro Requests'"))
        XCTAssertTrue(AgentRelay.geminiExhausted("[429] RESOURCE_EXHAUSTED"))
        XCTAssertFalse(AgentRelay.geminiExhausted("Network error"))
    }

    func testModelFlagsPerCLI() {
        XCTAssertEqual(NativeAgent.claude.arguments(resuming: nil, model: "haiku").suffix(2), ["--model", "haiku"])
        XCTAssertEqual(NativeAgent.gemini.arguments(resuming: nil, interactive: true, model: "flash").suffix(2), ["--model", "flash"])
        XCTAssertEqual(NativeAgent.codex.arguments(resuming: nil, model: "gpt-6-luna").prefix(3), ["exec", "--model", "gpt-6-luna"])
        XCTAssertEqual(NativeAgent.codex.arguments(resuming: nil, interactive: true, model: "x"), ["app-server", "--listen", "stdio://"],
                       "Codex takes the model in the protocol")
        XCTAssertFalse(NativeAgent.claude.arguments(resuming: nil, model: "--dangerously-skip-permissions").contains("--model"),
                       "A flag is never accepted as a model name")
        XCTAssertEqual(NativeAgent.claude.terminalArguments(resuming: UUID(), model: "opus").suffix(2), ["--model", "opus"])
    }

    func testModelIsSavedPerSessionAndValidated() throws {
        let db = try ToolulaDatabase(layout: layout)
        let project = root.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let added = try WorkspaceManager(store: db, layout: layout).addProject(path: project.path, kind: .folder)
        let tree = try XCTUnwrap(db.listWorktrees(projectId: added.id).first)
        let session = AgentSession(worktreeId: tree.id, provider: .claude)
        try db.saveAgentSession(session)
        let runtime = AgentRuntime(store: db)
        var saved = try runtime.setModel(" haiku ", for: session)
        XCTAssertEqual(try db.agentSession(id: session.id, worktreeId: tree.id)?.model, "haiku")
        XCTAssertThrowsError(try runtime.setModel("-x", for: saved))
        XCTAssertThrowsError(try runtime.setModel("a\nb", for: saved))
        saved = try runtime.setModel("", for: saved)
        XCTAssertNil(saved.model)
    }

    func testGeminiProfilesEnvironmentAndRotation() throws {
        let profiles = GeminiProfiles(layout: layout)
        XCTAssertEqual(profiles.active(), "default")
        XCTAssertThrowsError(try profiles.register("Bad Name"))
        try profiles.register("work")
        try profiles.register("home")
        XCTAssertEqual(profiles.names(), ["home", "work"])
        try profiles.select("work")
        XCTAssertEqual(profiles.choose(), "work")
        try profiles.markExhausted("work")
        XCTAssertEqual(profiles.choose(), "default")
        try profiles.markExhausted("default")
        XCTAssertEqual(profiles.choose(), "home")
        XCTAssertNil(profiles.next(excluding: ["home"]))
        XCTAssertThrowsError(try profiles.remove("work"), "The selected account cannot be removed")
        let env = GeminiProfiles.environment(for: "/h", inheriting: ["GEMINI_API_KEY": "k", "PATH": "/bin"])
        XCTAssertEqual(env["GEMINI_CLI_HOME"], "/h")
        XCTAssertNil(env["GEMINI_API_KEY"])
        XCTAssertEqual(env["PATH"], "/bin")
        let script = try String(contentsOf: profiles.signInScript("home", executable: "/opt/gemini's/gemini"), encoding: .utf8)
        XCTAssertTrue(script.contains("GEMINI_CLI_HOME="))
        XCTAssertTrue(script.contains(#"'/opt/gemini'\''s/gemini'"#))
    }

    // MARK: - Background Bots

    private func bot(_ runner: AgentRunnerKind, scripts: [String: String]) throws -> (BotRuntime, BotRecord, ToolulaDatabase) {
        let db = try ToolulaDatabase(layout: layout)
        let project = root.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let added = try WorkspaceManager(store: db, layout: layout).addProject(path: project.path, kind: .folder)
        let bin = root.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        for (name, body) in scripts {
            try ("#!/bin/sh\n" + body).write(to: bin.appendingPathComponent(name), atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: bin.appendingPathComponent(name).path)
        }
        let record = BotRecord(name: "Builder", role: "Test", preamble: "x", projectId: added.id, runner: runner, workspaceMode: .mainCheckout)
        try db.upsertBot(record)
        return (BotRuntime(store: db, layout: layout, paths: [bin.path, "/usr/bin", "/bin"]), record, db)
    }

    func testGeminiBotMovesToNextLoginOnQuota() throws {
        let profiles = GeminiProfiles(layout: layout)
        try profiles.register("spare")
        let (runtime, record, _) = try bot(.gemini, scripts: ["gemini": """
        if [ -z "${GEMINI_CLI_HOME:-}" ]; then echo "Quota exceeded for quota metric" >&2; exit 1; fi
        printf '%s\\n' "$GEMINI_CLI_HOME" "$@" > \(root.path)/args
        echo done
        """])
        _ = try runtime.enqueue(bot: record.id, prompt: "write docs")
        XCTAssertEqual(try runtime.runNext()?.status, .completed)
        let args = try String(contentsOf: root.appendingPathComponent("args"), encoding: .utf8)
        XCTAssertTrue(args.hasPrefix(try XCTUnwrap(profiles.home(for: "spare")).path))
        XCTAssertTrue(args.contains("write docs"), "The brief carries the request")
        XCTAssertEqual(profiles.choose(), "spare", "The empty login waits before it is chosen again")
    }

    func testCodexBotRelaysToClaudeWhenAllIdentitiesAreOut() throws {
        var relay = AgentRelay()
        relay.enabled = true
        try relay.save(layout)
        let system = root.appendingPathComponent("system-codex")
        setenv("CODEX_HOME", system.path, 1)
        defer { unsetenv("CODEX_HOME") }
        let limited = #"{"type":"event_msg","payload":{"type":"task_complete","error":{"codex_error_info":"usage_limit_exceeded"}}}"#
        let (runtime, record, db) = try bot(.codex, scripts: [
            "codex": """
            mkdir -p "$CODEX_HOME/sessions/2026/12/21"
            echo '\(limited)' > "$CODEX_HOME/sessions/2026/12/21/rollout-2026-12-21T10-00-00-\(UUID().uuidString.lowercased()).jsonl"
            exit 1
            """,
            "claude": """
            printf '%s\\n' "$@" > \(root.path)/args
            echo relayed
            """,
        ])
        _ = try runtime.enqueue(bot: record.id, prompt: "ship it")
        let run = try XCTUnwrap(runtime.runNext())
        XCTAssertEqual(run.status, .completed)
        let args = try String(contentsOf: root.appendingPathComponent("args"), encoding: .utf8)
        XCTAssertTrue(args.hasPrefix("-p\n"))
        XCTAssertTrue(args.contains("ship it"))
        XCTAssertTrue(try XCTUnwrap(db.getBot(selector: record.id)).memoryJournal.contains("Codex → Claude Code"))

        // Off: the run fails with the quota message instead.
        relay.enabled = false
        try relay.save(layout)
        _ = try runtime.enqueue(bot: record.id, prompt: "again")
        let failed = try XCTUnwrap(runtime.runNext())
        XCTAssertEqual(failed.status, .failed)
        XCTAssertTrue(failed.summary.contains("Codex"))
    }
}
