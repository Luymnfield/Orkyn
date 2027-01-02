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

    func testMobileFilesAndGitCapabilitiesConflictSafetyAndIsolation() throws {
        let repo = layout.root.appendingPathComponent("repo")
        let outside = layout.root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: repo.appendingPathComponent(".github/workflows"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        @discardableResult func git(_ args: String...) throws -> String {
            try WorkspaceManager.runGit(args, cwd: repo.path)
        }
        try git("init", "-q", "-b", "main")
        try git("config", "user.name", "Mobile Tester")
        try git("config", "user.email", "mobile@example.invalid")
        try git("config", "commit.gpgSign", "false")
        try Data("hello\n".utf8).write(to: repo.appendingPathComponent("README.md"))
        try Data("SECRET=1\n".utf8).write(to: repo.appendingPathComponent(".env"))
        try Data("name: ci\n".utf8).write(to: repo.appendingPathComponent(".github/workflows/ci.yml"))
        try Data("secret\n".utf8).write(to: outside.appendingPathComponent("secret.txt"))
        try FileManager.default.createSymbolicLink(at: repo.appendingPathComponent("link.txt"),
                                                   withDestinationURL: outside.appendingPathComponent("secret.txt"))
        try git("add", "README.md", ".github/workflows/ci.yml")
        try git("commit", "-q", "-m", "initial")

        let gitProject = try WorkspaceManager(store: db, layout: layout).addProject(path: repo.path, kind: .git)
        let gitTree = try XCTUnwrap(db.listWorktrees(projectId: gitProject.id).first)

        func pair(_ share: RemoteWorkspace) throws -> String {
            let body = try JSONSerialization.data(withJSONObject: ["action": "pair", "name": "Phone", "code": share.invite()])
            let decoded = try JSONDecoder().decode([String: String].self, from: share.request(body, authorization: nil))
            return "Bearer " + (try XCTUnwrap(decoded["token"]))
        }
        func call(_ share: RemoteWorkspace, _ auth: String, _ payload: [String: Any]) throws -> [String: Any] {
            let data = try share.request(try JSONSerialization.data(withJSONObject: payload), authorization: auth)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }

        // 1. Default-off: files & Git are completely denied when toggles are false.
        XCTAssertThrowsError(try RemoteWorkspace(db: db, worktree: gitTree.id, session: nil, terminal: nil, writable: true,
                                                 allowFiles: false, allowGit: false))
        let chatOnly = AgentSession(worktreeId: gitTree.id, provider: .codex)
        try db.saveAgentSession(chatOnly)
        let defaultShare = try RemoteWorkspace(db: db, worktree: gitTree.id, session: chatOnly.id, terminal: nil, writable: true)
        let defaultAuth = try pair(defaultShare)
        let defaultSync = try call(defaultShare, defaultAuth, ["action": "sync"])
        XCTAssertEqual(defaultSync["filesAllowed"] as? Bool, false)
        XCTAssertEqual(defaultSync["gitAllowed"] as? Bool, false)
        XCTAssertThrowsError(try call(defaultShare, defaultAuth, ["action": "fileRead", "path": "README.md"]))
        XCTAssertThrowsError(try call(defaultShare, defaultAuth, ["action": "gitDiff", "path": "README.md"]))

        let request: [String:Any] = ["action":"newWorkspace", "sequence":1, "text":"Verify checkout"]
        XCTAssertThrowsError(try call(defaultShare, defaultAuth, request))
        let isolated = try RemoteWorkspace(db: db, worktree: gitTree.id, session: chatOnly.id, terminal: nil,
                                           writable: true, allowWorkspace: true)
        let creator = try pair(isolated)
        let device = try XCTUnwrap(isolated.devices.first)
        isolated.setWritable(false, for: device.id)
        XCTAssertThrowsError(try call(isolated, creator, request))
        isolated.setWritable(true, for: device.id)
        _ = try call(isolated, creator, request)
        _ = try call(isolated, creator, request)
        XCTAssertEqual(try db.listWorktrees(projectId: gitProject.id).count, 2)
        XCTAssertThrowsError(try call(isolated, creator, ["action":"newWorkspace", "sequence":2, "text":"Again"]))
        let sibling = try pair(isolated)
        XCTAssertNil(try call(isolated, sibling, ["action":"sync"])["createdWorkspace"])
        let pending = try XCTUnwrap(AgentRuntime(store: db).reviews().first)
        XCTAssertThrowsError(try call(isolated, creator, ["action":"decide","sequence":2,"allow":true,"review":pending.id.uuidString]))
        _ = try call(isolated, creator, ["action":"leave"])
        XCTAssertThrowsError(try call(isolated, creator, ["action":"sync"]))

        // 2. Read-only with allowFiles + allowGit: can read & diff, cannot save/stage/commit.
        let roShare = try RemoteWorkspace(db: db, worktree: gitTree.id, session: nil, terminal: nil,
                                          writable: false, allowFiles: true, allowGit: true)
        let roAuth = try pair(roShare)
        roShare.setWritable(true, for: try XCTUnwrap(roShare.devices.first?.id))
        let roSync = try call(roShare, roAuth, ["action": "sync"])
        XCTAssertEqual(roSync["writable"] as? Bool, false)
        XCTAssertEqual(roSync["filesAllowed"] as? Bool, true)
        XCTAssertEqual(roSync["gitAllowed"] as? Bool, true)
        let listed = try XCTUnwrap(roSync["filePaths"] as? [String])
        XCTAssertTrue(listed.contains("README.md"))
        XCTAssertFalse(listed.contains(".env"))
        XCTAssertFalse(listed.contains("link.txt"))
        let readRO = try call(roShare, roAuth, ["action": "fileRead", "path": "README.md"])
        let origSHA = try XCTUnwrap(readRO["sha256"] as? String)
        XCTAssertEqual(readRO["content"] as? String, "hello\n")
        XCTAssertThrowsError(try call(roShare, roAuth, ["action": "fileSave", "sequence": 1, "path": "README.md", "text": "x", "expectedSHA256": origSHA]))
        XCTAssertThrowsError(try call(roShare, roAuth, ["action": "gitStage", "sequence": 1, "path": "README.md"]))

        // 3. Writable with allowFiles + allowGit: security boundaries, conflict detection, save, diff, stage, unstage, commit.
        let rwShare = try RemoteWorkspace(db: db, worktree: gitTree.id, session: nil, terminal: nil,
                                          writable: true, allowFiles: true, allowGit: true)
        let rwAuth = try pair(rwShare)
        // Sensitive & protected & symlink paths must all be blocked.
        for bad in [".env", ".git/config", "../outside/secret.txt", "link.txt"] {
            XCTAssertThrowsError(try call(rwShare, rwAuth, ["action": "fileRead", "path": bad]), bad)
        }
        let ciRead = try call(rwShare, rwAuth, ["action": "fileRead", "path": ".github/workflows/ci.yml"])
        XCTAssertEqual(ciRead["editable"] as? Bool, false)
        XCTAssertThrowsError(try call(rwShare, rwAuth, [
            "action": "fileSave", "sequence": 1, "path": ".github/workflows/ci.yml",
            "text": "hacked\n", "expectedSHA256": try XCTUnwrap(ciRead["sha256"] as? String)
        ]))
        XCTAssertThrowsError(try call(rwShare, rwAuth, ["action": "gitStage", "sequence": 1, "path": ".github/workflows/ci.yml"]))

        // Simulate external edit before save -> conflict preserves external file.
        try Data("external\n".utf8).write(to: repo.appendingPathComponent("README.md"))
        XCTAssertThrowsError(try call(rwShare, rwAuth, [
            "action": "fileSave", "sequence": 1, "path": "README.md", "text": "stale\n", "expectedSHA256": origSHA
        ]))
        XCTAssertEqual(try String(contentsOf: repo.appendingPathComponent("README.md"), encoding: .utf8), "external\n")

        // Fresh SHA saves cleanly and retrying same sequence is idempotent.
        let fresh = try call(rwShare, rwAuth, ["action": "fileRead", "path": "README.md"])
        let freshSHA = try XCTUnwrap(fresh["sha256"] as? String)
        let saveReply = try call(rwShare, rwAuth, [
            "action": "fileSave", "sequence": 1, "path": "README.md", "text": "from mobile\n", "expectedSHA256": freshSHA
        ])
        XCTAssertEqual(saveReply["sequence"] as? Int, 1)
        XCTAssertEqual((saveReply["sha256"] as? String)?.utf8.count, 64)
        _ = try call(rwShare, rwAuth, [
            "action": "fileSave", "sequence": 1, "path": "README.md", "text": "duplicate\n", "expectedSHA256": freshSHA
        ])
        XCTAssertEqual(try String(contentsOf: repo.appendingPathComponent("README.md"), encoding: .utf8), "from mobile\n")

        // Diff, stage, unstage, stage, commit (zero push).
        let diff = try call(rwShare, rwAuth, ["action": "gitDiff", "path": "README.md"])
        XCTAssertTrue((diff["diff"] as? String)?.contains("+from mobile") == true)
        _ = try call(rwShare, rwAuth, ["action": "gitStage", "sequence": 2, "path": "README.md"])
        _ = try call(rwShare, rwAuth, ["action": "gitUnstage", "sequence": 3, "path": "README.md"])
        let afterUnstage = try XCTUnwrap((try call(rwShare, rwAuth, ["action": "sync"]))["git"] as? [String: Any])
        XCTAssertEqual(afterUnstage["stagedCount"] as? Int, 0)
        _ = try call(rwShare, rwAuth, ["action": "gitStage", "sequence": 4, "path": "README.md"])
        let commitReply = try call(rwShare, rwAuth, ["action": "gitCommit", "sequence": 5, "message": "Mobile edit"])
        XCTAssertEqual((commitReply["commit"] as? String)?.utf8.count, 40)
        XCTAssertEqual(try git("log", "-1", "--format=%s").trimmingCharacters(in: .whitespacesAndNewlines), "Mobile edit")
        let cleanSync = try XCTUnwrap((try call(rwShare, rwAuth, ["action": "sync"]))["git"] as? [String: Any])
        let cleanEntries = try XCTUnwrap(cleanSync["entries"] as? [[String: Any]])
        XCTAssertEqual(cleanEntries.compactMap { $0["path"] as? String }.sorted(), [".env", "link.txt"])
    }
}

