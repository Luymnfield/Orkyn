import ToolulaCore
import WebKit
import XCTest

final class RemotePageTests: XCTestCase {
    @MainActor func testWebKitPhonePairSendReviewRevoke() async throws {
        _ = NSApplication.shared
        let layout = CorePathLayout(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: layout.root) }
        let db = try ToolulaDatabase(layout: layout)
        let project = try WorkspaceManager(store: db, layout: layout).addProject(path: layout.root.path, kind: .folder)
        let tree = try XCTUnwrap(db.listWorktrees(projectId: project.id).first)
        var agent = AgentSession(worktreeId: tree.id, provider: .codex)
        agent.requireApproval = true
        try db.saveAgentSession(agent)
        let share = try RemoteWorkspace(db: db, worktree: tree.id, session: agent.id, terminal: nil, writable: true)
        let server = PelorusDaemonServer(db: db, layout: layout, port: 0, remote: share)
        var address = try server.start().baseURLString
        let tunnel = Process()
        defer { if tunnel.isRunning { tunnel.terminate() } }
        if let config = ProcessInfo.processInfo.environment["ORKYN_TEST_SSH_CONFIG"] {
            // Mirror a phone forwarding the same port through SSH. Use IPv6 loopback on the client
            // so that both ends of this isolated test can run on a single Mac.
            let port = server.boundPort
            tunnel.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            tunnel.arguments = ["-F", config, "-N", "-o", "ExitOnForwardFailure=yes",
                                "-L", "[::1]:\(port):127.0.0.1:\(port)", "orkyn-test"]
            try tunnel.run()
            address = "http://[::1]:\(port)"
            for _ in 0..<50 {
                if let (_, reply) = try? await URLSession.shared.data(from: URL(string: address)!),
                   (reply as? HTTPURLResponse)?.statusCode == 200 { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            XCTAssertTrue(tunnel.isRunning)
        }
        defer { server.stop() }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 375, height: 730), configuration: config)
        web.load(URLRequest(url: URL(string: address)!))
        func wait(_ condition: String) async throws {
            for _ in 0..<120 {
                if (try? await web.evaluateJavaScript(condition) as? Bool) == true { return }
                try await Task.sleep(for: .milliseconds(50))
            }
            throw NSError(domain: "RemotePage", code: 1, userInfo: [NSLocalizedDescriptionKey: condition])
        }
        try await wait("typeof run==='function'")
        _ = try await web.evaluateJavaScript("document.querySelector('#code').value='\(share.invite())';$('pair').click()")
        try await wait("!$('main').hidden && !busy")
        _ = try await web.evaluateJavaScript("$('prompt').value='Review <file>'; $('send').click()")
        try await wait("$('reviews').children.length===1 && !busy")
        try await wait("!$('stopTurn').hidden && !$('compose').hidden")
        _ = try await web.evaluateJavaScript("$('prompt').value='Also test'; $('send').click()")
        try await wait("!busy && !$('pending').hidden && $('prompt').value===''")
        if let folder = ProcessInfo.processInfo.environment["ORKYN_PREVIEW_DIR"] {
            for dark in [false, true] {
                web.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                try await Task.sleep(for: .milliseconds(300))
                let data = try await web.takeSnapshot(configuration: nil).tiffRepresentation
                try data?.write(to: URL(fileURLWithPath: folder).appendingPathComponent(dark ? "phone-dark.tiff" : "phone-light.tiff"))
            }
        }
        let widthOK = try await web.evaluateJavaScript("document.body.scrollWidth <= innerWidth")
        XCTAssertEqual(widthOK as? Bool, true)
        _ = try await web.evaluateJavaScript("document.querySelector('article button').click()")
        try await wait("!busy && $('reviews').children.length===0")
        XCTAssertTrue(try AgentRuntime(store: db).reviews().isEmpty)
        share.revoke(try XCTUnwrap(share.devices.first?.id))
        _ = try await web.evaluateJavaScript("void run()")
        try await wait("$('main').hidden && $('messages').textContent===''")
        // The QR code carries the pairing code after the # sign: opening it is enough.
        _ = try await web.evaluateJavaScript("location.hash='#\(share.invite())'")
        try await wait("!$('main').hidden && !busy && location.hash===''")
        XCTAssertEqual(share.devices.count, 1)
    }
}
