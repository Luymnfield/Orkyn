import XCTest
@testable import ToolulaCore

final class RemoteWorkspaceTests: XCTestCase {
    let layout = CorePathLayout(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    var db: ToolulaDatabase!
    var tree: WorktreeRecord!
    var agent: AgentSession!

    override func setUpWithError() throws {
        db = try ToolulaDatabase(layout: layout)
        let project = try WorkspaceManager(store: db, layout: layout).addProject(path: layout.root.path, kind: .folder)
        tree = try XCTUnwrap(db.listWorktrees(projectId: project.id).first)
        agent = AgentSession(worktreeId: tree.id, provider: .codex)
        agent.requireApproval = true
        try db.saveAgentSession(agent)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: layout.root) }

    func testScopedSyncReviewRetryAndRevocationOverHTTP() async throws {
        let other = AgentSession(worktreeId: tree.id, provider: .claude)
        let runtime = AgentRuntime(store: db)
        _ = try runtime.submit(other, prompt: "private", requireApproval: true)
        let hidden = try XCTUnwrap(runtime.reviews().first)
        let share = try RemoteWorkspace(db: db, worktree: tree.id, session: agent.id, terminal: nil, writable: true)
        let server = PelorusDaemonServer(db: db, layout: layout, port: 0, remote: share)
        let url = try server.start().baseURLString
        defer { server.stop() }
        XCTAssertNil(PelorusDaemonServer.readRunningDescriptor(layout: layout))
        var auth: String?
        @discardableResult
        func call(_ input: [String: Any], _ expected: Int = 200, path: String = "/remote") async throws -> [String: Any] {
            var req = URLRequest(url: URL(string: url + path)!)
            req.httpMethod = "POST"
            req.httpBody = try JSONSerialization.data(withJSONObject: input)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue(auth, forHTTPHeaderField: "Authorization")
            let (data, response) = try await URLSession.shared.data(for: req)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, expected)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }

