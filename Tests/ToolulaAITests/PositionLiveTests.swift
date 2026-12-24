import AVFoundation
import XCTest
@testable import ToolulaAI
@testable import ToolulaCore

/// Opt-in: one real shift. ORKYN_SHIFT_TEST=1, ORKYN_HELPER, ORKYN_SHIFT_PROJECT and TOOLULA_TEST_HOME.
@MainActor
final class PositionLiveTests: XCTestCase {
    func testShift() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["ORKYN_SHIFT_TEST"] == "1", let helper = env["ORKYN_HELPER"], let project = env["ORKYN_SHIFT_PROJECT"],
              let home = env["TOOLULA_TEST_HOME"], !home.isEmpty else { return }
        _ = NSApplication.shared
        let db = try XCTUnwrap(CoreBridge.shared.database), core = Positions(store: db)
        AgentToolHost.shared.start()
        defer { AgentToolHost.shared.stop() }
        var position = Position(name: "市场部经理", mission: env["ORKYN_SHIFT_MISSION"] ?? "写一条产品介绍。")
        position.metric = "GitHub 下载量"
        position.target = 500
        position.deadline = Date().addingTimeInterval(30 * 86400)
        if !project.isEmpty { position.projectPath = project }
        if let links = env["ORKYN_SHIFT_LINKS"] { position.autonomous = true; position.active = true; position.links = links }
        position.model = env["ORKYN_TOOL_MODEL"] ?? "sonnet"
        position.shiftUSD = 1
        position = try core.save(position)
        let shift = try core.start(position.id, launch: {})
        let worker = Process()
        worker.executableURL = URL(fileURLWithPath: helper)
        worker.arguments = ["runtime", "agent-drain"]
        try worker.run()
        defer { if worker.isRunning { worker.terminate() } }
        var ended: PositionShift?
        for _ in 0..<800 where ended == nil {
            XCTAssertTrue(try AgentRuntime(store: db).reviews().isEmpty, "a shift must never wait for an answer")
            ended = try core.sync().first
            try await Task.sleep(for: .milliseconds(500))
        }
        let session = try XCTUnwrap(db.agentSession(id: shift.session, worktreeId: position.worktreeId))
        for entry in session.entries.dropFirst() { print("LIVE", entry.kind.rawValue, entry.text.prefix(300), "|", entry.detail.prefix(200).replacingOccurrences(of: "\n", with: " ")) }
        print("LIVE shift", ended as Any)
        print("LIVE tasks", try core.tasks(position.id), "\nLIVE metrics", try core.metrics(position.id), "\nLIVE proposals", try core.proposals(position.id))
        XCTAssertEqual(ended?.status, .done)
        guard position.autonomous, try !core.toCheck().isEmpty else { return }
        // The independent check, then the outbox of the test home instead of X.
        let check = try core.start(position.id, .check, launch: {})
        worker.waitUntilExit()
        let second = Process()
        second.executableURL = worker.executableURL
        second.arguments = worker.arguments
        try second.run()
        defer { if second.isRunning { second.terminate() } }
        ended = nil
        for _ in 0..<800 where ended == nil {
            ended = try core.sync().first
            try await Task.sleep(for: .milliseconds(500))
        }
        for entry in try XCTUnwrap(db.agentSession(id: check.session, worktreeId: position.worktreeId)).entries.dropFirst() { print("LIVE check", entry.kind.rawValue, entry.text.prefix(300), "|", entry.detail.prefix(160).replacingOccurrences(of: "\n", with: " ")) }
        if let next = try core.toPublish().first { try core.publish(next, with: ServicePoster()) }
        for item in try core.proposals(position.id) { print("LIVE result", item.status, item.channel, "\n", item.body, "\n->", item.feedback) }
        print("LIVE spent", try core.spent(position.id))
    }

    /// One real shift of an engineer in a repository without GitHub. ORKYN_SHIFT_CODE=1, ORKYN_SHIFT_PROJECT is a throw-away repository.
    func testEngineer() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["ORKYN_SHIFT_CODE"] == "1", let helper = env["ORKYN_HELPER"], let project = env["ORKYN_SHIFT_PROJECT"], env["TOOLULA_TEST_HOME"]?.isEmpty == false else { return }
        let db = try XCTUnwrap(CoreBridge.shared.database), core = Positions(store: db)
        AgentToolHost.shared.start()
        defer { AgentToolHost.shared.stop() }
        var position = Position(name: "Engineer", mission: "Fix bugs in this project. Change one thing at a time and add a test.")
        (position.codes, position.opensPulls, position.publishes, position.makesMedia, position.web) = (true, false, false, false, false)
        (position.projectPath, position.testCommand) = (project, env["ORKYN_SHIFT_TESTS"] ?? "")
        (position.model, position.shiftUSD) = (env["ORKYN_TOOL_MODEL"] ?? "sonnet", 1)
        position = try core.save(position)
        let shift = try core.start(position.id, launch: {})
        let worker = Process()
        worker.executableURL = URL(fileURLWithPath: helper)
        worker.arguments = ["runtime", "agent-drain"]
        try worker.run()
        defer { if worker.isRunning { worker.terminate() } }
        var ended: PositionShift?
        for _ in 0..<800 where ended == nil {
            ended = try core.sync().first
            try await Task.sleep(for: .milliseconds(500))
        }
        for entry in try XCTUnwrap(db.agentSession(id: shift.session, worktreeId: position.worktreeId)).entries.dropFirst() { print("LIVE", entry.kind.rawValue, entry.text.prefix(300), "|", entry.detail.prefix(300).replacingOccurrences(of: "\n", with: " ")) }
        print("LIVE shift", ended as Any, "\nLIVE proposals", try core.proposals(position.id))
        XCTAssertEqual(ended?.status, .done)
        XCTAssertEqual(try core.proposals(position.id).first?.channel, Positions.pullRequest)
    }

    /// Two shifts: the second must act on what the owner said after the first. ORKYN_SHIFT_MEMORY=1.
    func testNextShiftListens() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["ORKYN_SHIFT_MEMORY"] == "1", let helper = env["ORKYN_HELPER"], env["TOOLULA_TEST_HOME"]?.isEmpty == false else { return }
        let db = try XCTUnwrap(CoreBridge.shared.database), core = Positions(store: db)
        AgentToolHost.shared.start()
        defer { AgentToolHost.shared.stop() }
        var position = Position(name: "市场部经理", mission: env["ORKYN_SHIFT_MISSION"] ?? "")
        position.metric = "Orkyn 下载量"
        position.repository = "Luymnfield/Orkyn"
        position.target = 500
        position.deadline = Date().addingTimeInterval(30 * 86400)
        position.model = env["ORKYN_TOOL_MODEL"] ?? "sonnet"
        position.shiftUSD = 1
        position = try core.save(position)
        let measured = position
        try await Task.detached { try core.measure(measured) }.value
        print("LIVE measured", try core.metrics(position.id))
        func shift() async throws -> PositionShift {
            let started = try core.start(position.id, launch: {})
            let worker = Process()
            worker.executableURL = URL(fileURLWithPath: helper)
            worker.arguments = ["runtime", "agent-drain"]
            try worker.run()
            for _ in 0..<600 {
                if let done = try core.sync().first { worker.waitUntilExit(); return done }
                try await Task.sleep(for: .milliseconds(300))
            }
            worker.terminate()
            return started
        }
        let first = try await shift()
        XCTAssertEqual(first.status, .done)
        let draft = try XCTUnwrap(core.proposals(position.id).first)
        print("LIVE first draft\n\(draft.body)\n")
        try core.decide(draft.id, .rejected, feedback: "太像广告。用一个具体场景开头，不要用感叹号。")
        try core.tell(position.id, "以后所有对外内容都用英文写，暂时不提价格。")
        let second = try await shift()
        XCTAssertEqual(second.status, .done)
        for item in try core.proposals(position.id) where item.status == .pending { print("LIVE second draft [\(item.channel)]\n\(item.body)\n") }
        print("LIVE second report\n\(second.report)\nLIVE spent", try core.spent(position.id))
    }

    func testSignInAnswer() {
        XCTAssertEqual(GoogleSignIn.answer("GET /?state=abc&code=4%2Fxyz HTTP/1.1", state: "abc"), "4/xyz")
        XCTAssertEqual(GoogleSignIn.answer("GET /?state=abc&error=access_denied HTTP/1.1", state: "abc"), "")
        for bad in ["GET /?state=other&code=1 HTTP/1.1", "GET /favicon.ico HTTP/1.1", "POST /?state=abc&code=1 HTTP/1.1", ""] { XCTAssertNil(GoogleSignIn.answer(bad, state: "abc"), bad) }
    }

    func testVideoIsWritten() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let position = Position(name: "a", mission: "b")
        func make(_ a: [String: Any]) async throws -> [[String: Any]] { try await PositionStudio.run("job_video", a, position: position, folder: folder) }
        let scenes: [[String: Any]] = [["headline": "Merge PDFs", "subtitle": "Without uploading them", "seconds": 2], ["headline": "再见，上传", "seconds": 2]]
        for bad in ["../a.mp4", "a.mov", "/tmp/a.mp4", ""] { do { _ = try await make(["file": bad, "scenes": scenes]); XCTFail(bad) } catch {} }
        do { _ = try await make(["file": "a.mp4", "scenes": [["headline": "x", "image": "/etc/hosts"]]]); XCTFail("foreign picture") } catch {}
        do { _ = try await PositionStudio.run("job_capture", ["url": "https://example.com", "file": "a.png"], position: position, folder: folder); XCTFail("no address is allowed") } catch {}
        let made = try await make(["file": "a.mp4", "scenes": scenes, "upright": true])
        XCTAssertEqual(made.count, 2)
        let asset = AVURLAsset(url: folder.appendingPathComponent("a.mp4"))
        let seconds = try await asset.load(.duration).seconds, track = try await asset.loadTracks(withMediaType: .video).first
        let size = try await track?.load(.naturalSize)
        XCTAssertEqual(seconds, 4, accuracy: 0.1)
        XCTAssertEqual(size, CGSize(width: 1080, height: 1920))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("a.jpg").path))
        func card(_ a: [String: Any]) async throws { _ = try await PositionStudio.run("job_image", a, position: position, folder: folder) }
        for bad: [String: Any] in [["file": "a.jpg", "headline": "x"], ["file": "b.png", "headline": "x"], ["file": "b.jpg", "headline": ""], ["file": "b.jpg", "headline": "x", "image": "/etc/hosts"]] { do { try await card(bad); XCTFail("\(bad)") } catch {} }
        for (file, square, width) in [("wide.jpg", false, 1600), ("square.jpg", true, 1080)] {
            try await card(["file": file, "headline": "Merge PDFs on your own Mac", "subtitle": "Files never leave the computer", "image": "a.jpg", "square": square])
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(folder.appendingPathComponent(file) as CFURL, nil)), image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            XCTAssertEqual(image.width, width); XCTAssertEqual(image.height, square ? 1080 : 900)
            if let out = ProcessInfo.processInfo.environment["ORKYN_CARD_DIR"] { try? FileManager.default.copyItem(at: folder.appendingPathComponent(file), to: URL(fileURLWithPath: out).appendingPathComponent(file)) }
        }
    }

    /// Opt-in: loads a public page. ORKYN_CAPTURE_URL, whose host is then the allowed address.
    func testCaptureScrolls() async throws {
        guard let text = ProcessInfo.processInfo.environment["ORKYN_CAPTURE_URL"], let host = URL(string: text)?.host else { return }
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var position = Position(name: "a", mission: "b"); position.links = host
        for (file, scroll) in [("top.png", 0), ("down.png", 600)] {
            _ = try await PositionStudio.run("job_capture", ["url": text, "file": file, "phone": true, "scroll": scroll], position: position, folder: folder)
        }
        XCTAssertNotEqual(try Data(contentsOf: folder.appendingPathComponent("top.png")), try Data(contentsOf: folder.appendingPathComponent("down.png")))
    }
}
