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
        await shoot("server", 0)
    }
}
#endif
