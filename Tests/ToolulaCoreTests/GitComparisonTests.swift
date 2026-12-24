import XCTest
@testable import ToolulaCore

final class GitComparisonTests: XCTestCase {
    let repo = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var git: GitWorkbench { GitWorkbench(root: repo.path) }

    @discardableResult private func run(_ args: String...) throws -> String {
        try WorkspaceManager.runGit(["-c", "user.name=T", "-c", "user.email=t@example.org", "-c", "commit.gpgSign=false", "-c", "core.hooksPath=/dev/null"] + args, cwd: repo.path)
    }
    private func write(_ name: String, _ text: String) throws { try Data(text.utf8).write(to: repo.appendingPathComponent(name)) }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try run("init", "-q", "-b", "main")
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: repo) }

    func testUncommittedAndWholeBranch() throws {
        try write("neu\n.txt", "first\n")
        let start = try XCTUnwrap(git.compare(.uncommitted))
        XCTAssertEqual(start.files.map(\.path), ["neu\n.txt"])
        XCTAssertEqual(try git.patch(start.files[0], since: start.base).rows.last?.text, "first")
        XCTAssertNil(try git.compare(.branch))

        try write("move.txt", (1...20).map { "line \($0)\n" }.joined())
        try write("gone.txt", "bye\n")
        try write("a.txt", "one\ntwo  words\n")
        try write("pic.png", "\0old")
        try run("add", "-A")
        try run("commit", "-qm", "init")
        try run("switch", "-qc", "feature")
        try run("mv", "move.txt", "moved.txt")
        try run("rm", "-q", "gone.txt")
        try write("pic.png", "\0new!")
        try run("commit", "-qam", "work")
        try write("a.txt", "one\ntwo words\nthree\n")
        try write("new.txt", "n\n")
        // The main branch moving on is not part of this branch.
        try run("branch", "side", "main")
        try run("update-ref", "refs/heads/main", try run("commit-tree", "main^{tree}", "-p", "main", "-m", "later").trimmingCharacters(in: .newlines))

        let open = try XCTUnwrap(git.compare(.uncommitted))
        XCTAssertEqual(open.files.map(\.path), ["a.txt", "new.txt"])
        XCTAssertEqual(open.files[0].added, 2)
        XCTAssertEqual(open.files[0].removed, 1)
        XCTAssertTrue(open.files[1].untracked)
        let quiet = try git.patch(open.files[0], since: open.base, style: GitDiffStyle(ignoreSpace: true))
        XCTAssertEqual(quiet.rows.filter { $0.kind == .added }.map(\.text), ["three"])

        let all = try XCTUnwrap(git.compare(.branch))
        XCTAssertEqual(all.name, "main")
        XCTAssertEqual(all.files.map(\.path), ["a.txt", "gone.txt", "moved.txt", "new.txt", "pic.png"])
        XCTAssertEqual(all.files.map(\.kind), [.changed, .removed, .moved, .added, .changed])
        XCTAssertEqual(all.files[2].original, "move.txt")
        XCTAssertNil(all.files[4].added)
        XCTAssertTrue(try git.patch(all.files[4], since: all.base).binary)
        let picture = try git.versions("pic.png", since: all.base)
        XCTAssertEqual(picture.old, Data("\0old".utf8))
        XCTAssertEqual(picture.new, Data("\0new!".utf8))
        XCTAssertNil(try git.versions("new.txt", since: all.base).old)
        let row = try XCTUnwrap(git.patch(all.files[1], since: all.base).rows.last)
        XCTAssertEqual(row.kind, .removed)
        XCTAssertTrue(try XCTUnwrap(git.patch(all.files[1], since: all.base).annotation(row: row.id, note: "why")).contains("· \(all.base.prefix(10)) ·"))
        try write("move2", "")
        XCTAssertTrue(try XCTUnwrap(git.compare(.branch)).files.contains { $0.path == "move2" })
    }

    func testConflictIsListedOnce() throws {
        try write("a", "1\n"); try run("add", "."); try run("commit", "-qm", "1")
        try run("switch", "-qc", "b"); try write("a", "2\n"); try run("commit", "-qam", "2")
        try run("switch", "-q", "main"); try write("a", "3\n"); try run("commit", "-qam", "3")
        XCTAssertThrowsError(try run("merge", "b"))
        XCTAssertEqual(try git.compare(.uncommitted)?.files.map(\.path), ["a"])
    }

    func testWholeFileShowsEveryLine() throws {
        try write("a", (1...40).map { "\($0)\n" }.joined()); try run("add", "."); try run("commit", "-qm", "1")
        try write("a", (1...40).map { $0 == 20 ? "x\n" : "\($0)\n" }.joined())
        XCTAssertEqual(try git.patch(path: "a", staged: false).rows.count, 9)
        XCTAssertEqual(try git.patch(path: "a", staged: false, style: GitDiffStyle(wholeFile: true)).rows.count, 42)
    }

    func testPairsStopsAndDetails() throws {
        let patch = try GitPatch(path: "a", staged: false, diff: """
        @@ -1,6 +1,6 @@
         same
        -let 名 = old(1)
        -gone
        +let 名 = new(1)
         middle
        +extra
        -tail
        \\ No newline at end of file
        +completely different words here
         end
        """)
        let pairs = patch.pairs()
        XCTAssertEqual(pairs.map { $0.left?.old }, [nil, 1, 2, 3, 4, nil, 5, 6])
        XCTAssertEqual(pairs.map { $0.right?.new }, [nil, 1, 2, nil, 3, 4, 5, 6])
        XCTAssertTrue(pairs[0].wide)
        XCTAssertEqual(patch.stops, [2, 6])
        XCTAssertEqual(Set(pairs.map(\.id)).count, pairs.count)
        XCTAssertTrue(patch.stops.allSatisfy { stop in pairs.contains { $0.id == stop } })
        let details = patch.details()
        XCTAssertEqual(details[2], [NSRange(location: 8, length: 3)])
        XCTAssertEqual(details[4], [NSRange(location: 8, length: 3)])
        XCTAssertEqual(details.count, 2)
    }
}
