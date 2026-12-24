import WebKit
import XCTest
@testable import ToolulaAI

@MainActor
final class BrowserLogTests: XCTestCase {
    private func wait(_ limit: Double = 8, _ ready: () -> Bool, line: UInt = #line) async {
        let end = Date().addingTimeInterval(limit)
        while !ready(), Date() < end { try? await Task.sleep(for: .milliseconds(30)) }
        XCTAssertTrue(ready(), line: line)
    }

    func testErrorsConsoleAndCode() async throws {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 400, height: 300), configuration: config), log = BrowserLog()
        log.attach(web)
        web.loadHTMLString("<title>a</title><script>console.log('early');function boom(){nope()}</script><script>boom()</script>", baseURL: nil)
        await wait { log.entries.contains { $0.level == .error } }
        XCTAssertEqual(log.problems, 1)
        // The page's own output is not touched until the panel is open.
        XCTAssertFalse(log.entries.contains { $0.text == "early" })
        log.record(); log.record()
        log.run("console.log('hi', {a: 1}); console.warn('w'); console.log('x'); console.log('x'); Promise.reject(new Error('no')); 41 + 1")
        await wait { log.entries.contains { $0.text.contains("Unhandled rejection: no") } && log.entries.contains { $0.level == .result } }
        XCTAssertTrue(log.entries.contains { $0.level == .log && $0.text == "hi {\"a\":1}" })
        XCTAssertEqual(log.entries.first { $0.text == "x" }?.count, 2)
        XCTAssertEqual(log.entries.first { $0.level == .result }?.text, "42")
        log.run("let =")
        await wait { log.entries.last?.level == .error }
        // Recording goes on after a reload.
        log.clear()
        web.loadHTMLString("<title>b</title><script>console.info('again')</script>", baseURL: nil)
        await wait { log.entries.contains { $0.level == .info && $0.text == "again" } }
        for i in 0..<700 { log.add(.log, "\(i)") }
        XCTAssertEqual(log.entries.count, BrowserLog.limit)
    }

    func testRequestsAndDraft() async throws {
        // A small server on this Mac: one page, one missing file.
        let server = Process(), folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { server.terminate(); try? FileManager.default.removeItem(at: folder) }
        try Data("<title>p</title><script>fetch('/missing.json?key=secret');const x=new XMLHttpRequest();x.open('GET','index.html');x.send()</script><script src='/app.js'></script>".utf8).write(to: folder.appendingPathComponent("index.html"))
        try Data("function start() {\n  missingThing();\n}\nstart();\n".utf8).write(to: folder.appendingPathComponent("app.js"))
        let port = Int.random(in: 20_000..<60_000)
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = ["-m", "http.server", String(port), "--bind", "127.0.0.1", "--directory", folder.path]
        server.standardError = FileHandle.nullDevice; server.standardOutput = FileHandle.nullDevice
        try server.run()
        let url = URL(string: "http://127.0.0.1:\(port)/")!
        for _ in 0..<100 { if (try? await URLSession.shared.data(from: url)) != nil { break }; try await Task.sleep(for: .milliseconds(50)) }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 400, height: 300), configuration: config), log = BrowserLog()
        log.attach(web)
        log.record()
        web.load(URLRequest(url: url))
        await wait { log.loads.contains { $0.url.contains("missing.json") && $0.status > 0 } && log.loads.contains { $0.url.contains("index.html") && $0.status > 0 } }
        print("loads", log.loads)
        XCTAssertEqual(log.loads.first { $0.url.contains("missing.json") }?.status, 404)
        XCTAssertEqual(log.loads.first { $0.url.contains("index.html") }?.status, 200)
        await wait { log.entries.contains { $0.level == .error } }
        print("loads", log.entries)
        let error = log.entries.first { $0.level == .error }
        XCTAssertTrue(error?.text.contains("missingThing") == true)
        XCTAssertTrue(error?.place.contains("/app.js:2") == true)
        XCTAssertEqual(log.problems, 2)
        let draft = log.draft(url: url.absoluteString + "?token=1")
        XCTAssertTrue(draft.contains("404 http://127.0.0.1:\(port)/missing.json"), draft)
        XCTAssertFalse(draft.contains("secret") || draft.contains("token"))
    }

    func testDiagrams() async throws {
        let renderer = MermaidRenderer()
        renderer.library = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources/mermaid.min.js")
        let codes = ["graph TD\n A[Start] --> B{Ok?}\n B -->|yes| C[Done]", "sequenceDiagram\n Alice->>Bob: Hi\n Bob-->>Alice: Hello", "pie title Pets\n \"Dogs\" : 3\n \"Cats\" : 2",
                     "classDiagram\n Animal <|-- Duck\n Animal : +int age", "stateDiagram-v2\n [*] --> Idle\n Idle --> [*]", "erDiagram\n USER ||--o{ PHOTO : has", "gantt\n title Plan\n dateFormat YYYY-MM-DD\n section A\n One :a1, 2026-01-01, 5d"]
        for code in codes {
            let image = try await renderer.image(code, dark: false)
            XCTAssertGreaterThan(image.size.width, 40, code); XCTAssertGreaterThan(image.size.height, 40, code)
        }
        do { _ = try await renderer.image("graph TD\n A[", dark: true); XCTFail("wrong syntax") } catch { print("diagram error:", error.localizedDescription); XCTAssertFalse(error.localizedDescription.isEmpty) }
        // Still works after an error, and several at once.
        async let a = renderer.image("graph LR\n X --> Y", dark: true), b = renderer.image("graph LR\n X --> Z", dark: true)
        _ = try await (a, b)
        do { _ = try await renderer.image(String(repeating: "a", count: 60_000), dark: true); XCTFail("too long") } catch {}
        renderer.library = nil
        XCTAssertTrue(MermaidRenderer.handles("Mermaid"))
    }
}
