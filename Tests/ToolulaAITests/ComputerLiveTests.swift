import AppKit
import XCTest
@testable import ToolulaAI
@testable import ToolulaCore

/// Moves the real mouse and types for real, in one TextEdit document. Opt in with ORKYN_COMPUTER_TEST=1 while nobody uses the computer.
/// ORKYN_COMPUTER_AGENT=1 also lets a real model do it (needs ORKYN_HELPER and an isolated TOOLULA_TEST_HOME).
@MainActor
final class ComputerLiveTests: XCTestCase {
    private let env = ProcessInfo.processInfo.environment
    private let editor = "com.apple.TextEdit"
    private var folder: URL!
    private var file: URL!
    private var mouse = CGPoint.zero
    private var before: NSRunningApplication?
    private var wasRunning = false

    private func open(_ name: String, _ text: String) async throws -> AXUIElement {
        folder = URL(fileURLWithPath: "/tmp/orkyn-live-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        file = folder.appendingPathComponent(name)
        try text.write(to: file, atomically: true, encoding: .utf8)
        mouse = CGEvent(source: nil)?.location ?? .zero
        before = NSWorkspace.shared.frontmostApplication
        wasRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: editor).isEmpty
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = ["-b", editor, file.path]
        try p.run()
        for _ in 0..<100 {
            try await Task.sleep(for: .milliseconds(100))
            if let window = window() {
                var origin = CGPoint(x: 200, y: 120), size = CGSize(width: 700, height: 500)
                AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, AXValueCreate(.cgPoint, &origin)!)
                AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, AXValueCreate(.cgSize, &size)!)
                try await Task.sleep(for: .milliseconds(500))
                return window
            }
        }
        throw ComputerActions.Failure("TextEdit did not open the document.")
    }

    private func window() -> AXUIElement? {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: editor).first,
              let windows = ComputerControl.attr(AXUIElementCreateApplication(app.processIdentifier), kAXWindowsAttribute) as? [AXUIElement] else { return nil }
        return windows.first { ComputerControl.str($0, kAXTitleAttribute)?.contains(file.deletingPathExtension().lastPathComponent) == true }
    }

    private func close() {
        // Only this test's own window. TextEdit has saved the file, or saves it now.
        if let window = window(), let button = ComputerControl.attr(window, kAXCloseButtonAttribute) {
            AXUIElementPerformAction(button as! AXUIElement, kAXPressAction as CFString)
        }
        if !wasRunning { NSRunningApplication.runningApplications(withBundleIdentifier: editor).first?.terminate() }
        CGWarpMouseCursorPosition(mouse)
        before?.activate()
    }

    private func saved() -> String { (try? String(contentsOf: file, encoding: .utf8)) ?? "" }

    func testActions() async throws {
        guard env["ORKYN_COMPUTER_TEST"] == "1" else { return }
        _ = NSApplication.shared
        let lines = (1...120).map { "row \($0) alpha beta" }.joined(separator: "\n")
        _ = try await open("orkyn-live-actions.txt", lines)
        defer { close() }
        var asked: [String] = []
        let hands = ComputerActions { scope in
            switch scope {
            case .screen: break
            case .app(let app) where app.id == "com.apple.TextEdit": if !asked.contains(app.id) { asked.append(app.id) }
            case .app(let app): throw ComputerActions.Failure("Refused in this test: \(app.name)")
            case .systemKeys(let keys): throw ComputerActions.Failure("Refused in this test: \(keys)")
            }
        }
        func at(_ x: CGFloat, _ y: CGFloat) -> [Double] {
            let shot = hands.shot!
            return [(x - shot.frame.minX) / shot.frame.width * shot.size.width, (y - shot.frame.minY) / shot.frame.height * shot.size.height]
        }
        func step(_ name: String, _ arguments: [String: Any]) async throws -> Data? {
            let start = Date(), (text, picture) = try await hands.perform(arguments)
            print("LIVE \(name): \(text.prefix(90)) \(picture.map { "\($0.count / 1024) KB " } ?? "")\(Int(Date().timeIntervalSince(start) * 1000)) ms")
            return picture
        }
        func area() -> AXUIElement? { ComputerControl.attr(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute).map { $0 as! AXUIElement } }
        func selection() -> String { area().flatMap { ComputerControl.str($0, kAXSelectedTextAttribute) } ?? "" }

        let shot = try await step("screenshot", ["action": "screenshot"])
        XCTAssertGreaterThan(shot?.count ?? 0, 10_000)
        _ = try await step("click", ["action": "left_click", "coordinate": at(500, 300)])
        XCTAssertEqual(NSWorkspace.shared.frontmostApplication?.bundleIdentifier, editor)
        let cursor = CGEvent(source: nil)?.location ?? .zero
        XCTAssertEqual(cursor.x, 500, accuracy: 2); XCTAssertEqual(cursor.y, 300, accuracy: 2)
        _ = try await step("double click", ["action": "double_click", "coordinate": at(212, 300)])
        XCTAssertEqual(selection(), "row")
        _ = try await step("triple click", ["action": "triple_click", "coordinate": at(212, 300)])
        XCTAssertTrue(selection().hasPrefix("row ") && selection().contains("beta"), selection())
        _ = try await step("drag", ["action": "left_click_drag", "start_coordinate": at(208, 250), "coordinate": at(300, 330)])
        XCTAssertGreaterThan(selection().split(separator: "\n").count, 2, selection())
        _ = try await step("zoom", ["action": "zoom", "region": at(200, 120) + at(550, 320)])
        func top() -> CGFloat? {
            guard let area = area(), let range = ComputerControl.attr(area, "AXVisibleCharacterRange") else { return nil }
            var r = CFRange(); AXValueGetValue(range as! AXValue, .cfRange, &r); return CGFloat(r.location)
        }
        let from = top()
        _ = try await step("scroll", ["action": "scroll", "coordinate": at(400, 400), "scroll_direction": "down", "scroll_amount": 15])
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertGreaterThan(top() ?? 0, from ?? .infinity)
        _ = try await step("select all", ["action": "key", "text": "cmd+a"])
        let typed = "Orkyn 真实输入 ✅ 👩‍👩‍👧 Größe\nsecond line, typed by the test"
        _ = try await step("type", ["action": "type", "text": typed])
        _ = try await step("save", ["action": "key", "text": "cmd+s"])
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertEqual(saved(), typed)
        do { _ = try await step("spotlight", ["action": "key", "text": "cmd+space"]); XCTFail("must ask first") } catch { print("LIVE system keys refused as expected") }
        XCTAssertEqual(asked, [editor])
    }

    /// The user presses Esc ten seconds after the last action, while the model still thinks. ORKYN_ESC is a program that posts Esc.
    func testEscapeWhileThinking() async throws {
        guard env["ORKYN_COMPUTER_TEST"] == "1", let esc = env["ORKYN_ESC"] else { return }
        _ = NSApplication.shared
        _ = try await open("orkyn-live-esc.txt", "Esc test")
        defer { close() }
        let control = ComputerControl.shared
        var stopped = false
        control.stopHandler = { stopped = true }
        control.stillWorking = { true }
        control.begin("TextEdit", "test")
        defer { control.stopHandler = nil; control.end() }
        func pump(_ seconds: Double) async throws {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end, !stopped {
                while let event = NSApplication.shared.nextEvent(matching: .any, until: nil, inMode: .default, dequeue: true) { NSApplication.shared.sendEvent(event) }
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        try await pump(10)
        XCTAssertFalse(stopped)
        XCTAssertNotNil(control.activeApp)
        // Esc must not reach another app.
        guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier == editor else { return XCTFail("TextEdit is not in front") }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: esc)
        let sent = Date()
        try p.run()
        try await pump(4)
        print("LIVE esc stopped", stopped, Int(Date().timeIntervalSince(sent) * 1000), "ms")
        XCTAssertTrue(stopped)
        XCTAssertNil(control.activeApp)
    }

    func testAgentWorks() async throws {
        guard env["ORKYN_COMPUTER_AGENT"] == "1", let helper = env["ORKYN_HELPER"], let home = env["TOOLULA_TEST_HOME"], !home.isEmpty else { return }
        _ = NSApplication.shared
        let db = try XCTUnwrap(CoreBridge.shared.database), runtime = AgentRuntime(store: db)
        AgentToolHost.shared.start()
        defer { AgentToolHost.shared.stop() }
        let work = URL(fileURLWithPath: home).appendingPathComponent("live")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let project = try WorkspaceManager(store: db).addProject(path: work.path, kind: .folder)
        var session = AgentSession(worktreeId: try XCTUnwrap(db.listWorktrees(projectId: project.id).first).id, provider: .claude)
        session.model = env["ORKYN_TOOL_MODEL"] ?? "opus"
        _ = try await open("orkyn-live-agent.txt", "Shopping list\n- bread\n- milk\n")
        defer { close() }
        let name = try XCTUnwrap(NSRunningApplication.runningApplications(withBundleIdentifier: editor).first?.localizedName)
        let allowed = [String(localized: "操作电脑"), String(localized: "查看屏幕"), String(localized: "操作「\(name)」")]
        let start = Date()
        _ = try runtime.submit(session, prompt: "TextEdit shows the document orkyn-live-agent.txt. Using only Orkyn's computer tool (real mouse and keyboard), change the word milk to coffee, add a last line \"- 苹果\", and save with cmd+s. Check with a screenshot. Touch no other app, and do not use the shell or file tools. Then answer in one short line.", launch: {})
        let worker = Process()
        worker.executableURL = URL(fileURLWithPath: helper)
        worker.arguments = ["runtime", "agent-drain"]
        try worker.run()
        defer { if worker.isRunning { worker.terminate() } }
        var asked: [String] = []
        for _ in 0..<1500 {
            for request in try runtime.reviews() {
                asked.append(request.tool)
                try runtime.decide(request.id, allow: allowed.contains(request.tool))
            }
            session = try XCTUnwrap(db.agentSession(id: session.id, worktreeId: session.worktreeId))
            if !session.busy { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        if session.busy { try runtime.cancel(session.id) }
        for entry in session.entries.dropFirst() { print("LIVE", entry.kind.rawValue, entry.text.prefix(200), "|", entry.detail.prefix(140).replacingOccurrences(of: "\n", with: " ")) }
        print("LIVE agent \(Int(Date().timeIntervalSince(start))) s, asked", asked, "\nLIVE file:", saved())
        XCTAssertFalse(session.busy)
        XCTAssertEqual(saved().trimmingCharacters(in: .whitespacesAndNewlines), "Shopping list\n- bread\n- coffee\n- 苹果")
    }
}
