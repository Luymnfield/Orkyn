import Foundation
import XCTest
@testable import ToolulaCore

final class ClaudeAccountsTests: XCTestCase {
    final class MemoryVault: ClaudeVault, @unchecked Sendable {
        private var values: [UUID: String] = [:]
        func add(_ secret: String, id: UUID) { values[id] = secret }
        func remove(_ id: UUID) { values.removeValue(forKey: id) }
        func read(_ id: UUID) throws -> String { try XCTUnwrap(values[id]) }
    }

    private let layout = CorePathLayout(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    private let vault = MemoryVault()
    private var db: ToolulaDatabase!
    private var pool: ClaudeAccounts!
    private var tree: WorktreeRecord!
    override func setUpWithError() throws {
        db = try ToolulaDatabase(layout: layout)
        let project = try WorkspaceManager(store: db, layout: layout).addProject(path: layout.root.path, kind: .folder)
        tree = try XCTUnwrap(db.listWorktrees(projectId: project.id).first)
        pool = ClaudeAccounts(db, vault: vault)
        try pool.add(label: "One", kind: .api, secret: "first-fixture")
        try pool.add(label: "Two", kind: .api, secret: "second-fixture")
        try pool.add(label: "Three", kind: .api, secret: "third-fixture")
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: layout.root) }

    func testOptInKeyIsolationAndPersistentRecovery() throws {
        XCTAssertThrowsError(try pool.add(label: "unsupported", kind: .login, secret: "test"))
        try db.db.run("UPDATE claude_accounts SET kind='login' WHERE label='Two'")
        XCTAssertTrue(try pool.candidates().isEmpty)
        var policy = try pool.routing()
        policy.managed = true
        policy.cloud = true
        try pool.save(policy)
        let items = try pool.list()
        XCTAssertThrowsError(try pool.candidates(), "An upgrade must never silently bill an alternate key")
        try pool.enable(items[1].id, false)
        XCTAssertEqual(try pool.candidates(), [items[0]])
        try pool.setDepleted(items[0].id, true)
        XCTAssertThrowsError(try pool.candidates())
        policy.automatic = true
        try pool.save(policy)
        let other = ClaudeAccounts(try ToolulaDatabase(layout: layout), vault: vault)
        XCTAssertEqual(try other.candidates().map(\.label), ["Three"])
        XCTAssertEqual(try other.candidates(cloud: true).map(\.label), ["Three"])
        XCTAssertThrowsError(try pool.credential(for: items[1], cloud: true))
        try other.setDepleted(items[0].id, false)
        XCTAssertEqual(try pool.candidates().first?.label, "One")
        try pool.prefer(items[2].id)
        XCTAssertEqual(try pool.candidates().first?.label, "Three")
        try pool.enable(items[2].id, false)
        try pool.remove(items[0].id)
        XCTAssertThrowsError(try pool.candidates(cloud: true))
        XCTAssertThrowsError(try pool.candidates())
        try pool.enable(items[2].id, true)
        XCTAssertThrowsError(try pool.add(label: "TWO", kind: .api, secret: "test"))
        var env = ["ANTHROPIC_AUTH_TOKEN": "unrelated", "ANTHROPIC_API_KEY": "unrelated", "ANTHROPIC_BASE_URL": "http://example.org"]
        ClaudeAccounts.merge(try pool.terminalEnvironment(), into: &env)
        XCTAssertNil(env["ANTHROPIC_AUTH_TOKEN"])
        XCTAssertEqual(env["ANTHROPIC_API_KEY"], "third-fixture")
        XCTAssertNil(env["CLAUDE_CODE_OAUTH_TOKEN"])
        XCTAssertEqual(env["ANTHROPIC_BASE_URL"], "https://api.anthropic.com")
    }

