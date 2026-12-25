import XCTest
@testable import ToolulaCore

final class TailscaleTests: XCTestCase {
    private var folder: URL!
    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: folder) }

    private func program(_ body: String) throws -> String {
        let file = folder.appendingPathComponent("tailscale")
        try ("#!/bin/sh\n" + body).write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        return file.path
    }

    func testStates() throws {
        func state(_ name: String, _ dns: String = "") -> Tailscale.State {
            Tailscale.decode(Data(#"{"BackendState":"\#(name)","Self":{"DNSName":"\#(dns)"}}"#.utf8))
        }
        XCTAssertEqual(state("NeedsLogin"), .signedOut)
        XCTAssertEqual(state("Stopped"), .off)
        XCTAssertEqual(state("Running"), .off)
        XCTAssertEqual(state("Running", "Mac.tail1.ts.net."), .ready(host: "mac.tail1.ts.net"))
        XCTAssertEqual(state("Running", "mac.ts.net/evil"), .off)
        XCTAssertEqual(Tailscale.decode(Data("not running".utf8)), .off)
        XCTAssertEqual(Tailscale.state(nil), .missing)
        let path = try program(#"[ "$TAILSCALE_BE_CLI" = 1 ] && echo '{"BackendState":"Running","Self":{"DNSName":"mac.tail1.ts.net."}}'"#)
        XCTAssertEqual(Tailscale.state(path), .ready(host: "mac.tail1.ts.net"))
    }

    func testReadsWhatTailscaleSays() {
        func read(_ text: String) -> TailscaleServe.Event? { TailscaleServe.read(text, host: "mac.ts.net", port: 5000) }
        XCTAssertEqual(read("Available within your tailnet:\n\nhttps://mac.ts.net:5000/\n|-- proxy http://127.0.0.1:5000"), .ready(URL(string: "https://mac.ts.net:5000/")!))
        XCTAssertEqual(read("To enable, visit:\n\n  https://login.tailscale.com/f/serve?node=x"), .permission(URL(string: "https://login.tailscale.com/f/serve?node=x")!))
        XCTAssertNil(read("https://evil.example/ https://mac.ts.net:5000.evil.example/ https://login.tailscale.com.evil.example/"))
    }

    /// The offer ends with `stop`, with the object, and is reported when it ends by itself.
    func testOfferNeverOutlivesItsOwner() async throws {
        let mark = folder.appendingPathComponent("pid")
        let path = try program("echo $$ > '\(mark.path)'; echo \"$@\"; echo https://mac.ts.net:5000/; exec sleep 60")
        func running() throws -> Bool { kill(try XCTUnwrap(Int32(String(contentsOf: mark, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines))), 0) == 0 }
        for explicit in [true, false] {
            let ready = expectation(description: "ready")
            var serve: TailscaleServe? = TailscaleServe()
            try serve?.start(path, host: "mac.ts.net", port: 5000) { event in
                if case .ready = event { ready.fulfill() } else { XCTFail("\(event)") }
            }
            await fulfillment(of: [ready], timeout: 5)
            XCTAssertTrue(try running())
            if explicit { serve?.stop() }
            serve = nil
            for _ in 0..<60 where try running() { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertFalse(try running())
        }
        let ended = expectation(description: "ended")
        let serve = TailscaleServe()
        try serve.start(try program("echo no permission; exit 1"), host: "mac.ts.net", port: 5000) { event in
            if case .ended = event { ended.fulfill() }
        }
        await fulfillment(of: [ended], timeout: 5)
    }

    func testOnlyTheSharedNameIsAnswered() throws {
        let layout = CorePathLayout(root: folder.appendingPathComponent("home"))
        let db = try ToolulaDatabase(layout: layout)
        _ = try WorkspaceManager(store: db, layout: layout).addProject(path: folder.path, kind: .folder)
        let tree = try XCTUnwrap(db.listWorktrees().first)
        let agent = AgentSession(worktreeId: tree.id, provider: .codex)
        try db.saveAgentSession(agent)
        let share = try RemoteWorkspace(db: db, worktree: tree.id, session: agent.id, terminal: nil, writable: false)
        let server = PelorusDaemonServer(db: db, layout: layout, port: 0, remote: share)
        let url = try server.start().baseURLString
        defer { server.stop() }
        func status(_ headers: String...) throws -> String {
            let process = Process(), pipe = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
            process.arguments = ["-s", "-o", "/dev/null", "-w", "%{http_code}"] + headers.flatMap { ["-H", $0] } + [url + "/"]
            process.standardOutput = pipe
            try process.run()
            return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        }
        XCTAssertEqual(try status(), "200")
        XCTAssertEqual(try status("Host: mac.ts.net:5000"), "403")
        server.allow(authority: "mac.ts.net:5000")
        XCTAssertEqual(try status("Host: mac.ts.net:5000"), "200")
        XCTAssertEqual(try status("Host: mac.ts.net:5000", "Origin: https://mac.ts.net:5000"), "200")
        XCTAssertEqual(try status("Host: mac.ts.net:5000", "Origin: https://evil.example"), "403")
        XCTAssertEqual(try status("Host: evil.example"), "403")
        XCTAssertEqual(try status("Host: mac.ts.net:5000", "Tailscale-Funnel-Request: ?1"), "403")
    }

    func testSavedServers() throws {
        let file = folder.appendingPathComponent("config")
        try "Host studio build-1\n  HostName 10.0.0.2\nhost *.example.com !bad\nHost=nas\nHost studio\nMatch host x\n".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(SSHWorkspace.savedHosts(file), ["studio", "build-1", "nas"])
        XCTAssertEqual(SSHWorkspace.savedHosts(folder.appendingPathComponent("none")), [])
    }
}
