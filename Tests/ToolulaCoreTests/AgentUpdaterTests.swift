import XCTest
@testable import ToolulaCore

final class AgentUpdaterTests: XCTestCase {
    private var root: URL!
    private final class Calls: @unchecked Sendable { var list: [[String]] = []; let lock = NSLock() }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("updater-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    /// A package as npm would leave it, with a link in bin.
    private func place(_ package: String, _ version: String, name: String) throws -> String {
        let folder = root.appendingPathComponent("lib/node_modules/" + package), bin = root.appendingPathComponent("bin")
        for item in [folder, bin] { try FileManager.default.createDirectory(at: item, withIntermediateDirectories: true) }
        try Data(#"{"version":"\#(version)"}"#.utf8).write(to: folder.appendingPathComponent("package.json"))
        try Data("#!/bin/sh\n".utf8).write(to: folder.appendingPathComponent("cli.js"))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.appendingPathComponent("cli.js").path)
        let link = bin.appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: link.path) { try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder.appendingPathComponent("cli.js")) }
        return link.path
    }

    func testVersionsAreComparedAsNumbers() {
        for (a, b) in [("2.1.358", "2.1.355"), ("2.10.0", "2.9.9"), ("0.3.0-rc.4", "0.3.0-rc.2"), ("0.3.0-rc.10", "0.3.0-rc.9"), ("0.3.0", "0.3.0-rc.4"), ("1.0.1", "1.0")] {
            XCTAssertTrue(AgentUpdater.isNewer(a, than: b), a)
            XCTAssertFalse(AgentUpdater.isNewer(b, than: a), b)
        }
        XCTAssertFalse(AgentUpdater.isNewer("1.2.3", than: "1.2.3"))
        XCTAssertEqual(AgentUpdater.version(in: "2.1.355 (Claude Code)"), "2.1.355")
    }

    func testTheWayItWasInstalledDecides() throws {
        XCTAssertEqual(AgentInstall(.claude, executable: try place("@anthropic-ai/claude-code", "1.0.0", name: "claude")), .npm(package: "@anthropic-ai/claude-code", prefix: root.path))
        XCTAssertEqual(AgentInstall(.codex, executable: "/opt/homebrew/Caskroom/codex/0.1.0/codex"), .brew(name: "codex", cask: true, prefix: "/opt/homebrew"))
        XCTAssertEqual(AgentInstall(.opencode, executable: "/opt/homebrew/Cellar/opencode/1.0/bin/opencode"), .brew(name: "opencode", cask: false, prefix: "/opt/homebrew"))
        XCTAssertEqual(AgentInstall(.codex, executable: "/Applications/Example.app/Contents/Resources/codex"), .app("Example"))
        XCTAssertEqual(AgentInstall(.antigravity, executable: "/nowhere/bin/agy"), .own(["update"]))
        XCTAssertEqual(AgentInstall(.codex, executable: "/nowhere/bin/codex"), .unknown)
    }

    func testOnlyNewerVersionsAreOffered() throws {
        let claude = try place("@anthropic-ai/claude-code", "2.1.355", name: "claude"), kimi = try place("@moonshot-ai/kimi-code", "3.0.0", name: "kimi")
        let updater = AgentUpdater(run: { _, _, _ in
            (1, "npm warn something\n" + #"{"@anthropic-ai/claude-code":{"latest":"2.1.358"},"@moonshot-ai/kimi-code":{"latest":"2.11.0"}}"#)
        }, npm: { _ in "/npm" })
        let found = updater.versions([.claude: claude, .kimi: kimi])
        XCTAssertEqual(found[.claude]?.latest, "2.1.358")
        XCTAssertEqual(found[.kimi]?.current, "3.0.0")
        XCTAssertNil(found[.kimi]?.latest)
        func known(_ code: Int32, _ text: String) -> Bool? { AgentUpdater(run: { _, _, _ in (code, text) }, npm: { _ in "/npm" }).versions([.claude: claude])[.claude]?.known }
        XCTAssertEqual(known(0, ""), true)
        XCTAssertEqual(known(0, "{}"), true)
        XCTAssertEqual(known(1, #"{"error":{"code":"ENOTFOUND"}}"#), false)
        XCTAssertEqual(known(1, "npm error network"), false)
    }

    func testAVersionThatDoesNotStartIsTakenBack() throws {
        let path = try place("@anthropic-ai/claude-code", "1.0.0", name: "claude"), calls = Calls()
        let manifest = root.appendingPathComponent("lib/node_modules/@anthropic-ai/claude-code/package.json")
        func updater(broken: String) -> AgentUpdater {
            AgentUpdater(run: { executable, arguments, _ in
                calls.lock.withLock { calls.list.append(arguments) }
                if executable == "/npm" {
                    let version = arguments.last!.components(separatedBy: "@").last!
                    try Data(#"{"version":"\#(version)"}"#.utf8).write(to: manifest)
                    return (0, "")
                }
                return (try String(contentsOf: manifest, encoding: .utf8).contains(broken) ? 1 : 0, "")
            }, npm: { _ in "/npm" })
        }
        XCTAssertThrowsError(try updater(broken: "2.0.0").update(.claude, executable: path, to: "2.0.0"))
        XCTAssertEqual(AgentUpdater.packageVersion("@anthropic-ai/claude-code", prefix: root.path), "1.0.0")
        XCTAssertEqual(try updater(broken: "none").update(.claude, executable: path, to: "2.0.1"), "2.0.1")
        XCTAssertTrue(calls.list.contains(["install", "-g", "--no-fund", "--no-audit", "--prefix", root.path, "@anthropic-ai/claude-code@2.0.1"]))
    }

    func testRunningProgramsAreSeen() throws {
        let path = try place("@moonshot-ai/kimi-code", "1.0.0", name: "kimi"), updater = AgentUpdater()
        XCTAssertFalse(updater.inUse(.kimi, executable: path))
        try Data("#!/bin/sh\nsleep 20\necho\n".utf8).write(to: URL(fileURLWithPath: path).resolvingSymlinksInPath())
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        try process.run()
        defer { process.terminate() }
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertTrue(updater.inUse(.kimi, executable: path))
    }

    /// Set UPDATER_REAL=1 to update an old DeepSeek CLI from the npm registry, in a folder of its own.
    func testRealUpdate() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["UPDATER_REAL"] == "1")
        let npm = try XCTUnwrap(CLIAgentDiscovery.findExecutable("npm")), old = "0.3.0-rc.2"
        let output = try FleetOutput.run(npm, ["install", "-g", "--prefix", root.path, "@deepseek-ai/dsh@" + old], cwd: root.path,
                                         env: ProcessInfo.processInfo.environment, timeout: 300)
        XCTAssertEqual(output.code, 0, output.text)
        let path = root.path + "/bin/dsh", updater = AgentUpdater()
        let found = try XCTUnwrap(updater.versions([.deepseek: path])[.deepseek])
        XCTAssertEqual(found.current, old)
        let latest = try XCTUnwrap(found.latest)
        XCTAssertEqual(try updater.update(.deepseek, executable: path, to: latest), latest)
        XCTAssertNil(updater.versions([.deepseek: path])[.deepseek]?.latest)
        print("updated", old, "->", latest)
    }
}
