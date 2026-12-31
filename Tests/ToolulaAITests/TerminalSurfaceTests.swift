import AppKit
import ToolulaCore
import XCTest
@testable import ToolulaAI

final class TerminalSurfaceTests: XCTestCase {
    @MainActor private func waitFor(_ predicate: () -> Bool) async throws {
        for _ in 0..<150 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Terminal did not reach expected screen")
    }

    @MainActor func testNativePTYRepaintUTF8ResizeInputAndTabRestore() async throws {
        _ = NSApplication.shared
        let script = #"""
        printf 'first\r\033[2K\033[32mready\033[0m\n'
        read -r line
        printf 'received=%s\n' "$line"
        stty size
        read -r next
        """#
        let session = try TerminalSession(workDir: NSTemporaryDirectory(), shell: "/bin/sh", arguments: ["-c", script])
        defer { session.close() }
        let surface = TerminalSurface.display(for: session)
        let view = surface.view
        let screen = { view.visibleRowsText(0..<30).joined(separator: "\n") }
        try await waitFor { screen().contains("ready") }
        XCTAssertFalse(screen().contains("first"))
        view.resize(cols: 93, rows: 27)
        try await waitFor { view.terminalDimensions.cols == 93 }
        view.send(txt: "图片管理\r")
        try await waitFor { screen().contains("received=图片管理") && screen().contains("27 93") }
        XCTAssertTrue(TerminalSurface.display(for: session) === surface)
        view.feed(text: "\u{1B}[?1049h\u{1B}[H\u{1B}[2Jalt")
        try await waitFor { view.terminalInputStateSnapshot()?.isAlternateBuffer == true && screen().contains("alt") }
        XCTAssertFalse(screen().contains("ready"))
        view.feed(text: "\u{1B}[?1049l")
        try await waitFor { screen().contains("ready") && !screen().contains("alt") }
        surface.clear()
        try await waitFor { !screen().contains("ready") }
        for byte in "测试✓".utf8 { view.feed(byteArray: [byte][...]) }
        try await waitFor { screen().contains("测试✓") }
    }

    @MainActor func testControllingTTYInterruptAndVim() async throws {
        _ = NSApplication.shared
        let session = try TerminalSession(workDir: NSTemporaryDirectory(), shell: "/bin/zsh", arguments: ["-f", "-c", #"""
        stty size </dev/tty || exit 2
        trap 'echo interrupted; exit 0' INT
        echo waiting
        read -r line
        """#])
        defer { session.close() }
        try await waitFor { session.fullText().contains("waiting") || !session.info.running }
        XCTAssertTrue(session.fullText().contains("waiting"))
        session.interrupt()
        try await waitFor { !session.info.running }
        XCTAssertTrue(session.fullText().contains("interrupted"))

        let vim = try TerminalSession(workDir: NSTemporaryDirectory(), shell: "/usr/bin/vim",
                                      arguments: ["-Nu", "NONE", "-i", "NONE", "-n", "-c", "set noswapfile"])
        defer { vim.close() }
        let view = TerminalSurface.display(for: vim).view
        try await waitFor { view.terminalInputStateSnapshot()?.isAlternateBuffer == true }
        view.send(txt: "iOrkyn\u{1B}")
        try await waitFor { view.visibleRowsText(0..<5).joined().contains("Orkyn") }
        view.send(txt: ":q!\r")
        try await waitFor { !vim.info.running && view.terminalInputStateSnapshot()?.isAlternateBuffer == false }
        XCTAssertEqual(vim.info.exitCode, 0)
    }

    @MainActor func testScrollPositionSurvivesARestart() async throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("restore-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = RestoreStore(folder: folder)
        let before = TerminalManager(store: store)
        let old = try before.createSession(workDir: NSTemporaryDirectory(), extraEnv: ["ZDOTDIR": folder.path], keeps: true)
        let first = TerminalSurface.display(for: old).view
        old.write("for i in {1..200}; do echo row-$i; done", enter: true)
        try await waitFor { first.visibleRowsText(0..<30).joined().contains("row-200") }
        first.scrollUp(lines: 90)
        let shown = first.visibleRowsText(0..<3)
        XCTAssertTrue(shown[0].hasPrefix("row-"), "\(shown)")
        try await waitFor { before.save(); return store.terminal(old.handle)?.terminal.above == 90 }
        old.close()

        let after = TerminalManager(store: store)
        let new = try XCTUnwrap(after.restore(handle: old.handle, in: "/", divider: { _ in TerminalSurface.divider + "restart" }))
        defer { after.closeSession(handle: old.handle) }
        let second = TerminalSurface.display(for: new).view
        try await waitFor { second.visibleRowsText(0..<3) == shown }
        // Reading on ends at the line that separates old from new.
        second.scrollDown(lines: 1_000)
        try await waitFor { second.visibleRowsText(0..<30).contains { $0.hasPrefix("── restart") } }
    }

    @MainActor func testUnsentTextIsKeptUntilItIsSent() {
        let name = "test-" + UUID().uuidString
        UnsentText.save("半句话", name)
        XCTAssertEqual(UnsentText.load(name), "半句话")
        UnsentText.save("", name)
        XCTAssertEqual(UnsentText.load(name), "")
    }

    func testManagedAPIKeysOnlyGoToOfficialEndpoint() {
        func allowed(_ base: String, kind: String = "anthropic") -> Bool {
            LLMClient.usesClaudePool(Endpoint(base: URL(string: base)!, key: nil, model: "test", isLocal: false, kind: kind))
        }
        XCTAssertTrue(allowed("https://api.anthropic.com/v1"))
        XCTAssertFalse(allowed("https://api.anthropic.com/v1", kind: "openai"))
        XCTAssertFalse(allowed("http://api.anthropic.com/v1"))
        XCTAssertFalse(allowed("https://api.anthropic.com.example.org/v1"))
        XCTAssertFalse(allowed("https://api.anthropic.com@other.example.org/v1"))
    }
}
