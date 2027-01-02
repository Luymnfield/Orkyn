import CryptoKit
@testable import ToolulaCore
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
        // A second, isolated browser watches the same pending approval. Changes to
        // access must redraw the controls even when the approval ID is unchanged.
        let secondConfig = WKWebViewConfiguration()
        secondConfig.websiteDataStore = .nonPersistent()
        let second = WKWebView(frame: web.frame, configuration: secondConfig)
        let firstID = try XCTUnwrap(share.devices.first?.id)
        second.load(URLRequest(url: URL(string: address + "#" + share.invite(readOnly: true))!))
        func waitSecond(_ condition: String) async throws {
            for _ in 0..<120 {
                if (try? await second.evaluateJavaScript(condition) as? Bool) == true { return }
                try await Task.sleep(for: .milliseconds(50))
            }
            throw NSError(domain: "SecondDevice", code: 1, userInfo: [NSLocalizedDescriptionKey: condition])
        }
        try await waitSecond("!busy && $('reviews').children.length===1 && !$('reviews').querySelector('button') && $('compose').hidden")
        let secondID = try XCTUnwrap(share.devices.first(where: { $0.id != firstID })?.id)
        share.setWritable(true, for: secondID)
        _ = try await second.evaluateJavaScript("void run()")
        try await waitSecond("!busy && document.querySelectorAll('article button').length===2 && !$('compose').hidden")
        share.setWritable(false, for: secondID)
        _ = try await second.evaluateJavaScript("void run()")
        try await waitSecond("!busy && !document.querySelector('article button') && $('compose').hidden")
        share.revoke(secondID)
        _ = try await second.evaluateJavaScript("void run()")
        try await waitSecond("$('main').hidden && $('reviews').children.length===0")
        XCTAssertEqual(share.devices.map(\.id), [firstID])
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

    @MainActor func testWebKitMobileDiffEditConflictAndCommit() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("orkyn-mob-dev-\(UUID().uuidString)")
        let repo = root.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func git(_ args: [String]) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = ["-c", "user.name=Demo", "-c", "user.email=demo@example.invalid", "-c", "commit.gpgSign=false"] + args
            p.currentDirectoryURL = repo
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try? p.run()
            p.waitUntilExit()
        }
        git(["init", "-q", "-b", "main"])
        try Data("line 1\n".utf8).write(to: repo.appendingPathComponent("notes.md"))
        git(["add", "notes.md"])
        git(["commit", "-q", "-m", "initial"])

        let layout = CorePathLayout(root: root.appendingPathComponent("app"))
        let db = try ToolulaDatabase(layout: layout)
        let project = try WorkspaceManager(store: db, layout: layout).addProject(path: repo.path, kind: .git)
        let tree = try XCTUnwrap(db.listWorktrees(projectId: project.id).first)
        let agent = AgentSession(worktreeId: tree.id, provider: .codex)
        try db.saveAgentSession(agent)
        let share = try RemoteWorkspace(db: db, worktree: tree.id, session: agent.id, terminal: nil,
                                        writable: true, allowFiles: true, allowGit: true, allowWorkspace: true)
        let server = PelorusDaemonServer(db: db, layout: layout, port: 0, remote: share)
        let address = try server.start().baseURLString
        defer { server.stop() }

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 375, height: 780), configuration: config)
        web.load(URLRequest(url: URL(string: address)!))
        func wait(_ condition: String) async throws {
            for _ in 0..<120 {
                if (try? await web.evaluateJavaScript(condition) as? Bool) == true { return }
                try await Task.sleep(for: .milliseconds(50))
            }
            throw NSError(domain: "RemotePageDev", code: 1, userInfo: [NSLocalizedDescriptionKey: condition])
        }
        try await wait("typeof run==='function'")
        _ = try await web.evaluateJavaScript("window.alert=()=>{};window.confirm=()=>true;$('code').value='\(share.invite())';$('pair').click()")
        try await wait("!$('main').hidden && !$('filesSection').hidden && !$('gitSection').hidden && !busy")
        try await wait("['可以操作','Control enabled','Steuerung erlaubt'].includes($('access').textContent)")
        _ = try await web.evaluateJavaScript("$('fileList').querySelector('button').click()")
        try await wait("!$('fileEditor').hidden && $('fileText').value==='line 1\\n'")
        _ = try await web.evaluateJavaScript("$('fileText').value='line 2\\n';$('fileText').dispatchEvent(new Event('input'));$('fileSave').click()")
        try await wait("!busy && $('fileDirty').hidden")
        XCTAssertEqual(try String(contentsOf: repo.appendingPathComponent("notes.md"), encoding: .utf8), "line 2\n")

        // Open Git diff, inspect, capture screenshots, then stage and commit.
        try await wait("$('gitList').querySelectorAll('button.path').length===1")
        _ = try await web.evaluateJavaScript("$('gitList').querySelector('button.path').click()")
        try await wait("!$('gitDiff').hidden && $('gitDiff').textContent.includes('+line 2')")
        if let folder = ProcessInfo.processInfo.environment["ORKYN_PREVIEW_DIR"] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            for dark in [false, true] {
                web.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                try await Task.sleep(for: .milliseconds(250))
                let rep = try await web.takeSnapshot(configuration: nil)
                if let tiff = rep.tiffRepresentation, let bmp = NSBitmapImageRep(data: tiff),
                   let png = bmp.representation(using: .png, properties: [:]) {
                    try png.write(to: URL(fileURLWithPath: folder).appendingPathComponent(dark ? "phone-dev-dark.png" : "phone-dev-light.png"))
                }
            }
        }
        let widthOK = try await web.evaluateJavaScript("document.body.scrollWidth <= innerWidth")
        XCTAssertEqual(widthOK as? Bool, true)

        // Stage and commit from phone DOM.
        _ = try await web.evaluateJavaScript("Array.from($('gitList').querySelectorAll('button.mini')).pop().click()")
        try await wait("!busy && !$('gitCommitBox').hidden")
        _ = try await web.evaluateJavaScript("$('commitMsg').value='Update notes from phone';$('commitBtn').click()")
        try await wait("!busy && $('gitCommitBox').hidden && $('commitMsg').value===''")

        // A clean editor follows changes. An in-progress draft stays local.
        try Data("new base".utf8).write(to: repo.appendingPathComponent("notes.md"))
        _ = try await web.evaluateJavaScript("void run()")
        try await wait("!busy && $('fileText').value==='new base' && $('fileChanged').hidden")
        _ = try await web.evaluateJavaScript("$('fileText').value='my draft';updateDirty()")
        try Data("another edit".utf8).write(to: repo.appendingPathComponent("notes.md"))
        _ = try await web.evaluateJavaScript("void run()")
        try await wait("!busy && $('fileText').value==='my draft' && !$('fileChanged').hidden")

        // Trigger external conflict on save: phone draft must be preserved intact.
        try Data("external win\n".utf8).write(to: repo.appendingPathComponent("notes.md"))
        _ = try await web.evaluateJavaScript("$('fileText').value='my unsaved draft\\n';$('fileText').dispatchEvent(new Event('input'));$('fileSave').click()")
        try await wait("!busy && !$('fileDirty').hidden")
        let draftText = try await web.evaluateJavaScript("$('fileText').value") as? String
        XCTAssertEqual(draftText, "my unsaved draft\n")
        XCTAssertEqual(try String(contentsOf: repo.appendingPathComponent("notes.md"), encoding: .utf8), "external win\n")
        _ = try await web.evaluateJavaScript("dispatchEvent(new Event('offline'));$('taskGoal').value='Review changes';$('createTree').click()")
        XCTAssertEqual(try db.listWorktrees(projectId: project.id).count, 1)
        _ = try await web.evaluateJavaScript("dispatchEvent(new Event('online'))")
        try await wait("!busy && $('network').hidden && !$('workspace').hidden")
        _ = try await web.evaluateJavaScript("$('createTree').click()")
        try await wait("!busy && $('newTree').hidden && $('createdTree').textContent.includes('mobile-')")
        let trees = try db.listWorktrees(projectId: project.id)
        XCTAssertEqual(trees.count, 2)
        let fork = try XCTUnwrap(trees.first { $0.id != tree.id })
        XCTAssertEqual(try String(contentsOfFile: fork.path + "/notes.md", encoding: .utf8), "line 2\n")
        let requests = try AgentRuntime(store: db).reviews()
        XCTAssertEqual(requests.count, 1)
        XCTAssertNotEqual(requests.first?.sessionId, agent.id)
        try await wait("$('reviews').children.length===0 && $('fileText').value==='my unsaved draft\\n'")
        _ = try await web.evaluateJavaScript("$('leave').click()")
        try await wait("$('main').hidden && $('taskGoal').value===''")
        XCTAssertTrue(share.devices.isEmpty)
    }
}

