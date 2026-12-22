import XCTest
@testable import ToolulaAI
@testable import ToolulaCore

/// Real turns through the same store, helper and signal the chat window uses.
/// Opt in with ORKYN_LATENCY_DIR (go files in, times out), ORKYN_HELPER (built toolula) and an isolated TOOLULA_TEST_HOME.
final class AgentLatencyTests: XCTestCase {
    @MainActor func testTurns() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let dir = env["ORKYN_LATENCY_DIR"], let helper = env["ORKYN_HELPER"], let folder = env["ORKYN_LATENCY_FOLDER"],
              !(env["TOOLULA_TEST_HOME"] ?? "").isEmpty else { return }
        let db = try XCTUnwrap(CoreBridge.shared.database), wb = WorkbenchState.shared
        wb.addProject(path: folder, kind: .folder)
        let tree = try XCTUnwrap(wb.selectedWorktree)
        var session = AgentSession(worktreeId: tree.id, provider: .claude)
        session.model = env["ORKYN_LATENCY_MODEL"]
        try db.saveAgentSession(session)
        // The same tools a conversation in the app gets.
        if env["ORKYN_LATENCY_TOOLS"] == "1" { AgentToolHost.shared.start() }
        defer { AgentToolHost.shared.stop() }
        let host = Process()
        host.executableURL = URL(fileURLWithPath: helper)
        host.arguments = ["runtime", "agent-host", "--session", session.id.uuidString, "--worktree", tree.id]
        try host.run()
        defer { host.terminate() }
        let runtime = AgentRuntime(store: db)
        let base = URL(fileURLWithPath: dir)
        for n in 0..<(Int(env["ORKYN_LATENCY_TURNS"] ?? "") ?? 1) {
            let go = base.appendingPathComponent("\(n).go")
            while !FileManager.default.fileExists(atPath: go.path) { try await Task.sleep(for: .milliseconds(5)) }
            let prompt = try String(contentsOf: go, encoding: .utf8)
            let signal = AgentSignal(session.id, every: .milliseconds(250))
            var ticks = signal.ticks.makeAsyncIterator()
            let start = Date()
            session = try runtime.submit(session, prompt: prompt, launch: {})
            let count = session.entries.count
            var first: Date?
            while session.busy {
                await ticks.next()
                session = try XCTUnwrap(try db.agentSession(id: session.id, worktreeId: tree.id))
                if first == nil, session.entries.dropFirst(count).contains(where: { $0.kind == .assistant && !$0.text.isEmpty }) { first = Date() }
            }
            let end = Date()
            let reply = session.entries.last { $0.kind == .assistant }?.text ?? session.entries.last?.text ?? ""
            let row: [String: Any] = ["start": start.timeIntervalSince1970, "first": (first ?? end).timeIntervalSince1970, "end": end.timeIntervalSince1970, "reply": reply]
            try JSONSerialization.data(withJSONObject: row).write(to: base.appendingPathComponent("\(n).json"), options: .atomic)
        }
    }

    /// Real conversations at the same time, each in its own folder. Prints how long each took and how many overlapped.
    @MainActor func testParallelConversations() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let count = Int(env["ORKYN_PARALLEL"] ?? ""), let helper = env["ORKYN_HELPER"], let home = env["TOOLULA_TEST_HOME"], !home.isEmpty else { return }
        let db = try XCTUnwrap(CoreBridge.shared.database), runtime = AgentRuntime(store: db)
        try db.setAgentCapacity(count)
        var open: [UUID: String] = [:]
        for n in 0..<count + 1 {
            let folder = URL(fileURLWithPath: home).appendingPathComponent("parallel-\(n)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let project = try WorkspaceManager(store: db).addProject(path: folder.path, kind: .folder)
            var session = AgentSession(worktreeId: try XCTUnwrap(db.listWorktrees(projectId: project.id).first).id, provider: .claude)
            session.model = "haiku"
            _ = try runtime.submit(session, prompt: "Run the shell command `sleep 4; echo \(n * 7)` and reply with only its output.", launch: {})
            open[session.id] = session.worktreeId
        }
        let start = Date()
        let workers = try (0..<count).map { _ in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: helper)
            p.arguments = ["runtime", "agent-drain"]
            try p.run()
            return p
        }
        defer { for w in workers where w.isRunning { w.terminate() } }
        var peak = 0, waited = false, slowest = 0.0, stopped: UUID?
        while !open.isEmpty, Date().timeIntervalSince(start) < 100 {
            let before = Date()
            for request in try runtime.reviews() { try runtime.decide(request.id, allow: request.detail.contains("sleep 4")) }
            let active = try runtime.active()
            slowest = max(slowest, Date().timeIntervalSince(before))
            let running = active.filter { $0.state == .running || $0.state == .awaitingApproval }
            peak = max(peak, running.count)
            waited = waited || active.contains { $0.ahead == 0 }
            // One is stopped half-way, which must not disturb the others.
            if stopped == nil, running.count == count, let first = running.first { stopped = first.id; try runtime.cancel(first.id) }
            for (id, tree) in open {
                guard let session = try db.agentSession(id: id, worktreeId: tree), !session.busy else { continue }
                open[id] = nil
                print("PARALLEL", String(format: "%.1fs", Date().timeIntervalSince(start)), id == stopped ? "stopped" : "", session.entries.last.map { "\($0.kind.rawValue): \($0.text.prefix(80))" } ?? "")
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        print("PARALLEL peak \(peak), queued one seen \(waited), slowest status read \(Int(slowest * 1000)) ms, unfinished \(open.count)")
        XCTAssertTrue(open.isEmpty)
        XCTAssertEqual(peak, count)
    }

    /// A real model uses Orkyn's tools through the CLI. Only harmless ones are allowed.
    @MainActor func testRealToolCall() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["ORKYN_TOOL_TEST"] == "1", let helper = env["ORKYN_HELPER"], let home = env["TOOLULA_TEST_HOME"], !home.isEmpty else { return }
        print("TOOLS accessibility \(ComputerControl.shared.axTrusted), screen \(ComputerControl.shared.screenAllowed)")
        let db = try XCTUnwrap(CoreBridge.shared.database), runtime = AgentRuntime(store: db)
        AgentToolHost.shared.start()
        defer { AgentToolHost.shared.stop() }
        let folder = URL(fileURLWithPath: home).appendingPathComponent("tools")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let project = try WorkspaceManager(store: db).addProject(path: folder.path, kind: .folder)
        var session = AgentSession(worktreeId: try XCTUnwrap(db.listWorktrees(projectId: project.id).first).id, provider: NativeAgent(rawValue: env["ORKYN_TOOL_AGENT"] ?? "") ?? .claude)
        session.model = env["ORKYN_TOOL_MODEL"] ?? (session.provider == .claude ? "haiku" : nil)
        _ = try runtime.submit(session, prompt: "Use Orkyn's open_app tool without a name to list the running apps. Then call Orkyn's computer tool once with action screenshot. Report both results in two short lines. Do nothing else.", launch: {})
        let worker = Process()
        worker.executableURL = URL(fileURLWithPath: helper)
        worker.arguments = ["runtime", "agent-drain"]
        try worker.run()
        defer { if worker.isRunning { worker.terminate() } }
        var asked: [String] = []
        for _ in 0..<800 {
            for request in try runtime.reviews() {
                asked.append(request.tool)
                // Turning on computer control is allowed, looking at the user's screen is not.
                try runtime.decide(request.id, allow: request.tool == String(localized: "操作电脑"))
            }
            session = try XCTUnwrap(db.agentSession(id: session.id, worktreeId: session.worktreeId))
            if !session.busy { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        for entry in session.entries.dropFirst() { print("TOOLS", entry.kind.rawValue, entry.text.prefix(300), "|", entry.detail.prefix(160).replacingOccurrences(of: "\n", with: " ")) }
        print("TOOLS asked", asked)
        XCTAssertFalse(session.busy)
        XCTAssertTrue(session.entries.contains { $0.kind == .tool && $0.text.hasPrefix("Orkyn · ") && $0.succeeded == true })
    }

    /// The installed Codex starts Orkyn's tool server. Uses no model quota.
    @MainActor func testCodexListsTools() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["ORKYN_CODEX_TEST"] == "1", let helper = env["ORKYN_HELPER"], let binary = NativeAgent.codex.executable, !(env["TOOLULA_TEST_HOME"] ?? "").isEmpty else { return }
        AgentToolHost.shared.start()
        defer { AgentToolHost.shared.stop() }
        let command = (path: helper, arguments: ["agent-tools", "--session", UUID().uuidString, "--socket", AgentToolHost.shared.socket.path])
        let p = Process(), input = Pipe(), output = Pipe()
        p.executableURL = URL(fileURLWithPath: binary)
        p.arguments = ["app-server", "--listen", "stdio://"] + AgentTools.arguments(.codex, command)
        p.standardInput = input; p.standardOutput = output; p.standardError = FileHandle.nullDevice
        try p.run()
        defer { p.terminate() }
        input.fileHandleForWriting.write(Data("""
        {"id":1,"method":"initialize","params":{"clientInfo":{"name":"orkyn","version":"1"}}}
        {"method":"initialized"}
        {"id":2,"method":"mcpServerStatus/list","params":{}}

        """.utf8))
        let found = await Task.detached {
            var all = Data()
            DispatchQueue.global().asyncAfter(deadline: .now() + 40) { p.terminate() }
            while true {
                let chunk = output.fileHandleForReading.availableData
                if chunk.isEmpty { return false }
                all.append(chunk)
                if String(decoding: all, as: UTF8.self).contains("computer_batch") { return true }
            }
        }.value
        print("TOOLS codex", found)
        XCTAssertTrue(found)
    }
}
