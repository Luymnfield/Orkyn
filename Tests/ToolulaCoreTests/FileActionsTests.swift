import XCTest
@testable import ToolulaCore

final class FileActionsTests: XCTestCase {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var root: URL { dir.appendingPathComponent("project") }
    var bin: URL { dir.appendingPathComponent("bin") }
    var actions: FileActions {
        let bin = self.bin
        return FileActions(root: root) { url in
            let place = bin.appendingPathComponent(UUID().uuidString)
            try FileManager.default.moveItem(at: url, to: place)
            return place
        }
    }

    override func setUpWithError() throws {
        for folder in [root, bin] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: dir) }

    private func write(_ path: String, _ text: String = "x") throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }
    private func read(_ path: String) -> String? { try? String(contentsOf: root.appendingPathComponent(path), encoding: .utf8) }
    private func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path) }

    func testCreateWithFoldersAndUndo() throws {
        let file = try actions.create("src/新 页面/index.ts", isFolder: false)
        XCTAssertEqual(file.path, "src/新 页面/index.ts")
        XCTAssertEqual(file.step, .made("src"))
        let folder = try actions.create("assets/", in: "src", isFolder: false)
        XCTAssertEqual(folder.path, "src/assets")
        XCTAssertThrowsError(try actions.create("index.ts", in: "src/新 页面", isFolder: false)) { XCTAssertEqual($0 as? FileActions.Issue, .exists("index.ts")) }
        XCTAssertThrowsError(try actions.create("index.ts/deeper", in: "src/新 页面", isFolder: false)) { XCTAssertEqual($0 as? FileActions.Issue, .exists("index.ts")) }
        try actions.undo(file.step)
        XCTAssertFalse(exists("src"))
    }

    func testRenameNeverReplacesAndCanChangeCase() throws {
        try write("a.txt", "a")
        try write("b.txt", "b")
        XCTAssertThrowsError(try actions.rename("a.txt", to: "b.txt")) { XCTAssertEqual($0 as? FileActions.Issue, .exists("b.txt")) }
        XCTAssertEqual(read("b.txt"), "b")
        let step = try actions.rename("a.txt", to: "A.txt")
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).contains("A.txt"))
        try actions.undo(step)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).contains("a.txt"))
        for name in ["", "..", "x/y", ".git", ".GIT", "a\0b"] { XCTAssertThrowsError(try actions.rename("a.txt", to: name), name) }
        XCTAssertThrowsError(try actions.rename("gone", to: "x")) { XCTAssertEqual($0 as? FileActions.Issue, .missing("gone")) }
    }

    func testMoveIntoFolders() throws {
        try write("a/one.txt", "1")
        try write("b/one.txt", "2")
        XCTAssertThrowsError(try actions.move("a/one.txt", into: "b")) { XCTAssertEqual($0 as? FileActions.Issue, .exists("one.txt")) }
        XCTAssertThrowsError(try actions.move("a", into: "a/c"))
        let step = try actions.move("a", into: "b")
        XCTAssertEqual(read("b/a/one.txt"), "1")
        try actions.undo(step)
        XCTAssertEqual(read("a/one.txt"), "1")
        _ = try actions.move("a/one.txt", into: "")
        XCTAssertEqual(read("one.txt"), "1")
    }

    func testTrashAndRestore() throws {
        try write("notes/today.md", "text")
        let step = try actions.trash("notes")
        XCTAssertFalse(exists("notes"))
        try write("notes/today.md", "newer")
        XCTAssertThrowsError(try actions.undo(step)) { XCTAssertEqual($0 as? FileActions.Issue, .exists("notes")) }
        XCTAssertEqual(read("notes/today.md"), "newer")
        try FileManager.default.removeItem(at: root.appendingPathComponent("notes"))
        try actions.undo(step)
        XCTAssertEqual(read("notes/today.md"), "text")
    }

    func testCopies() throws {
        try write("photo.test.png", "p")
        try write(".env", "KEY")
        XCTAssertEqual(try actions.duplicate("photo.test.png").path, "photo.test 2.png")
        XCTAssertEqual(try actions.duplicate("photo.test.png").path, "photo.test 3.png")
        XCTAssertEqual(try actions.duplicate(".env").path, ".env 2")
        let outside = dir.appendingPathComponent("logo.svg")
        try Data("logo".utf8).write(to: outside)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("art"), withIntermediateDirectories: true)
        XCTAssertEqual(try actions.bring(outside, into: "art").path, "art/logo.svg")
        XCTAssertEqual(read("art/logo.svg"), "logo")
        XCTAssertThrowsError(try actions.bring(dir, into: "art")) { XCTAssertEqual($0 as? FileActions.Issue, .inside) }
    }

    func testLinksAndGitStayUntouched() throws {
        let outside = dir.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: outside.appendingPathComponent("file"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: outside)
        try write(".git/config", "c")
        try write("a")
        XCTAssertThrowsError(try actions.create("new", in: "link", isFolder: false))
        XCTAssertThrowsError(try actions.create("link/new", isFolder: false))
        XCTAssertThrowsError(try actions.trash("link/file"))
        XCTAssertThrowsError(try actions.move("a", into: "link"))
        XCTAssertThrowsError(try actions.bring(root.appendingPathComponent("a"), into: "link"))
        XCTAssertThrowsError(try actions.trash("../outside"))
        XCTAssertThrowsError(try actions.trash("")) 
        XCTAssertThrowsError(try actions.trash(".git/config")) { XCTAssertEqual($0 as? FileActions.Issue, .protected) }
        XCTAssertThrowsError(try actions.create(".git/hooks/pre-commit", isFolder: false))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outside.path), ["file"])
    }

    func testEmptyFoldersAreListed() async throws {
        try write("plain/file")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("plain/empty"), withIntermediateDirectories: true)
        let plain = try await WorktreeFiles(root: root, folders: true)
        XCTAssertEqual(plain.children(of: "plain").map(\.path), ["plain/empty", "plain/file"])
        _ = try WorkspaceManager.runGit(["init", "-q"], cwd: root.path)
        try write(".gitignore", "build/\n")
        try write("build/out")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("new/deep"), withIntermediateDirectories: true)
        let files = try await WorktreeFiles(root: root, folders: true)
        XCTAssertEqual(files.children().map(\.path), ["new", "plain", ".gitignore"])
        XCTAssertEqual(files.children(of: "new").map(\.path), ["new/deep"])
        XCTAssertEqual(files.children(of: "plain").map(\.path), ["plain/empty", "plain/file"])
        XCTAssertEqual(files.paths, [".gitignore", "plain/file"])
        let without = try await WorktreeFiles(root: root)
        XCTAssertEqual(without.children().map(\.path), ["plain", ".gitignore"])
    }
}