        try await call(["action": "sync"], 401)
        let pair = ["action": "pair", "code": share.invite(), "name": "Phone"]
        let issued = try await call(pair)
        auth = "Bearer " + (try XCTUnwrap(issued["token"] as? String))
        try await call(pair, 401)
        try await call([:], 404, path: "/v1/status")
        let send: [String: Any] = ["action": "send", "sequence": 1, "text": "review"]
        try await call(send)
        try await call(send)
        let state = try await call(["action": "sync"])
        let reviews = try XCTUnwrap(state["reviews"] as? [[String: Any]])
        XCTAssertEqual(reviews.count, 1)
        XCTAssertEqual((state["entries"] as? [Any])?.count, 1)
        try await call(["action": "decide", "sequence": 2, "review": hidden.id.uuidString, "allow": false], 409)
        let review = try XCTUnwrap(reviews.first?["id"] as? String)
        let decline: [String: Any] = ["action": "decide", "sequence": 2, "review": review, "allow": false]
        try await call(decline)
        try await call(decline)
        XCTAssertEqual(try runtime.reviews(), [hidden])
        XCTAssertEqual(try db.agentSession(id: agent.id, worktreeId: tree.id)?.busy, false)
        share.revoke(try XCTUnwrap(share.devices.first?.id))
        try await call(["action": "sync"], 401)
        try await call(send, 401)
    }

    func testReadOnlyAndTerminalRetries() async throws {
        let terminal = try TerminalSession(worktreeId: tree.id, workDir: layout.root.path, shell: "/bin/sh",
                                           arguments: ["-c", "while read x; do echo sent-$x; done"])
        defer { terminal.close() }
        for writable in [false, true] {
            let share = try RemoteWorkspace(db: db, worktree: tree.id, session: nil, terminal: terminal, writable: writable)
            let pair = try JSONSerialization.data(withJSONObject: ["action":"pair","name":"mobile","code":share.invite()])
            let credentials = try JSONDecoder().decode([String:String].self, from: share.request(pair, authorization: nil))
            let auth = "Bearer " + (try XCTUnwrap(credentials["token"]))
            let write = Data(#"{"action":"write","sequence":1,"text":"hello"}"#.utf8)
            if writable {
                for _ in 0..<4 { _ = try share.request(write, authorization: auth) }
                for _ in 0..<40 where !terminal.fullText().contains("sent-hello") {
                    try await Task.sleep(for: .milliseconds(25))
                }
                let sync = try share.request(Data(#"{"action":"sync"}"#.utf8), authorization: auth)
                XCTAssertEqual(String(decoding: sync, as: UTF8.self).components(separatedBy: "sent-hello").count, 2)
            } else {
                XCTAssertThrowsError(try share.request(write, authorization: auth))
            }
            share.stop()
            XCTAssertThrowsError(try share.request(write, authorization: auth))
        }
    }

    func testOnlyWritableDeviceCanQueueAndStopTheExactSharedTurn() throws {
        let runtime = AgentRuntime(store: db)
        let current = try runtime.submit(agent, prompt: "first", requireApproval: true)
        let turn = try XCTUnwrap(current.entries.last?.id).uuidString
        for writable in [false, true] {
            let share = try RemoteWorkspace(db: db, worktree: tree.id, session: agent.id, terminal: nil, writable: writable)
            let pair = try JSONSerialization.data(withJSONObject: ["action":"pair","name":"mobile","code":share.invite()])
            let credentials = try JSONDecoder().decode([String:String].self, from: share.request(pair, authorization: nil))
            let auth = "Bearer " + (try XCTUnwrap(credentials["token"]))
            func request(_ action: String, _ sequence: Int, id: String = "") throws -> [String: Any] {
                let body = try JSONSerialization.data(withJSONObject: ["action":action,"turn":id.isEmpty ? turn : id,
                                                                        "sequence":sequence,"text":"next"])
                let data = try share.request(body, authorization: auth)
                return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            }
            if !writable {
                XCTAssertNil(try request("sync", 0)["turn"])
                XCTAssertThrowsError(try request("queue", 1))
                XCTAssertThrowsError(try request("stopTurn", 1))
                continue
            }
            XCTAssertEqual(try request("sync", 0)["turn"] as? String, turn)
            XCTAssertThrowsError(try request("queue", 1, id: UUID().uuidString))
            _ = try request("queue", 1)
            _ = try request("queue", 1)
            XCTAssertEqual(try request("sync", 0)["queued"] as? Int, 1)
            XCTAssertThrowsError(try request("stopTurn", 2, id: UUID().uuidString))
            XCTAssertEqual(try runtime.reviews().count, 1)
            _ = try request("stopTurn", 2)
            XCTAssertTrue(try runtime.reviews().isEmpty)
            let idle = try XCTUnwrap(db.agentSession(id: agent.id, worktreeId: tree.id))
            _ = try runtime.submit(idle, prompt: "new", requireApproval: true)
            XCTAssertThrowsError(try request("stopTurn", 3))
            XCTAssertEqual(try runtime.reviews().count, 1)
        }
    }

    func testSSHArgumentsAndWorkspaceScope() throws {
        let ssh = try SSHWorkspace(destination: "dev@work", port: 2222, directory: "/one user's folder")
        XCTAssertEqual(ssh.arguments.suffix(3), ["--", "dev@work", "cd '/one user'\\''s folder' && exec \"$SHELL\" -l"])
        XCTAssertFalse(ssh.arguments.contains("-L"))
        let tunnel = try SSHWorkspace.Forward(local: 8090, remote: 80)
        let args = ssh.arguments(forward: tunnel)
        XCTAssertTrue(args.contains("127.0.0.1:8090:127.0.0.1:80"))
        XCTAssertTrue(args.contains("ExitOnForwardFailure=yes"))
        XCTAssertThrowsError(try SSHWorkspace.Forward(local: 80, remote: 80))
        XCTAssertThrowsError(try SSHWorkspace.Forward(local: 8090, remote: 65536))
        XCTAssertThrowsError(try SSHWorkspace(destination: "-v", port: nil, directory: ""))
        XCTAssertThrowsError(try SSHWorkspace(destination: "work", port: 0, directory: ""))
        XCTAssertThrowsError(try RemoteWorkspace(db: db, worktree: "other", session: agent.id, terminal: nil, writable: true))
    }
}

extension RemoteWorkspaceTests {
    func testRepeatedSyncDoesNotAccumulateGrantsOrMessages() throws {
        let share = try RemoteWorkspace(db: db, worktree: tree.id, session: agent.id, terminal: nil, writable: false)
        let sync = Data(#"{"action":"sync"}"#.utf8)
        for _ in 0..<50 {
            let pair = try JSONSerialization.data(withJSONObject: ["action":"pair","name":"mobile","code":share.invite()])
            let credentials = try JSONDecoder().decode([String:String].self, from: share.request(pair, authorization: nil))
            let auth = "Bearer " + (try XCTUnwrap(credentials["token"]))
            for _ in 0..<100 {
                let result = try share.request(sync, authorization: auth)
                XCTAssertLessThan(result.count, 512)
            }
            share.revoke(try XCTUnwrap(share.devices.first?.id))
            XCTAssertTrue(share.devices.isEmpty)
            XCTAssertThrowsError(try share.request(sync, authorization: auth))
        }
        XCTAssertEqual(try db.agentSession(id: agent.id, worktreeId: tree.id)?.entries.count, 0)
    }
}
