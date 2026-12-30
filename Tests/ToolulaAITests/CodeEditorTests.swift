import AppKit
import XCTest
@testable import ToolulaAI

final class CodeEditorTests: XCTestCase {
    func testUTF16PositionsAndSelectionEndingOnNextLine() {
        let lines = EditorLines("📷\n图\n")
        XCTAssertEqual(lines.starts, [0,3,5])
        XCTAssertEqual(lines.address(NSRange(location: 0, length: 3)), "L1")
        XCTAssertEqual(lines.address(NSRange(location: 1, length: 4)), "L1–L2")
        XCTAssertEqual(lines.address(NSRange(location: 5, length: 0)), "L3")
    }

    @MainActor func testSwitchTabsPreservesDraftAndUndoWithoutWriting() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("demo.swift")
        try Data("let title = \"📷\"\n".utf8).write(to: url)
        let registry = EditorRegistry.shared
        let id = UUID()
        let editor = registry.editor(tab: id, tree: "unit", root: root, path: "demo.swift")
        await editor.read()
        let range = (editor.view.string as NSString).range(of: "📷")
        editor.view.setSelectedRange(range)
        XCTAssertEqual(editor.snippet, "demo.swift#L1\n📷\n\n")
        editor.view.insertText("图片", replacementRange: range)
        XCTAssertTrue(editor.dirty)
        XCTAssertFalse(registry.closeTree("unit"))
        let restored = registry.editor(tab: id, tree: "unit", root: root, path: "demo.swift")
        await restored.read()
        XCTAssertTrue(editor === restored)
        XCTAssertTrue(restored.view.string.contains("图片"))
        XCTAssertTrue(try String(contentsOf: url).contains("📷"))
        editor.history.undo()
        XCTAssertFalse(editor.dirty)
        editor.history.redo()
        XCTAssertTrue(editor.save())
        XCTAssertFalse(editor.dirty)
        XCTAssertTrue(try String(contentsOf: url).contains("图片"))
        XCTAssertTrue(registry.closeTree("unit"))
    }

    @MainActor func testDirtyEditorRejectsExternalReplacementAndCanReload() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("main.py")
        try Data("a\n".utf8).write(to: url)
        let editor = CodeEditor(tab: UUID(), tree: "unit", root: root, path: "main.py")
        await editor.read()
        editor.view.insertText("b", replacementRange: NSRange(location: 0, length: 1))
        try Data("c\n".utf8).write(to: url)
        await editor.read()
        XCTAssertNotNil(editor.issue)
        XCTAssertEqual(editor.view.string, "b\n")
        XCTAssertFalse(editor.save())
        XCTAssertEqual(try String(contentsOf: url), "c\n")
        await editor.read(discard: true)
        XCTAssertEqual(editor.view.string, "c\n")
        XCTAssertFalse(editor.dirty)
        XCTAssertNil(editor.issue)
    }
}

extension CodeEditorTests {
    func testUnicodeNumberCannotStallHighlighting() {
        let code = "let index = ①\nlet result = 5"
        let spans = SyntaxHighlighter.tokens(code, lang: "swift")
        XCTAssertTrue(spans.allSatisfy { !$0.0.isEmpty })
        XCTAssertEqual(spans.filter { $0.1 == .number }.map { String(code[$0.0]) }, ["①", "5"])
    }

    @MainActor func testNativeKeyboardSaveAndSelectionAcrossTabRestoration() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("main.swift")
        try Data("    let title = ①\nsecond\n".utf8).write(to: url)
        let editor = CodeEditor(tab: UUID(), tree: "unit", root: root, path: "main.swift")
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 480),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = editor.scroll
        await editor.read()
        let token = UUID()
        editor.navigate(line: 2, token: token)
        XCTAssertEqual(editor.view.selectedRange().location, editor.lines.starts[1])
        XCTAssertTrue(window.makeFirstResponder(editor.view))
        editor.view.setSelectedRange(NSRange(location: 4, length: 0))
        editor.navigate(line: 2, token: token)
        XCTAssertEqual(editor.view.selectedRange().location, 4)
        editor.view.insertNewline(nil)
        XCTAssertTrue(editor.view.string.hasPrefix("    \n    let title"))
        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: "s", charactersIgnoringModifiers: "s", isARepeat: false, keyCode: 1))
        XCTAssertTrue(window.performKeyEquivalent(with: key))
        XCTAssertFalse(editor.dirty)
        XCTAssertEqual(try String(contentsOf: url), editor.view.string)
        editor.navigate(line: Int.max, token: UUID())
        XCTAssertEqual(editor.view.selectedRange().location, editor.view.string.utf16.count)
        editor.find(replace: true)
        XCTAssertTrue(editor.scroll.isFindBarVisible)
    }
}

extension CodeEditorTests {
    @MainActor func testToggleCommentPreservesUnicodeCRLFAndStopsBeforeNextLine() {
        _ = NSApplication.shared
        let editor = CodeEditor(tab: UUID(), tree: "test", root: URL(fileURLWithPath: "/tmp"), path: "example.swift")
        let before = "  let icon = \"📷\"\r\n\r\n\tlet 文件 = 2\r\n"
        editor.view.string = before + "next"
        editor.view.isEditable = true
        editor.view.setSelectedRange(NSRange(location: 0, length: before.utf16.count))
        editor.toggleComment()
        XCTAssertEqual(editor.view.string, "  // let icon = \"📷\"\r\n\r\n\t// let 文件 = 2\r\nnext")
        editor.toggleComment()
        XCTAssertEqual(editor.view.string, before + "next")
    }
}
