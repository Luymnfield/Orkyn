// Manual device acceptance. Loopback only, ephemeral repository, no terminal or agent execution.
// See docs/ROADMAP.md for compilation and SSH port forwarding.
import Foundation
import ToolulaCore

@main struct PhoneCheck {
    static func main() async throws {
        let usb = CommandLine.arguments.contains("--usb-test")
        let parent = usb ? URL(fileURLWithPath: FileManager.default.currentDirectoryPath) : FileManager.default.temporaryDirectory
        let root = parent.appendingPathComponent("orkyn-phone-\(UUID())")
        let repo = root.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        func git(_ args: [String]) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.currentDirectoryURL = repo
            process.arguments = ["-c", "core.hooksPath=/dev/null", "-c", "commit.gpgSign=false",
                                 "-c", "user.name=Orkyn", "-c", "user.email=check@example.invalid"] + args
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw AgentRunError.wrongSession }
        }
        try git(["init", "-q", "-b", "main"])
        if usb {
            try git(["config", "user.name", "Orkyn"])
            try git(["config", "user.email", "check@example.invalid"])
            try git(["config", "core.hooksPath", "/dev/null"])
            try git(["config", "commit.gpgSign", "false"])
            try Data("base\n".utf8).write(to: repo.appendingPathComponent("shared.txt"))
            try git(["add", "shared.txt"])
        }
        let file = repo.appendingPathComponent("notes.md")
        try Data("committed\n".utf8).write(to: file)
        try git(["add", "notes.md"])
        try git(["commit", "-q", "-m", "Device check"])
        try Data("private draft\n".utf8).write(to: file)
        let layout = CorePathLayout(root: root.appendingPathComponent("data"))
        let db = try ToolulaDatabase(layout: layout)
        let project = try WorkspaceManager(store: db, layout: layout).addProject(path: repo.path, kind: .git)
        guard let tree = try db.listWorktrees(projectId: project.id).first else { throw AgentRunError.wrongSession }
        var agent = AgentSession(worktreeId: tree.id, provider: .codex)
        agent.requireApproval = true
        try db.saveAgentSession(agent)
        let share = try RemoteWorkspace(db: db, worktree: tree.id, session: agent.id, terminal: nil,
                                        writable: true, allowFiles: usb, allowGit: usb, allowWorkspace: true)
        let server = PelorusDaemonServer(db: db, layout: layout, port: 0, remote: share)
        let address = try server.start().baseURLString
        defer { server.stop() }
        func announce(_ line: String) {
            FileHandle.standardOutput.write(Data((line + "\n").utf8))
        }
        announce("Forward the same loopback port over SSH. Open \(address)#\(share.invite()) within 120s.")
        announce("Create an isolated workspace with a short test request. Wait for Mac approval status, then disconnect.")
        let runtime = AgentRuntime(store: db)
        var paired = false, verified = false
        let deadline = Date().addingTimeInterval(300)
        while Date() < deadline {
            let devices = share.devices
            if !paired && devices.count == 1 {
                paired = true
                announce("Paired one client.")
            }
            if paired && !verified {
                let children = try db.listWorktrees(projectId: project.id).filter { $0.id != tree.id }
                let approvals = try runtime.reviews()
                if children.count == 1, approvals.count == 1 {
                    let child = children[0]
                    let review = approvals[0]
                    let checkout = URL(fileURLWithPath: child.path).appendingPathComponent("notes.md")
                    guard review.sessionId != agent.id,
                          try db.agentSession(id: review.sessionId, worktreeId: child.id) != nil,
                          try Data(contentsOf: checkout) == Data("committed\n".utf8),
                          try Data(contentsOf: file) == Data("private draft\n".utf8)
                    else { throw AgentRunError.wrongSession }
                    verified = true
                    announce("Confirmed isolated HEAD and one pending Mac approval.")
                }
            }
            if paired && devices.isEmpty {
                guard verified, try runtime.reviews().count == 1,
                      try db.listWorktrees(projectId: project.id).count == 2 else { throw AgentRunError.wrongSession }
                if usb {
                    guard try Data(contentsOf: file) == Data("private draft\n".utf8),
                          try Data(contentsOf: repo.appendingPathComponent("shared.txt")) == Data("Mac + iPhone\n".utf8)
                    else { throw AgentRunError.wrongSession }
                    try git(["diff", "--quiet", "HEAD", "--", "shared.txt"])
                    try git(["diff", "--quiet", "HEAD^", "HEAD", "--", "notes.md"])
                    announce("Confirmed local phone commit and unchanged private draft.")
                }
                announce("PASS  client disconnected and access revoked. No new task approved.")
                return
            }
            if !paired && share.currentCode == nil { break }
            try await Task.sleep(for: .milliseconds(300))
        }
        throw URLError(.timedOut)
    }
}
