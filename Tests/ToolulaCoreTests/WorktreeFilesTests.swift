import XCTest
@testable import ToolulaCore

final class WorktreeFilesTests: XCTestCase {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    private func write(_ path: String, _ body: String = "") throws {
        let file = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(body.utf8).write(to: file)
    }

    func testFolderBeyondEightyFilesAndNaturalSort() async throws {
        for n in 1...105 { try write("Sources/文件 \(n).swift") }
        try write("README")
        try write("node_modules/package/source")
        try write(".build/output")
        let files = try await WorktreeFiles(root: root)
        XCTAssertEqual(files.paths.count, 106)
        XCTAssertEqual(files.children().map(\.name), ["Sources", "README"])
        XCTAssertEqual(files.children(of: "Sources").last?.name, "文件 105.swift")
    }

    func testGitIncludesTrackedAndUntrackedAndSkipsMissingAndIgnored() async throws {
        _ = try WorkspaceManager.runGit(["init", "-q"], cwd: root.path)
        try write(".gitignore", "*.log\n")
        try write("skip.log")
        try write("source/note 2")
        try write("tracked.log")
        try write("gone")
        _ = try WorkspaceManager.runGit(["add", "-f", "tracked.log", "gone"], cwd: root.path)
        try FileManager.default.removeItem(at: root.appendingPathComponent("gone"))
        let files = try await WorktreeFiles(root: root)
        XCTAssertEqual(files.paths, [".gitignore", "source/note 2", "tracked.log"])
        let all = try await WorktreeFiles(root: root, includeIgnored: true)
        XCTAssertTrue(all.paths.contains("skip.log"))
    }

    func testFileReadIsBoundedAndConfinedToCheckout() async throws {
        try write("src/file", "test")
        try write("binary", "a\0b")
        let files = try await WorktreeFiles(root: root)
        XCTAssertEqual(try files.text(at: "src/file", limit: 4), "test")
        for path in ["../src/file", "/etc/hosts", "binary", "src/file", "src"] {
            XCTAssertThrowsError(try files.text(at: path, limit: 3))
        }
        try FileManager.default.moveItem(at: root.appendingPathComponent("src"), to: root.appendingPathComponent("moved"))
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("src").path, withDestinationPath: "moved")
        XCTAssertThrowsError(try files.text(at: "src/file", limit: 100))
    }
}

extension WorktreeFilesTests {
    func testEditRoundTripBOMLineEndingsAndPermissions() throws {
        for (i, ending) in ["\r\n", "\n", "\r"].enumerated() {
            let path = "sub/工具\(i).swift"
            try write(path, "\u{feff}原始🙂" + ending)
            let url = root.appendingPathComponent(path)
            try FileManager.default.setAttributes([.posixPermissions: 0o751], ofItemAtPath: url.path)
            let snapshot = try WorktreeEdit(root: root, path: path)
            XCTAssertTrue(snapshot.editable)
            XCTAssertEqual(snapshot.text, "原始🙂\n")
            let saved = try snapshot.saving("新的\n结尾")
            XCTAssertEqual(try Data(contentsOf: url), Data(("\u{feff}新的" + ending + "结尾").utf8))
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int, 0o751)
            XCTAssertTrue(try WorktreeEdit(root: root, path: path).matches(saved))
        }
        try write("empty")
        XCTAssertEqual(try WorktreeEdit(root: root, path: "empty").saving("ok").text, "ok")
    }

    func testEditRejectsExternalChangesIncludingEquivalentUnicode() throws {
        try write("file", "é")
        let snapshot = try WorktreeEdit(root: root, path: "file")
        try write("file", "e\u{301}")
        XCTAssertThrowsError(try snapshot.saving("mine")) { XCTAssertTrue($0 is WorktreeEdit.Failure) }
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("file")), Data("e\u{301}".utf8))
        try FileManager.default.removeItem(at: root.appendingPathComponent("file"))
        XCTAssertThrowsError(try snapshot.saving("do not resurrect"))
    }

    func testSaveRejectsNewHardLinkOrLostWritePermission() throws {
        let fm = FileManager.default
        let file = root.appendingPathComponent("source")
        let link = root.appendingPathComponent("alias")
        try write("source", "original")
        let snapshot = try WorktreeEdit(root: root, path: "source")

        try fm.linkItem(at: file, to: link)
        XCTAssertThrowsError(try snapshot.saving("changed"))
        XCTAssertEqual(try String(contentsOf: link), "original")
        XCTAssertEqual(try fm.attributesOfItem(atPath: file.path)[.referenceCount] as? Int, 2)

        try fm.removeItem(at: link)
        try fm.setAttributes([.posixPermissions: 0o444], ofItemAtPath: file.path)
        XCTAssertThrowsError(try snapshot.saving("changed"))
        XCTAssertEqual(try String(contentsOf: file), "original")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root.path), ["source"])
    }

    func testEditNeverFollowsReplacedPathOrWritesReadOnlyPreview() throws {
        let fm = FileManager.default
        try write("dir/f", "hello")
        let snapshot = try WorktreeEdit(root: root, path: "dir/f")
        try fm.moveItem(at: root.appendingPathComponent("dir"), to: root.appendingPathComponent("moved"))
        try fm.createSymbolicLink(atPath: root.appendingPathComponent("dir").path, withDestinationPath: "moved")
        XCTAssertThrowsError(try snapshot.saving("new"))
        XCTAssertEqual(try WorktreeFiles.read(root: root, path: "moved/f"), "hello")
        for (name, value) in [(".git/config","meta"), ("mixed","a\r\nb\n"), ("large",String(repeating:"x", count: WorktreeEdit.editLimit + 1))] {
            try write(name, value)
            let item = try WorktreeEdit(root: root, path: name)
            XCTAssertFalse(item.editable)
            XCTAssertThrowsError(try item.saving("new"))
        }
        let current = try WorktreeEdit(root: root, path: "moved/f")
        XCTAssertThrowsError(try current.saving("a\0b"))
        XCTAssertThrowsError(try current.saving(String(repeating: "a", count: WorktreeEdit.editLimit + 1)))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root.appendingPathComponent("moved").path), ["f"])
    }
}
