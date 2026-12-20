import XCTest
import ToolulaCore
@testable import ToolulaAI

final class ProjectFileSearchTests: XCTestCase {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Sources"), withIntermediateDirectories: true)
        try write("Sources/View.swift", "start\r\n\r\n工具栏 View\r\nview again\n")
        try write("AnotherView.swift", "let VIEW = 2")
        try write("Sources/VoiceInputEditorWindow.swift", "ok")
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    private func write(_ path: String, _ text: String) throws {
        try Data(text.utf8).write(to: root.appendingPathComponent(path))
    }

    func testPathRankingFuzzyNameAndLineNumber() async throws {
        let files = try await WorktreeFiles(root: root)
        let request = ProjectFileSearch(mode: .name, query: " VIEW.swift:3 ")
        let hits = try await request.run(in: files).hits
        XCTAssertEqual(hits.map(\.path), ["Sources/View.swift", "AnotherView.swift", "Sources/VoiceInputEditorWindow.swift"])
        XCTAssertTrue(hits.allSatisfy { $0.line == 3 })
        let path = try await ProjectFileSearch(mode: .name, query: "Sources/v").run(in: files)
        XCTAssertEqual(path.hits.count, 2)
        XCTAssertEqual(files.visibleItems(expanded: []).count, 2)
        XCTAssertEqual(files.visibleItems(expanded: ["Sources"]).count, 4)
    }

    func testContentLiteralUnicodeAndCRLF() async throws {
        let files = try await WorktreeFiles(root: root)
        let request = ProjectFileSearch(mode: .content, query: "view")
        let hits = try await request.run(in: files).hits
        XCTAssertEqual(hits.map(\.line), [1, 3, 4])
        XCTAssertEqual(hits[1].snippet, "工具栏 View")
        let exact = try await ProjectFileSearch(mode: .content, query: "View", caseSensitive: true).run(in: files)
        XCTAssertEqual(exact.hits, [hits[1]])
        let chinese = try await ProjectFileSearch(mode: .content, query: "工具").run(in: files)
        XCTAssertEqual(chinese.hits, [hits[1]])
        let literal = try await ProjectFileSearch(mode: .content, query: ".*").run(in: files)
        XCTAssertTrue(literal.hits.isEmpty)
    }

    func testBoundedResultsAndBinaryAndLargeFiles() async throws {
        try write("0.bin", "view\0")
        try write("1.large", String(repeating: "view", count: 524289))
        let files = try await WorktreeFiles(root: root)
        let request = ProjectFileSearch(mode: .content, query: "view")
        let result = try await request.run(in: files, limit: 2)
        XCTAssertTrue(result.truncated)
        XCTAssertEqual(result.hits.count, 2)
        XCTAssertEqual(result.skipped, 2)
        let full = try await request.run(in: files, limit: 3)
        XCTAssertFalse(full.truncated)
    }

    func testOpeningAnotherLineReusesTabAndPreservesSplit() async throws {
        let first = WorkspacePaneNode.emptyLeaf()
        let other = WorkspacePaneNode.emptyLeaf()
        let split = WorkspacePaneNode.split(id: UUID(), axis: .horizontal, ratio: 0.6, first: first, second: other)
        let path = "Sources/View.swift"
        let opened = split.openingFile(path, line: 3, in: first.id)
        let updated = opened.openingFile(path, line: 4, in: first.id)
        guard case .split(_, _, _, .leaf(_, _, let initial), _) = opened,
              case .split(_, _, _, .leaf(_, let tabs, let active), let unchanged) = updated else {
            return XCTFail("Missing split")
        }
        XCTAssertEqual(initial, active)
        XCTAssertEqual(tabs.count, 1)
        XCTAssertEqual(unchanged, other)
        XCTAssertEqual(tabs.first?.kind, .file(path: path, line: 4))
        let preview = try WorktreeEdit(root: root, path: path)
        XCTAssertTrue(preview.mixedEndings)
        XCTAssertFalse(preview.editable)
        let lines = preview.text.components(separatedBy: "\n")
        XCTAssertEqual(lines, ["start", "", "工具栏 View", "view again", ""])
    }
}
