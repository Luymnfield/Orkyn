// Build after swift build. See README for the invocation.
import Foundation
import ToolulaCore

@main struct RemoteSoak {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let layout = CorePathLayout(root: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = try ToolulaDatabase(layout: layout)
        let project = try WorkspaceManager(store: db, layout: layout).addProject(path: root.path, kind: .folder)
        guard let tree = try db.listWorktrees(projectId: project.id).first else { throw AgentRunError.wrongSession }
        let duration = Int(CommandLine.arguments.dropFirst().first ?? "120") ?? 120
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<2 {
                group.addTask {
                    var agent = AgentSession(worktreeId: tree.id, provider: .codex)
                    agent.requireApproval = true
                    try db.saveAgentSession(agent)
                    let tty = try TerminalSession(worktreeId: tree.id, workDir: root.path,
                        shell: "/bin/sh", arguments: ["-c", "stty -echo; while read line; do echo received-$line; done"])
                    defer { tty.close() }
                    let share = try RemoteWorkspace(db: db, worktree: tree.id, session: agent.id, terminal: tty, writable: true)
                    let server = PelorusDaemonServer(db: db, layout: layout, port: 0, remote: share)
                    let address = try server.start().baseURLString
                    defer { server.stop() }
                    let client = URLSession(configuration: .ephemeral)
                    defer { client.invalidateAndCancel() }
                    func request(_ body: [String: Any], _ auth: String = "") async throws -> [String: Any] {
                        var req = URLRequest(url: URL(string: address + "/remote")!)
                        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                        req.setValue(auth, forHTTPHeaderField: "Authorization")
                        req.httpMethod = "POST"
                        req.httpBody = try JSONSerialization.data(withJSONObject: body)
                        let (data, response) = try await client.data(for: req)
                        guard (response as? HTTPURLResponse)?.statusCode == 200,
                              let dict = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                            throw URLError(.badServerResponse)
                        }
                        return dict
                    }
                    let pair = try await request(["action": "pair", "code": share.invite(), "name": "test"])
                    guard let token = pair["token"] as? String else { throw URLError(.userAuthenticationRequired) }
                    let auth = "Bearer " + token
                    let end = Date().addingTimeInterval(TimeInterval(duration))
                    var seq = 0
                    repeat {
                        seq += 1
                        let mark = "tty-\(index)-\(seq)!"
                        let cmd: [String: Any] = ["action": "write", "text": mark, "sequence": seq]
                        _ = try await request(cmd, auth)
                        _ = try await request(cmd, auth)
                        try await Task.sleep(for: .milliseconds(100))
                        let snapshot = try await request(["action": "sync"], auth)
                        guard let text = snapshot["terminal"] as? String, text.components(separatedBy: "received-" + mark).count == 2,
                              snapshot["sequence"] as? Int == seq else { throw AgentRunError.wrongSession }
                    } while Date() < end
                    print("Terminal", index, "verified", seq, "commands with duplicate delivery")
                }
            }
            try await group.waitForAll()
        }
        let reopened = try ToolulaDatabase(layout: layout)
        guard try reopened.agentHistory(worktreeId: tree.id).count == 2 else { throw AgentRunError.wrongSession }
    }
}