extension RemoteWorkspaceTests {
    func testWorkflowScopeRejectsWrongStepDowngradeAndReplay() throws {
        func step(_ name: String) -> TeamWorkflow.Step {
            .init(member: name, name: name, task: "check", configuration: "private-config", approval: true, condition: "")
        }
        let store = try WorkflowStore(db)
        var a = try TeamWorkflow(goal: "sensitive goal", steps: [step("one"), step("two")])
        var b = try TeamWorkflow(goal: "other", steps: [step("hidden")])
        try store.save(&a)
        try store.save(&b)
        XCTAssertThrowsError(try RemoteWorkspace(db: db, worktree: tree.id, session: agent.id, terminal: nil,
                                                 writable: true, workflow: a.id))
        let share = try RemoteWorkspace(db: db, worktree: tree.id, session: nil, terminal: nil,
                                        writable: true, workflow: a.id)
        let pair = try JSONSerialization.data(withJSONObject: ["action":"pair","name":"mobile","code":share.invite(readOnly: true)])
        let credentials = try JSONDecoder().decode([String:String].self, from: share.request(pair, authorization: nil))
        let auth = "Bearer " + (try XCTUnwrap(credentials["token"]))
        func decide(_ run: TeamWorkflow, _ seq: Int) throws {
            let shown = RemoteWorkflowStep(run, run.current)
            let body = try JSONSerialization.data(withJSONObject: ["action":"workflow","sequence":seq,"run":run.id.uuidString,"review":shown.id.uuidString,"stamp":shown.stamp,"decision":"approve"])
            _ = try share.request(body, authorization: auth)
        }
        let sync = Data(#"{"action":"sync"}"#.utf8)
        let snapshot = String(decoding: try share.request(sync, authorization: auth), as: UTF8.self)
        XCTAssertTrue(snapshot.contains(a.current.id.uuidString))
        for hidden in ["two","hidden","private-config"] { XCTAssertFalse(snapshot.contains(hidden)) }
        XCTAssertThrowsError(try decide(a, 1))
        let device = try XCTUnwrap(share.devices.first)
        share.setWritable(true, for: device.id)
        XCTAssertThrowsError(try decide(b, 1))
        try decide(a, 1)
        try decide(a, 1)
        XCTAssertThrowsError(try decide(a, 2))
        XCTAssertEqual(try store.list().first { $0.id == a.id }?.state, .ready)
        XCTAssertEqual(try store.list().first { $0.id == b.id }?.state, .waiting)
        share.revoke(device.id)
        XCTAssertThrowsError(try share.request(sync, authorization: auth))
    }

    /// Results and files are shown in full, and a decision only counts for what was shown.
    func testPhoneReviewsResultsAndFilesOfAllWorkflows() throws {
        let store = try WorkflowStore(db), files = WorkflowFiles(db)
        func flow(_ goal: String) throws -> TeamWorkflow {
            let a = TeamWorkflow.Step(member: "a", name: "Writer", task: "write", configuration: "private-config", approval: false, condition: "", check: .init(criteria: "has a title", owner: true))
            let b = TeamWorkflow.Step(member: "b", name: "Editor", task: "edit", configuration: "", approval: false, condition: "", handoff: true, after: [a.id])
            return try TeamWorkflow(goal: goal, steps: [a, b])
        }
        var ended = try flow("finished long ago")
        ended.stop()
        try store.save(&ended)
        let share = try RemoteWorkspace(db: db, worktree: "", session: nil, terminal: nil, writable: true, allWorkflows: true, notices: URL(string: "https://ntfy.sh/topic"))
        let pair = try JSONSerialization.data(withJSONObject: ["action": "pair", "name": "mobile", "code": share.invite()])
        let auth = "Bearer " + (try XCTUnwrap(JSONDecoder().decode([String: String].self, from: share.request(pair, authorization: nil))["token"]))
        func call(_ input: [String: Any]) throws -> [String: Any] {
            let reply = try share.request(JSONSerialization.data(withJSONObject: input), authorization: auth)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: reply) as? [String: Any])
        }
        func steps() throws -> [[String: Any]] { try XCTUnwrap(call(["action": "sync"])["workflows"] as? [[String: Any]]) }
        XCTAssertTrue(try steps().isEmpty)

