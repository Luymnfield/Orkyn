#if TOOLULA_SELFTEST
import SwiftUI
import ToolulaCore

/// The phone page in all its states, with a stand-in for Tailscale.
@MainActor
enum PhoneSelfTest {
    static func run(out: URL) async {
        guard let (db, tree) = ConversationSelfTest.open(), let home = ProcessInfo.processInfo.environment["TOOLULA_TEST_HOME"], let app = AppDelegate.current?.app else { return }
        var session = AgentSession(worktreeId: tree.id, provider: .claude)
        session.entries = [AgentEntry(.user, "Skip damaged photos during import."), AgentEntry(.assistant, "Damaged photos are now skipped and listed in a report.")]
        try? db.saveAgentSession(session)
        let phone = PhoneShare.shared, stand = home + "/tailscale"
        func act(_ state: String, _ serve: String) {
            let script = "#!/bin/sh\nif [ \"$1\" = status ]; then echo '{\"BackendState\":\"\(state)\",\"Self\":{\"DNSName\":\"studio-mac.example.ts.net.\"}}'; exit; fi\nport=${2#--https=}\n\(serve)\nexec sleep 60\n"
            try? script.write(toFile: stand, atomically: true, encoding: .utf8)
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stand)
        }
        func shoot(_ name: String, _ page: Int = 1) async {
            await ConversationSelfTest.picture(RemoteView(initialPage: page).environmentObject(app), CGSize(width: 640, height: 680), out, name)
        }
        phone.executable = nil
        await shoot("missing")
        phone.executable = stand
        act("NeedsLogin", "")
        await shoot("login")
        act("Running", "echo \"Available within your tailnet:\"; echo; echo \"https://studio-mac.example.ts.net:$port/\"")
        await shoot("ready")
        let item = (try? db.agentHistory(worktreeId: tree.id))?.first
        phone.start(tree: tree, session: item, handle: nil, writable: true, direct: true)
        try? await Task.sleep(for: .seconds(1))
        await shoot("code")
        if let code = phone.share?.currentCode, let port = phone.port {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/remote")!)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data(#"{"action":"pair","name":"iPhone","code":"\#(code)"}"#.utf8)
            _ = try? await URLSession.shared.data(for: request)
        }
        await shoot("paired")
        OrchestrationSelfTest.shoot(out, "main")
        act("Running", "echo 'Serve is not enabled on your tailnet.'; echo 'To enable, visit:'; echo; echo '  https://login.tailscale.com/f/serve?node=example'")
        phone.start(tree: tree, session: item, handle: nil, writable: false, direct: true)
        try? await Task.sleep(for: .seconds(1))
        await shoot("permission")
        phone.stop()
        phone.scope = .all
        await shoot("workflows")
        act("Running", "echo \"Available within your tailnet:\"; echo; echo \"https://studio-mac.example.ts.net:$port/\"")
        phone.start(tree: nil, session: nil, handle: nil, writable: true, direct: true, workflows: .all, push: WorkflowPush("https://ntfy.sh/orkyn-0123456789abcdef"))
        try? await Task.sleep(for: .seconds(1))
        await shoot("workflows-shared")
        phone.stop()
        await shoot("server", 0)
    }

    static func runWorkspace(out: URL) async {
        guard let home = ProcessInfo.processInfo.environment["TOOLULA_TEST_HOME"], !home.isEmpty else { return }
        let root = URL(fileURLWithPath: home).appendingPathComponent("remote-demo")
        let repo = root.appendingPathComponent("repo")
        func git(_ args: [String]) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = args
            p.currentDirectoryURL = repo
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try? p.run()
            p.waitUntilExit()
        }
        try? FileManager.default.createDirectory(at: repo.appendingPathComponent("Sources"), withIntermediateDirectories: true)
        git(["init", "-q", "-b", "main"])
        git(["config", "user.name", "Demo"])
        git(["config", "user.email", "demo@example.invalid"])
        try? Data("struct PhotoShelf {\n    let version = 2\n}\n".utf8).write(to: repo.appendingPathComponent("Sources/App.swift"))
        try? Data("# PhotoShelf\n\nRemote workspace check.\n".utf8).write(to: repo.appendingPathComponent("README.md"))
        git(["add", "."])
        git(["commit", "-q", "-m", "Initial"])
        try? Data("struct PhotoShelf {\n    let version = 3\n}\n".utf8).write(to: repo.appendingPathComponent("Sources/App.swift"))

        let fakeSSH = root.appendingPathComponent("fake-ssh")
        let script = """
        #!/bin/sh
        set -eu
        cmd=""
        saw=0
        for arg in "$@"; do
          if [ "$arg" = "--" ]; then saw=1; continue; fi
          if [ "$saw" = "1" ]; then saw=2; continue; fi
          if [ "$saw" = "2" ]; then cmd="$arg"; saw=3; fi
        done
        exec /bin/sh -c "$cmd"
        """
        try? Data(script.utf8).write(to: fakeSSH)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeSSH.path)

        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var openPort = 0
        if fd >= 0 {
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = 0
            addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
            let bound = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if bound == 0 && Darwin.listen(fd, 16) == 0 {
                var len = socklen_t(MemoryLayout<sockaddr_in>.size)
                _ = withUnsafeMutablePointer(to: &addr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
                }
                openPort = Int(UInt16(bigEndian: addr.sin_port))
            }
        }
        defer { if fd >= 0 { close(fd) } }
        let deadPort = (openPort == 49888) ? 49889 : 49888
        guard let ws = try? SSHWorkspace(destination: "dev@example.invalid", port: 2222, directory: repo.path),
              let f1 = try? SSHWorkspace.Forward(local: openPort > 0 ? openPort : 49887, remote: 3000),
              let f2 = try? SSHWorkspace.Forward(local: deadPort, remote: 5173) else { return }

        for (name, tab) in [("remote-files", 0), ("remote-git", 1), ("remote-command", 2)] {
            let view = RemoteWorkspaceView(workspace: ws, forwards: [f1, f2], sshBinary: fakeSSH.path, initialTab: tab) {}
                .padding(16)
                .background(PelorusTheme.canvas)
            await ConversationSelfTest.picture(view, CGSize(width: 660, height: 420), out, name)
        }
    }
}
#endif