extension RemotePageTests {
    @MainActor func testPairedPhoneApprovesOnlyWorkflowStep() async throws {
        _ = NSApplication.shared
        let layout = CorePathLayout(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: layout.root) }
        let db = try ToolulaDatabase(layout: layout)
        let project = try WorkspaceManager(store: db, layout: layout).addProject(path: layout.root.path, kind: .folder)
        let tree = try XCTUnwrap(db.listWorktrees(projectId: project.id).first)
        var run = try TeamWorkflow(goal: "private", steps: [
            .init(member: "a", name: "Team", task: "Review <tag>", configuration: "secret", approval: true, condition: "")
        ])
        let store = try WorkflowStore(db)
        try store.save(&run)
        let share = try RemoteWorkspace(db: db, worktree: tree.id, session: nil, terminal: nil, writable: true, workflow: run.id)
        let server = PelorusDaemonServer(db: db, layout: layout, port: 0, remote: share)
        let address = try server.start().baseURLString
        defer { server.stop() }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 375, height: 730), configuration: config)
        web.load(URLRequest(url: URL(string: address + "#" + share.invite())!))
        for _ in 0..<120 {
            if (try? await web.evaluateJavaScript("!busy && $('reviews').querySelectorAll('button').length===2") as? Bool) == true { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let shown = try await web.evaluateJavaScript("$('reviews').textContent.includes('Review <tag>') && $('chat').hidden && $('shell').hidden")
        XCTAssertEqual(shown as? Bool, true)
        _ = try await web.evaluateJavaScript("window.confirm=()=>true;$('reviews').querySelectorAll('button')[1].click()")
        for _ in 0..<100 {
            if try store.list().first?.state == .ready { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("No approval")
    }

    @MainActor func testPhoneShowsFilesAndKeepsWhatIsTyped() async throws {
        _ = NSApplication.shared
        let layout = CorePathLayout(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: layout.root) }
        let db = try ToolulaDatabase(layout: layout), store = try WorkflowStore(db), files = WorkflowFiles(db)
        func flow(_ goal: String, _ handed: [TeamWorkflow.File]) throws -> TeamWorkflow {
            var run = try TeamWorkflow(goal: goal, steps: [.init(member: goal, name: "Writer", task: "write", configuration: "", approval: false, condition: "", check: .init(criteria: "A title, three points and a link", owner: true))])
            try run.begin(); try run.accepted("1"); try run.finish("Faster photo sorting. <b>Draft</b>", files: handed)
            return run
        }
        let picture = NSImage(size: NSSize(width: 320, height: 160), flipped: false) { NSColor.systemTeal.setFill(); $0.fill(); return true }
        let png = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(picture.tiffRepresentation))?.representation(using: .png, properties: [:]))
        let folder = layout.root.appendingPathComponent("WorkflowFiles/out/task-1")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let handed = try [("page.html", Data("<script>document.title='bad'</script>".utf8)), ("cover.png", png)].map { name, data -> TeamWorkflow.File in
            try data.write(to: folder.appendingPathComponent(name))
            return .init(name: name, size: data.count, sha: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(), key: "task-1")
        }
        XCTAssertEqual(files.url(handed[0]).path, folder.appendingPathComponent("page.html").path)
        var run = try flow("Release 1.9", handed)
        try store.save(&run)
        let share = try RemoteWorkspace(db: db, worktree: "", session: nil, terminal: nil, writable: true, allWorkflows: true, notices: URL(string: "https://ntfy.sh/orkyn-0123456789abcdef"))
        let server = PelorusDaemonServer(db: db, layout: layout, port: 0, remote: share)
        let address = try server.start().baseURLString
        defer { server.stop() }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 375, height: 1250), configuration: config)
        web.load(URLRequest(url: URL(string: address + "#" + share.invite())!))
        func wait(_ condition: String) async throws {
            for _ in 0..<160 {
                if (try? await web.evaluateJavaScript(condition) as? Bool) == true { return }
                try await Task.sleep(for: .milliseconds(50))
            }
            throw NSError(domain: "RemotePage", code: 1, userInfo: [NSLocalizedDescriptionKey: condition])
        }
        try await wait("!busy && document.querySelectorAll('.file').length===2")
        try await wait("$('reviews').textContent.includes('<b>Draft</b>') && $('topic').textContent==='orkyn-0123456789abcdef'")
        _ = try await web.evaluateJavaScript("window.confirm=()=>true;document.querySelectorAll('.file').forEach(b=>b.click())")
        try await wait("$('reviews').textContent.includes(\"document.title='bad'\") && document.querySelector('article img')?.naturalWidth>0 && document.querySelectorAll('a.save').length===2")
        try await wait("document.title==='Orkyn'")
        _ = try await web.evaluateJavaScript("(()=>{const r=document.querySelector('article textarea');r.value='Shorter title';r.oninput()})()")
        if let out = ProcessInfo.processInfo.environment["ORKYN_TEST_PICTURES"] {
            let shot = try await web.takeSnapshot(configuration: nil)
            try NSBitmapImageRep(data: XCTUnwrap(shot.tiffRepresentation))?.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out).appendingPathComponent("phone-page.png"))
        }
        // News about another workflow leaves the draft alone.
        var other = try flow("Newsletter", [])
        try store.save(&other)
        // A page in the background does not refresh by itself.
        _ = try await web.evaluateJavaScript("run();0")
        try await wait("document.querySelectorAll('article').length===2")
        try await wait("[...document.querySelectorAll('article')].find(a=>a.textContent.includes('Release 1.9')).querySelector('textarea').value==='Shorter title'")
        _ = try await web.evaluateJavaScript("[...document.querySelectorAll('article')].find(a=>a.textContent.includes('Release 1.9')).querySelector('textarea~button').click()")
        for _ in 0..<100 {
            if let now = try store.list().first(where: { $0.id == run.id }), now.current.feedback == "Shorter title" { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("Not sent back")
    }
}