        var run = try flow("launch")
        let page = Data("<script>alert(1)</script>".utf8), photo = Data([0x89, 0x50, 0x4E, 0x47, 0])
        try files.add(page, named: "page.html", key: "task-1")
        try files.add(photo, named: "photo.png", key: "task-1")
        try files.add(Data([0, 1, 2]), named: "app.zip", key: "task-1")
        try run.begin(); try run.accepted("1"); try run.finish("first draft", files: files.files("task-1"))
        try store.save(&run)
        var shown = try XCTUnwrap(steps().first)
        XCTAssertEqual(shown["decision"] as? String, "review")
        XCTAssertEqual(shown["result"] as? String, "first draft")
        XCTAssertEqual(shown["criteria"] as? String, "has a title")
        XCTAssertFalse("\(shown)".contains("private-config"))
        XCTAssertFalse("\(shown)".contains(layout.root.path))

        func target(_ more: [String: Any]) -> [String: Any] {
            ["run": shown["run"]!, "review": shown["id"]!, "stamp": shown["stamp"]!].merging(more) { $1 }
        }
        let text = try call(target(["action": "workflowFile", "file": 0]))
        XCTAssertEqual(text["text"] as? String, String(decoding: page, as: UTF8.self))
        XCTAssertNil(text["picture"])
        let image = try call(target(["action": "workflowFile", "file": 1]))
        XCTAssertEqual(image["picture"] as? String, "image/png")
        XCTAssertEqual(image["data"] as? String, photo.base64EncodedString())
        let other = try call(target(["action": "workflowFile", "file": 2]))
        XCTAssertNil(other["picture"]); XCTAssertNil(other["text"])
        XCTAssertThrowsError(try call(target(["action": "workflowFile", "file": 3])))
        XCTAssertThrowsError(try call(target(["action": "workflowFile", "file": -1])))
        // A file that was changed on disk is not what was handed in.
        try Data("other".utf8).write(to: files.url(files.files("task-1")[0]))
        XCTAssertThrowsError(try call(target(["action": "workflowFile", "file": 0])))

