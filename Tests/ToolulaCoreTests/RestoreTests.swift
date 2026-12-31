import Foundation
import XCTest
@testable import ToolulaCore

final class RestoreTests: XCTestCase {
    private var folder: URL!
    private var store: RestoreStore!

    override func setUp() {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("restore-" + UUID().uuidString)
        store = RestoreStore(folder: folder.appendingPathComponent("Restore"))
    }
    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private func waitFor(_ predicate: () -> Bool) async throws {
        for _ in 0..<250 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Terminal did not get there")
    }

    private func render(_ text: String, rows: Int = 10, cols: Int = 40, bytes: Int = 256 * 1024) -> String {
        String(decoding: TerminalHistory.lines(Data(text.utf8), rows: rows, cols: cols, bytes: bytes), as: UTF8.self)
    }

    func testHistoryIsPlainColouredLines() {
        XCTAssertEqual(render("first\r\u{1b}[2Ksecond\r\n\u{1b}[31mred\u{1b}[0m 图片\r\n\r\n"), "second\r\n\u{1b}[0;31mred\u{1b}[0m 图片\r\n")
        XCTAssertEqual(render(""), "")
        // A long line stays one line, so it fits any width later.
        let long = String(repeating: "abcdefghi ", count: 12) + "end"
        XCTAssertEqual(render(long + "\r\nnext"), long + "\r\nnext\r\n")
        // More than one screen.
        let many = (1...300).map { "line \($0)\r\n" }.joined()
        XCTAssertEqual(render(many), many)
        XCTAssertEqual(render(many, bytes: 22), "line 299\r\nline 300\r\n")
    }

    func testFullScreenProgramsAndModesDoNotComeBack() {
        XCTAssertEqual(render("before\r\n\u{1b}[?1049h\u{1b}[2J\u{1b}[HEDITOR"), "before\r\n")
        XCTAssertEqual(render("EDITOR\u{1b}[5;5Hrest\u{1b}[?1049lafter"), "after\r\n")
        let modes = render("\u{1b}[?2004h\u{1b}[?1000h\u{1b}[c\u{1b}]0;title\u{7}hello")
        XCTAssertEqual(modes, "hello\r\n")
    }

    func testTerminalComesBackInItsFolderWithoutRunningAnything() async throws {
        let place = folder.appendingPathComponent("内 层")
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
        let first = TerminalManager(store: store)
        let old = try first.createSession(worktreeId: "w", workDir: folder.path, title: "zsh", extraEnv: ["ZDOTDIR": folder.path], keeps: true, again: "echo again")
        old.write("cd '\(place.path)'; echo mar\"\"ker", enter: true)
        try await waitFor { old.fullText().contains("marker") }
        old.scrolled(above: 7)
        first.save()
        let saved = try XCTUnwrap(store.terminal(old.handle)?.terminal)
        XCTAssertEqual(URL(fileURLWithPath: saved.folder).resolvingSymlinksInPath().lastPathComponent, "内 层")
        XCTAssertEqual(saved.above, 7)
        let file = folder.appendingPathComponent("Restore/\(old.handle).term")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)
        old.close()

        let second = TerminalManager(store: store)
        let new = try XCTUnwrap(second.restore(handle: old.handle, in: "/", divider: { _ in "── then" }))
        XCTAssertTrue(new.fullText().contains("marker"))
        XCTAssertTrue(new.fullText().contains("── then"))
        XCTAssertEqual(new.workDir, saved.folder)
        XCTAssertEqual(new.restored?.command, "echo again")
        XCTAssertTrue(try second.restore(handle: old.handle, in: "/", divider: { _ in "" }) === new)
        // Nobody typed here, so the file stays what it was. The next restart does not pile up empty prompts.
        let before = try Data(contentsOf: file)
        second.save()
        XCTAssertEqual(try Data(contentsOf: file), before)
        new.write("echo sec\"\"ond", enter: true)
        try await waitFor { new.fullText().contains("second") }
        second.save()
        XCTAssertNotEqual(try Data(contentsOf: file), before)
        second.closeSession(handle: old.handle)
        XCTAssertFalse(store.hasTerminal(old.handle))
    }

    func testFolderThatIsGoneFallsBack() throws {
        store.save(SavedTerminal(handle: "term_a", folder: "/nowhere/at/all", title: "t", rows: 20, cols: 80, savedAt: Date()), output: Data())
        let manager = TerminalManager(store: store)
        let session = try XCTUnwrap(manager.restore(handle: "term_a", in: NSTemporaryDirectory(), divider: { _ in "never" }))
        defer { manager.closeSession(handle: "term_a") }
        XCTAssertEqual(session.workDir, NSTemporaryDirectory())
        XCTAssertFalse(session.fullText().contains("never"))
        XCTAssertNil(try manager.restore(handle: "term_b", in: "/", divider: { _ in "" }))
    }

    func testOnlyMarkedTerminalsAreSaved() throws {
        let manager = TerminalManager(store: store)
        let bot = try manager.createSession(workDir: NSTemporaryDirectory(), shell: "/bin/cat", arguments: [])
        defer { manager.closeSession(handle: bot.handle) }
        manager.save()
        XCTAssertFalse(store.hasTerminal(bot.handle))
    }

    func testStoreStaysInItsFolderAndPrunes() throws {
        store.savePage("../out", Data([1]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("out.page").path))
        store.savePage("page_a", Data([1]))
        store.savePage("page_b", Data([2]))
        let tabs = [WorkspaceTab(title: "", kind: .browser(pageId: "page_a", profileId: "default", url: "")), WorkspaceTab(title: "", kind: .linear)]
        store.prune(keeping: WorkspacePaneNode.leaf(id: UUID(), tabs: tabs, activeTabId: nil).savedNames)
        XCTAssertEqual(store.page("page_a"), Data([1]))
        XCTAssertNil(store.page("page_b"))
    }

    func testShellQuoting() {
        XCTAssertEqual(["ssh", "-L", "80:localhost:80", "me@host", "a b", "it's", ""].map(\.shellQuoted).joined(separator: " "),
                       "ssh -L 80:localhost:80 me@host 'a b' 'it'\\''s' ''")
    }
}
