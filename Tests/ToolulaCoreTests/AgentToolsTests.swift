import XCTest
@testable import ToolulaCore

final class AgentToolsTests: XCTestCase {
    private let command = (path: "/Applications/My App.app/Contents/MacOS/toolula", arguments: ["agent-tools", "--socket", "/tmp/a \"b\".sock"])

    func testEachProviderGetsTheServer() throws {
        let claude = AgentTools.arguments(.claude, command)
        XCTAssertEqual(claude[0], "--mcp-config")
        let config = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(claude[1].utf8)) as? [String: [String: [String: Any]]])
        XCTAssertEqual(config["mcpServers"]?["orkyn"]?["command"] as? String, command.path)
        XCTAssertEqual(config["mcpServers"]?["orkyn"]?["args"] as? [String], command.arguments)
        XCTAssertEqual(claude.suffix(2), ["--allowedTools", "mcp__orkyn"])
        let codex = AgentTools.arguments(.codex, command)
        XCTAssertTrue(codex.contains(#"mcp_servers.orkyn.command="/Applications/My App.app/Contents/MacOS/toolula""#))
        XCTAssertTrue(codex.contains(#"mcp_servers.orkyn.args=["agent-tools","--socket","/tmp/a \"b\".sock"]"#))
        XCTAssertEqual(AgentTools.acp(command).first?["name"] as? String, "orkyn")
        XCTAssertTrue(AgentTools.acp(nil).isEmpty)
    }

    /// The CLI's permission channel must not take an answer meant for the app.
    func testAppRequestsDoNotReachTheCLI() throws {
        let layout = CorePathLayout(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: layout.root) }
        let store = try ToolulaDatabase(layout: layout), runtime = AgentRuntime(store: store)
        let project = try WorkspaceManager(store: store, layout: layout).addProject(path: layout.root.path, kind: .folder)
        let session = AgentSession(worktreeId: try XCTUnwrap(store.listWorktrees(projectId: project.id).first).id, provider: .claude)
        XCTAssertNil(try runtime.askTool(session.id, tool: "x", detail: "y"))
        let turn = try XCTUnwrap(runtime.submit(session, prompt: "work", launch: {}).entries.last?.id.uuidString)
        try store.db.run("UPDATE agent_turns SET owner_pid=?", [.int(Int64(getpid()))])
        let pipe = Pipe()
        let channel = AgentPermissionChannel(sql: store.db, turn: turn, directory: layout.root.path, writer: pipe.fileHandleForWriting)
        let id = try XCTUnwrap(runtime.askTool(session.id, tool: "Safari", detail: "control"))
        XCTAssertEqual(try runtime.toolAnswer(id), .pending)
        try runtime.decide(id, allow: true)
        try channel.sendDecisions()
        XCTAssertEqual(try runtime.toolAnswer(id), .allowed)
        XCTAssertEqual(try runtime.toolAnswer(id), .denied)
        let next = try XCTUnwrap(runtime.askTool(session.id, tool: "Safari", detail: "control"))
        try channel.finish()
        XCTAssertEqual(try runtime.toolAnswer(next), .denied)
    }

    func testOwnToolsHaveReadableNames() {
        let line = #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"1","name":"mcp__orkyn__computer","input":{"action":"screenshot"}}]}}"#
        XCTAssertEqual(NativeAgent.claude.events(line: Data(line.utf8)), [.tool(id: "1", label: "Orkyn · computer", detail: "screenshot", succeeded: nil)])
    }
}