        XCTAssertThrowsError(try call(target(["action": "workflow", "sequence": 1, "decision": "sendBack", "text": " "])))
        XCTAssertThrowsError(try call(target(["action": "workflow", "sequence": 1, "decision": "approve"])))
        _ = try call(target(["action": "workflow", "sequence": 1, "decision": "sendBack", "text": "add a title"]))
        run = try XCTUnwrap(store.list().first { $0.id == run.id })
        XCTAssertEqual(run.current.feedback, "add a title")
        try run.begin(); try run.accepted("2"); try run.finish("second draft")
        try store.save(&run)
        // The phone still shows the first draft.
        XCTAssertThrowsError(try call(target(["action": "workflow", "sequence": 2, "decision": "accept"])))
        shown = try XCTUnwrap(steps().first)
        _ = try call(target(["action": "workflow", "sequence": 2, "decision": "accept"]))

        // The result goes to the next member only after it was seen.
        shown = try XCTUnwrap(steps().first)
        XCTAssertEqual(shown["decision"] as? String, "approve")
        XCTAssertEqual(shown["input"] as? String, "second draft")
        _ = try call(target(["action": "workflow", "sequence": 3, "decision": "approve"]))
        run = try XCTUnwrap(store.list().first { $0.id == run.id })
        XCTAssertEqual(run.state, .ready)
        run.stop()
        try store.save(&run)
        let last = try steps()
        XCTAssertEqual(last.map { $0["goal"] as? String }, ["launch"])
        XCTAssertNil(last.first?["decision"])

        share.setWritable(false, for: try XCTUnwrap(share.devices.first?.id))
        XCTAssertThrowsError(try call(target(["action": "workflow", "sequence": 4, "decision": "approve"])))
    }
}