    private let rejected = #"{"type":"result","is_error":true,"result":"Credit balance is too low","usage":{"input_tokens":0,"output_tokens":0}}"#
    private func run(_ script: String, automatic: Bool = true, waiting: Bool = false) async throws -> AgentSession {
        var policy = try pool.routing()
        policy.managed = true
        policy.automatic = automatic
        try pool.save(policy)
        let binary = layout.root.appendingPathComponent("fixture")
        let code = """
        #!/bin/sh
        set -eu
        read -r line
        if [ "${ANTHROPIC_API_KEY:-}" = first-fixture ]; then echo A >> launches
        elif [ "${ANTHROPIC_API_KEY:-}" = second-fixture ]; then echo B >> launches
        elif [ "${ANTHROPIC_API_KEY:-}" = third-fixture ]; then echo C >> launches
        else exit 2; fi
        \(script)
        """
        try code.write(to: binary, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        let session = AgentSession(worktreeId: tree.id, provider: .claude)
        let runtime = AgentRuntime(store: db, vault: vault)
        _ = try runtime.submit(session, prompt: "demo", launch: {})
        try await runtime.drain(executable: binary.path)
        XCTAssertEqual(try runtime.active().map(\.state), waiting ? [.waitingCredit] : [])
        return try XCTUnwrap(db.agentSession(id: session.id, worktreeId: tree.id))
    }

    private var launches: String { (try? String(contentsOf: layout.root.appendingPathComponent("launches"))) ?? "" }

    func testCreditRejectionUsesNextAccountOnceWithoutDuplicatingMessages() async throws {
        let remote = UUID()
        let result = try await run("""
        if [ "${ANTHROPIC_API_KEY:-}" = first-fixture ]; then
          echo '{"type":"system","subtype":"init","session_id":"\(UUID())"}'
          echo '{"type":"assistant","error":"billing_error","message":{"model":"<synthetic>","content":[{"type":"text","text":"Credit balance is too low"}]}}'
          echo '\(rejected)'
          exit 1
        fi
        echo '{"type":"system","subtype":"init","session_id":"\(remote)"}'
        echo '{"type":"result","is_error":false,"result":"ok"}'
        """)
        XCTAssertEqual(launches, "A\nB\n")
        XCTAssertEqual(result.entries.map(\.text), ["demo", "ok"])
        XCTAssertEqual(result.remoteID, remote)
        XCTAssertEqual(result.claudeAccount, "Two")
        XCTAssertEqual(try pool.candidates().first?.label, "Two")
        let json = String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
        XCTAssertFalse(json.contains("fixture"))
    }

    func testExhaustionParksAndResumesSameTurnAfterRestart() async throws {
        let session = try await run("""
        if [ ! -f funded ]; then echo '\(rejected)'; exit 1; fi
        echo '{"type":"system","subtype":"init","session_id":"\(UUID())"}'
        echo '{"type":"result","is_error":false,"result":"ok"}'
        """, waiting: true)
        XCTAssertTrue(session.busy)
        XCTAssertEqual(session.entries.map(\.text), ["demo"])
        XCTAssertThrowsError(try pool.candidates())
        let runtime = AgentRuntime(store: try ToolulaDatabase(layout: layout), vault: vault)
        let binary = layout.root.appendingPathComponent("fixture").path
        try await runtime.drain(executable: binary)
        XCTAssertEqual(launches, "A\nB\nC\n")
        try Data().write(to: layout.root.appendingPathComponent("funded"))
        try db.db.run("UPDATE claude_accounts SET retry_at=0 WHERE label='Two'")
        try await runtime.drain(executable: binary)
        try await runtime.drain(executable: binary)
        XCTAssertEqual(launches, "A\nB\nC\nB\n")
        XCTAssertTrue(try runtime.active().isEmpty)
        XCTAssertEqual(try db.agentSession(id: session.id, worktreeId: tree.id)?.entries.map(\.text), ["demo", "ok"])
        XCTAssertEqual(try pool.candidates().map(\.label), ["Two"])
    }

    /// Every key is out. With relay on, the work continues in the next CLI instead of waiting for credit.
    func testExhaustionRelaysToNextAssistantWhenEnabled() async throws {
        var relay = AgentRelay()
        relay.enabled = true
        relay.order = [.claude, .codex, .gemini]
        try relay.save(layout)
        let session = try await run("""
        echo '{"type":"system","subtype":"init","session_id":"\(UUID())"}'
        echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t","name":"Edit","input":{"file_path":"a.swift"}}]}}'
        echo '{"type":"result","is_error":true,"result":"Credit balance is too low","usage":{"input_tokens":5,"output_tokens":5}}'
        exit 1
        """)
        XCTAssertEqual(launches, "A\nB\nC\n")
        let marker = try XCTUnwrap(session.entries.last)
        let (agent, id) = try XCTUnwrap(AgentRelay.relayed(marker))
        XCTAssertEqual(agent, .codex)
        XCTAssertFalse(session.entries.contains { $0.kind == .failure })
        XCTAssertFalse(session.busy)
        let next = try XCTUnwrap(db.agentSession(id: id, worktreeId: tree.id))
        XCTAssertEqual(next.provider, .codex)
        let brief = try XCTUnwrap(next.entries.first { $0.kind == .user }).text
        XCTAssertTrue(brief.contains("demo"), "The brief carries the original request")
        XCTAssertTrue(brief.contains("a.swift"), "and the files already edited")
    }

    func testCancellationAndOptOutWhileWaiting() async throws {
        let session = try await run("echo '\(rejected)'\nexit 1", waiting: true)
        let runtime = AgentRuntime(store: db, vault: vault)
        var policy = try pool.routing()
        policy.managed = false
        try pool.save(policy)
        try pool.setDepleted(pool.list()[0].id, false)
        try await runtime.drain(executable: layout.root.appendingPathComponent("fixture").path)
        XCTAssertEqual(try runtime.active().first?.state, .waitingCredit)
        try runtime.cancel(session.id)
        policy.managed = true
        try pool.save(policy)
        try await runtime.drain(executable: layout.root.appendingPathComponent("fixture").path)
        XCTAssertTrue(try runtime.active().isEmpty)
        XCTAssertEqual(launches, "A\nB\nC\n")
    }

    func testNoReplayAfterToolOrWhenOptedOut() async throws {
        let result = try await run("""
        echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"a","name":"Edit"}]}}'
        echo '\(rejected)'
        exit 1
        """)
        XCTAssertEqual(result.entries.map(\.kind), [.user, .tool, .failure])
        XCTAssertEqual(launches, "A\n")
        // Without a session ID there is nothing to resume. The key is still known to be empty.
        XCTAssertEqual(try pool.list().first?.depleted, true)
        try pool.setDepleted(pool.list()[0].id, false)
        _ = try await run("echo '\(rejected)'\nexit 1", automatic: false)
        XCTAssertEqual(launches, "A\nA\n")
    }

    private func drained(_ remote: UUID) -> String {
        """
        echo '{"type":"system","subtype":"init","session_id":"\(remote)"}'
        echo '{"type":"assistant","session_id":"\(remote)","message":{"content":[{"type":"tool_use","id":"t1","name":"Edit"}]}}'
        echo '{"type":"result","session_id":"\(remote)","is_error":true,"result":"Credit balance is too low","usage":{"input_tokens":9,"output_tokens":4}}'
        exit 1
        """
    }

    /// A key runs out after a tool call. The next key resumes the same session instead of starting over.
    func testMidTurnExhaustionContinuesSameSessionWithNextAccount() async throws {
        let remote = UUID()
        let result = try await run("""
        if [ "${ANTHROPIC_API_KEY:-}" = first-fixture ]; then
        \(drained(remote))
        fi
        echo "$*" > args
        echo "$line" > prompt
        echo '{"type":"system","subtype":"init","session_id":"\(remote)"}'
        echo '{"type":"result","is_error":false,"result":"finished"}'
        """)
        XCTAssertEqual(launches, "A\nB\n")
        XCTAssertEqual(result.entries.map(\.kind), [.user, .tool, .assistant])
        XCTAssertEqual(result.entries.last?.text, "finished")
        XCTAssertEqual(result.remoteID, remote)
        XCTAssertEqual(result.claudeAccount, "Two")
        let args = try String(contentsOf: layout.root.appendingPathComponent("args"), encoding: .utf8)
        XCTAssertTrue(args.contains("--resume \(remote.uuidString.lowercased())"))
        let prompt = try String(contentsOf: layout.root.appendingPathComponent("prompt"), encoding: .utf8)
        XCTAssertTrue(prompt.contains("切换账号"))
        XCTAssertEqual(try pool.list().first?.depleted, true)
    }

    /// Every key runs out mid-turn. Progress stays, and a follow-up turn resumes the session once credit returns.
    func testMidTurnExhaustionOfAllAccountsParksContinuation() async throws {
        let remote = UUID()
        let session = try await run("""
        if [ ! -f funded ]; then
        \(drained(remote))
        fi
        echo "$*" > args
        echo '{"type":"system","subtype":"init","session_id":"\(remote)"}'
        echo '{"type":"result","is_error":false,"result":"finished"}'
        """, waiting: true)
        XCTAssertEqual(launches, "A\nB\nC\n")
        // Each key did one tool call before running out. All of that progress is kept.
        XCTAssertEqual(session.entries.map(\.kind), [.user, .tool, .tool, .tool, .user])
        XCTAssertEqual(session.entries.last?.text, ClaudeAccounts.continuation)
        try Data().write(to: layout.root.appendingPathComponent("funded"))
        try pool.setDepleted(pool.list()[1].id, false)
        let runtime = AgentRuntime(store: try ToolulaDatabase(layout: layout), vault: vault)
        try await runtime.drain(executable: layout.root.appendingPathComponent("fixture").path)
        XCTAssertTrue(try runtime.active().isEmpty)
        XCTAssertEqual(launches, "A\nB\nC\nB\n")
        let done = try XCTUnwrap(db.agentSession(id: session.id, worktreeId: tree.id))
        XCTAssertEqual(done.entries.map(\.kind), [.user, .tool, .tool, .tool, .user, .assistant])
        XCTAssertFalse(done.busy)
        let args = try String(contentsOf: layout.root.appendingPathComponent("args"), encoding: .utf8)
        XCTAssertTrue(args.contains("--resume \(remote.uuidString.lowercased())"))
    }

    func testClaudeBotContinuesSessionAfterMidRunExhaustion() throws {
        let remote = UUID()
        let path = layout.root.appendingPathComponent("claude")
        let fixture = """
        #!/bin/sh
        set -eu
        if [ "${ANTHROPIC_API_KEY:-}" = first-fixture ]; then
          echo A >> launches
        \(drained(remote))
        fi
        echo B >> launches
        echo "$*" > args
        echo '{"type":"result","is_error":false,"result":"completed"}'
        """
        try fixture.write(to: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path)
        var policy = try pool.routing()
        policy.managed = true
        policy.automatic = true
        try pool.save(policy)
        let bot = BotRecord(name: "Check", role: "Test", preamble: "Verify", projectId: tree.projectId,
                            runner: .claudeCode, workspaceMode: .mainCheckout)
        try db.upsertBot(bot)
        let runtime = BotRuntime(store: db, layout: layout, paths: [layout.root.path], vault: vault)
        _ = try runtime.enqueue(bot: bot.id, prompt: "demo")
        XCTAssertEqual(try runtime.runNext()?.status, .completed)
        XCTAssertEqual(launches, "A\nB\n")
        let args = try String(contentsOf: layout.root.appendingPathComponent("args"), encoding: .utf8)
        XCTAssertTrue(args.hasPrefix("--resume \(remote.uuidString.lowercased()) -p "))
        XCTAssertTrue(args.contains("切换账号"))
    }

    func testClaudeBotRetriesOnlyInitialRejectionAndKeepsOneResult() throws {
        let path = layout.root.appendingPathComponent("claude")
        let fixture = """
        #!/bin/sh
        set -eu
        if [ "${ANTHROPIC_API_KEY:-}" = first-fixture ]; then
          echo A >> launches
          echo '\(rejected)'
          exit 1
        fi
        echo B >> launches
        echo '{"type":"result","is_error":false,"result":"completed"}'
        """
        try fixture.write(to: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path)
        var policy = try pool.routing()
        policy.managed = true
        policy.automatic = true
        try pool.save(policy)
        let bot = BotRecord(name: "Check", role: "Test", preamble: "Verify", projectId: tree.projectId,
                            runner: .claudeCode, workspaceMode: .mainCheckout)
        try db.upsertBot(bot)
        let runtime = BotRuntime(store: db, layout: layout, paths: [layout.root.path], vault: vault)
        let job = try runtime.enqueue(bot: bot.id, prompt: "demo")
        let result = try XCTUnwrap(runtime.runNext())
        XCTAssertEqual(result.id, job.id)
        XCTAssertEqual(result.status, .completed)
        XCTAssertEqual(result.summary, "completed")
        XCTAssertEqual(launches, "A\nB\n")
        XCTAssertNil(try runtime.runNext())
        for item in try pool.list() { try pool.setDepleted(item.id, true) }
        let parked = try runtime.enqueue(bot: bot.id, prompt: "again")
        XCTAssertEqual(try runtime.runNext()?.status, .queued)
        XCTAssertNil(try runtime.runNext())
        XCTAssertFalse(try runtime.hasPendingWork())
        try pool.setDepleted(pool.list()[1].id, false)
        XCTAssertTrue(try runtime.hasQueuedWork())
        XCTAssertEqual(try runtime.runNext()?.id, parked.id)
        XCTAssertEqual(try db.botRun(id: parked.id)?.status, .completed)
        XCTAssertEqual(launches, "A\nB\nB\n")
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: layout.logs.path).isEmpty)
    }

    func testResumedThreadUsesCostDeltaAndRejectsNewCharges() throws {
        var session = AgentSession(worktreeId: tree.id, provider: .claude)
        var first = AgentTurn(), second = AgentTurn()
        try first.apply(.usage(FleetUsage(tokens: 2, bytes: 0, reportedUSD: 0.25)), to: &session)
        try second.apply(.usage(FleetUsage(tokens: 1, bytes: 0, reportedUSD: 0.75)), to: &session)
        XCTAssertEqual(second.usage?.reportedUSD, 0.5)
        for total in [0.75, 0.76] {
            var billing = ClaudeBilling(previousUSD: try XCTUnwrap(session.claudeThreadUSD))
            let frame = "{\"total_cost_usd\":\(total)," + rejected.dropFirst()
            billing.inspect(Data(frame.utf8))
            XCTAssertEqual(billing.retryable, total == 0.75)
        }
    }

    func testRejectsRateLimitsMalformedAndPositiveUsage() {
        let body = #"{"error":{"type":"billing_error","message":"Your credit balance is too low to access the Anthropic API."}}"#
        XCTAssertTrue(ClaudeAccounts.insufficient(status: 400, body: body))
        XCTAssertTrue(ClaudeAccounts.insufficient(status: 402, body: body))
        for status in [401,403,429,500] { XCTAssertFalse(ClaudeAccounts.insufficient(status: status, body: body)) }
        for frame in ["invalid", #"{"type":"control_request"}"#, #"{"type":"stream_event"}"#,
                      #"{"type":"assistant","message":{"content":[]}}"#] {
            var billing = ClaudeBilling()
            billing.inspect(Data(frame.utf8))
            billing.inspect(Data(rejected.utf8))
            XCTAssertFalse(billing.retryable)
        }
        var billing = ClaudeBilling()
        billing.inspect(Data(rejected.replacingOccurrences(of: ":0", with: ":1").utf8))
        XCTAssertFalse(billing.retryable)
    }

    private final class FixedQuota: QuotaSource, @unchecked Sendable {
        var value: [QuotaReading] = []
        func readings() -> [QuotaReading] { value }
    }

    /// The default login is over its 5-hour limit. With switching on, the octopus moves runs to Settings accounts.
    func testOctopusWaitsForDefaultLoginWithoutUsingManagedAccounts() throws {
        let script = layout.root.appendingPathComponent("claude")
        try """
        #!/bin/sh
        echo "${ANTHROPIC_API_KEY:-}${CLAUDE_CODE_OAUTH_TOKEN:-}" >> \(layout.root.path)/used
        echo '{"type":"result","is_error":false,"result":"done"}'
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let used = { (try? String(contentsOf: self.layout.root.appendingPathComponent("used"), encoding: .utf8)) ?? "" }
        let quota = FixedQuota()
        let now = Date()
        quota.value = [QuotaReading(key: "local|claude|default|session", label: "Claude 5h Session", usedPercent: 92,
                                    windowMinutes: 300, recordedAt: Int64(now.timeIntervalSince1970 * 1000),
                                    resetsAt: Int64((now.timeIntervalSince1970 + 3600) * 1000))]
        let bot = BotRecord(name: "Night", role: "Test", preamble: "Verify", projectId: tree.projectId,
                            runner: .claudeCode, workspaceMode: .mainCheckout)
        try db.upsertBot(bot)
        let octopus = BotRecord(name: "Keeper", role: "", preamble: "", runner: .pelorusLocal, species: .octopus)
        try db.upsertBot(octopus)
        let runtime = BotRuntime(store: db, layout: layout, paths: [layout.root.path, "/bin", "/usr/bin"], vault: vault, quota: quota)
        try pool.setDepleted(pool.list()[0].id, true)

        // Switching off: the scheduled run waits.
        try db.savePodSettings(QuotaPolicy.standard, bot: octopus.id)
        let waiting = try runtime.enqueue(bot: bot.id, reason: "cron")
        XCTAssertNil(try runtime.runNext())

        XCTAssertFalse(try pool.routing().managed)
        XCTAssertEqual(used(), "")
        quota.value[0].usedPercent = 20
        XCTAssertEqual(try runtime.runNext()?.id, waiting.id)
        XCTAssertEqual(used(), "\n")

        // Managed routing already uses Settings accounts, so the default login's quota holds nothing.
        quota.value[0].usedPercent = 99
        var routing = try pool.routing()
        routing.managed = true
        routing.automatic = true
        try pool.save(routing)
        try db.savePodSettings(QuotaPolicy.standard, bot: octopus.id)
        _ = try runtime.enqueue(bot: bot.id, reason: "cron")
        XCTAssertEqual(try runtime.runNext()?.status, .completed)
        XCTAssertEqual(try db.quotaHolds(), [])
    }
}
