import XCTest
@testable import ToolulaAI
@testable import ToolulaCore

@MainActor
final class AgentToolHostTests: XCTestCase {
    private var layout: CorePathLayout!
    private var store: ToolulaDatabase!
    private var host: AgentToolHost!
    private var session: AgentSession!

    override func setUp() async throws {
        // A socket path is limited to 104 bytes.
        layout = CorePathLayout(root: URL(fileURLWithPath: "/tmp/ork-\(UUID().uuidString.prefix(8))"))
        store = try ToolulaDatabase(layout: layout)
        let project = try WorkspaceManager(store: store, layout: layout).addProject(path: layout.root.path, kind: .folder)
        let tree = try XCTUnwrap(store.listWorktrees(projectId: project.id).first)
        session = AgentSession(worktreeId: tree.id, provider: .claude)
        host = AgentToolHost()
        host.database = store
        host.socket = AgentTools.socket(layout)
        host.start()
    }

    override func tearDown() async throws {
        host.stop()
        try FileManager.default.removeItem(at: layout.root)
    }

    private func beginTurn() throws {
        _ = try AgentRuntime(store: store).submit(session, prompt: "work", launch: {})
        try store.db.run("UPDATE agent_turns SET owner_pid=?", [.int(Int64(getpid()))])
    }

