import AppKit
import XCTest
import ToolulaCore
@testable import ToolulaAI

final class WorkspacePreviewTests: XCTestCase {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }
    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    func testImageDimensionsAndFileBounds() throws {
        XCTAssertTrue(WorkspacePreview.handles("Resources/Album.JPEG"))
        XCTAssertFalse(WorkspacePreview.handles("index.swift"))
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 6,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        let file = root.appendingPathComponent("test.PNG")
        try data.write(to: file)
        guard case .image(let cg, let width, let height) = try WorkspacePreview.read(root: root, path: file.lastPathComponent)
        else { return XCTFail("Image routed as PDF") }
        XCTAssertEqual([width, height, cg.width, cg.height], [8,6,8,6])
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("alias.png"), withDestinationURL: file)
        XCTAssertThrowsError(try WorkspacePreview.read(root: root, path: "alias.png"))
        XCTAssertThrowsError(try WorkspacePreview.read(root: root, path: "../test.PNG"))
        XCTAssertThrowsError(try WorkspacePreview.read(root: root, path: file.path))
        try Data("invalid".utf8).write(to: file)
        XCTAssertThrowsError(try WorkspacePreview.read(root: root, path: file.lastPathComponent))
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: 64 * 1024 * 1024 + 1)
        try handle.close()
        XCTAssertThrowsError(try WorktreeFiles.previewBytes(root: root, path: file.lastPathComponent)) {
            guard case WorktreeFiles.ReadError.tooLarge = $0 else { return XCTFail("Wrong file error") }
        }
    }

    @MainActor func testRenderedDraftPreservesEditorUndoAndDisk() async throws {
        _ = NSApplication.shared
        let url = root.appendingPathComponent("Notes.md")
        try Data("# Photo".utf8).write(to: url)
        let editor = CodeEditor(tab: UUID(), tree: "test", root: root, path: url.lastPathComponent)
        await editor.read()
        editor.view.insertText("Shelf", replacementRange: NSRange(location: 7, length: 0))
        let preview = MarkdownPreview(text: editor.view.string)
        XCTAssertEqual(MarkdownParser.parse(preview.text), [.heading(level: 1, text: "PhotoShelf")])
        XCTAssertTrue(editor.dirty)
        XCTAssertEqual(try String(contentsOf: url), "# Photo")
        editor.history.undo()
        XCTAssertEqual(editor.view.string, "# Photo")
        XCTAssertFalse(editor.dirty)
    }

    func testMarkdownLimitsAndDeepQuotes() {
        XCTAssertFalse(MarkdownPreview.canRender(String(repeating: "x", count: 262145)))
        XCTAssertFalse(MarkdownPreview.canRender(String(repeating: "|column", count: 90)))
        XCTAssertFalse(MarkdownPreview.canRender(String(repeating: "item\n", count: 3200)))
        var blocks = MarkdownParser.parse(String(repeating: ">", count: 2048) + "value")
        var count = 0
        while case .quote(let children) = blocks.first {
            count += 1
            blocks = children
        }
        XCTAssertEqual(count, 16)
    }
}