    /// Talks to the host over the real socket, off the main actor.
    private func exchange(_ frames: [[String: Any]], replies: Int) async throws -> [[String: Any]] {
        let path = host.socket.path, hello = "{\"session\":\"\(session.id.uuidString)\"}\n"
        let body = try frames.reduce(Data(hello.utf8)) { $0 + (try JSONSerialization.data(withJSONObject: $1)) + Data([10]) }
        let data: Data = await Task.detached {
            guard let fd = AgentTools.connect(path) else { return Data() }
            defer { close(fd) }
            var limit = timeval(tv_sec: 10, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
            _ = AgentTools.writeAll(fd, body)
            var out = Data(), chunk = [UInt8](repeating: 0, count: 65536)
            while out.filter({ $0 == 10 }).count < replies {
                let n = read(fd, &chunk, chunk.count)
                if n <= 0 { break }
                out.append(contentsOf: chunk[..<n])
            }
            return out
        }.value
        return data.split(separator: 10).compactMap { try? JSONSerialization.jsonObject(with: Data($0)) as? [String: Any] }
    }

    private func call(_ id: Int, _ name: String, _ arguments: [String: Any] = [:]) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "method": "tools/call", "params": ["name": name, "arguments": arguments] as [String: Any]]
    }

    private func text(_ reply: [String: Any]?) -> String {
        ((reply?["result"] as? [String: Any])?["content"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined(separator: "\n") ?? ""
    }

    func testWorkersAreServedOverTheSocket() async throws {
        try beginTurn()
        try Orchestration(store: store).save(.init())
        let list: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/list"]
        func names(_ replies: [[String: Any]]) -> [String] {
            ((replies.first { $0["id"] as? Int == 1 }?["result"] as? [String: Any])?["tools"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        }
        let on = try await exchange([list, call(2, "worker_status")], replies: 2)
        XCTAssertTrue(names(on).contains("worker_start"))
        XCTAssertFalse(names(on).contains("worker_approve"), "Only after the user allows it")
        XCTAssertFalse(text(on.first { $0["id"] as? Int == 2 }).contains("Unknown tool"))
        var off = Orchestration.Settings()
        off.enabled = false
        try Orchestration(store: store).save(off)
        let replies = try await exchange([list, call(2, "worker_start", ["agent": "claude", "task": "x"])], replies: 2)
        XCTAssertFalse(names(replies).contains("worker_start"))
        XCTAssertTrue(names(replies).contains("computer_screenshot") || names(replies).contains("generate_image") || names(replies).count > 0, "Other tools stay")
        XCTAssertTrue(try Orchestration(store: store).workers(of: session.id).isEmpty)
    }

    func testHandshakeAndToolList() async throws {
        let mode = try FileManager.default.attributesOfItem(atPath: host.socket.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        let replies = try await exchange([
            ["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": "2025-06-18"]],
            ["jsonrpc": "2.0", "method": "notifications/initialized"],
            ["jsonrpc": "2.0", "id": 2, "method": "tools/list"],
            ["jsonrpc": "2.0", "id": 3, "method": "resources/list"],
        ], replies: 3)
        let byID = Dictionary(uniqueKeysWithValues: replies.compactMap { r in (r["id"] as? Int).map { ($0, r) } })
        XCTAssertEqual((byID[1]?["result"] as? [String: Any])?["protocolVersion"] as? String, "2025-06-18")
        let tools = try XCTUnwrap((byID[2]?["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        let names = Set(tools.compactMap { $0["name"] as? String })
        XCTAssertTrue(names.isSuperset(of: ["computer", "computer_batch", "app_read", "generate_music", "open_app"]))
        XCTAssertTrue(names.isDisjoint(with: ["run_shell", "write_file", "delegate", "mouse_click", "screenshot"]))
        XCTAssertTrue(tools.allSatisfy { ($0["inputSchema"] as? [String: Any])?["type"] as? String == "object" })
        XCTAssertNotNil(byID[3]?["error"])
    }

    func testEgoToolsFollowTheBrowserPreferenceOnTheSocket() async throws {
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: AgentBrowser.key)
        defer { defaults.set(previous, forKey: AgentBrowser.key) }
        let list: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/list"]
        for mode in [AgentBrowser.ego, .builtIn, .chrome] {
            defaults.set(mode.rawValue, forKey: AgentBrowser.key)
            let reply = try await exchange([list], replies: 1).first
            let tools = try XCTUnwrap((reply?["result"] as? [String: Any])?["tools"] as? [[String: Any]])
            let names = Set(tools.compactMap { $0["name"] as? String })
            XCTAssertEqual(names.contains("ego_open"), mode == .ego)
            XCTAssertEqual(names.contains("ego_click"), mode == .ego)
            XCTAssertEqual(names.contains("browser_open"), mode == .builtIn)
            XCTAssertTrue(names.contains("chrome_open"))
        }
        try beginTurn()
        let denied = try await exchange([call(2, "ego_open", ["url": "https://example.org"])], replies: 1)
        XCTAssertTrue(text(denied.first).contains("Unknown tool"))
    }

    func testToolsNeedARunningTurn() async throws {
        let reply = try await exchange([call(1, "open_app")], replies: 1).first
        XCTAssertEqual((reply?["result"] as? [String: Any])?["isError"] as? Bool, true)
        XCTAssertTrue(text(reply).contains("no running turn"))
    }

    func testComputerControlAsksAndRespectsNo() async throws {
        try beginTurn()
        let before = ComputerControl.shared.enabled
        ComputerControl.shared.enabled = false
        defer { ComputerControl.shared.enabled = before }
        let runtime = AgentRuntime(store: store)
        async let replies = exchange([call(1, "computer", ["action": "screenshot"])], replies: 1)
        var request: AgentRuntime.Review?
        for _ in 0..<200 where request == nil {
            try await Task.sleep(for: .milliseconds(20))
            request = try runtime.reviews().first
        }
        try runtime.decide(XCTUnwrap(request).id, allow: false)
        let reply = try await replies.first
        XCTAssertTrue(text(reply).contains("did not allow"))
        XCTAssertFalse(ComputerControl.shared.enabled)
        XCTAssertTrue(try runtime.reviews().isEmpty)
    }

    func testAnAssistantAsksBeforeSavingASkill() async throws {
        try beginTurn()
        let runtime = AgentRuntime(store: store), name = "Test " + UUID().uuidString
        async let replies = exchange([call(1, "use_skill", ["name": name, "description": "d", "instructions": "first do this"])], replies: 1)
        var request: AgentRuntime.Review?
        for _ in 0..<200 where request == nil {
            try await Task.sleep(for: .milliseconds(20))
            request = try runtime.reviews().first
        }
        XCTAssertTrue(try XCTUnwrap(request).detail.contains("first do this"))
        try runtime.decide(XCTUnwrap(request).id, allow: false)
        let reply = try await replies.first
        XCTAssertTrue(text(reply).contains("did not allow"))
        XCTAssertFalse(SkillStore.shared.skills.contains { $0.name == name })
    }

    func testCancelledCallWithdrawsItsRequest() async throws {
        try beginTurn()
        let before = ComputerControl.shared.enabled
        ComputerControl.shared.enabled = false
        defer { ComputerControl.shared.enabled = before }
        async let replies = exchange([call(7, "computer", ["action": "screenshot"]),
                                      ["jsonrpc": "2.0", "method": "notifications/cancelled", "params": ["requestId": 7]]], replies: 1)
        let reply = try await replies.first
        XCTAssertTrue(text(reply).contains("Stopped"))
        XCTAssertTrue(try AgentRuntime(store: store).reviews().isEmpty)
    }

    func testCoordinatesKeysAndTyping() {
        let shot = ComputerActions.Shot(frame: CGRect(x: -1920, y: 100, width: 1920, height: 1080), size: ComputerActions.size(for: CGSize(width: 1920, height: 1080)), display: 1)
        XCTAssertEqual(shot.size, CGSize(width: 1440, height: 810))
        XCTAssertEqual(ComputerActions.screenPoint(CGPoint(x: 720, y: 405), in: shot), CGPoint(x: -960, y: 640))
        XCTAssertEqual(ComputerActions.screenPoint(CGPoint(x: 1440, y: 810), in: shot), CGPoint(x: -1, y: 1179))
        XCTAssertNil(ComputerActions.screenPoint(CGPoint(x: 1441, y: 0), in: shot))
        XCTAssertEqual(ComputerActions.chord("ctrl+shift+Page_Down")?.flags, [.maskControl, .maskShift])
        XCTAssertNil(ComputerActions.chord("cmd+nonsense"))
        XCTAssertNil(ComputerActions.chord("super+shift")?.code)
        XCTAssertTrue(ComputerActions.isSystemWide(ComputerActions.chord("cmd+space")!))
        XCTAssertFalse(ComputerActions.isSystemWide(ComputerActions.chord("cmd+s")!))
        let text = "你好 👩‍👩‍👧‍👦 wörld\nnext line that is longer than sixteen"
        XCTAssertEqual(ComputerActions.pieces(text).joined(), text)
        XCTAssertTrue(ComputerActions.pieces(text).contains("👩‍👩‍👧‍👦") || ComputerActions.pieces(text).contains { $0.contains("👩‍👩‍👧‍👦") })
    }

    func testProtectedApps() {
        let control = ComputerControl.shared
        for id in ["com.1password.1password", "com.apple.systempreferences", "com.apple.SecurityAgent", "com.apple.UserNotificationCenter"] { XCTAssertTrue(control.isProtected(id), id) }
        XCTAssertFalse(control.isProtected("com.apple.TextEdit"))
        XCTAssertTrue(control.isBlocked(NSRunningApplication.current))
    }
}
