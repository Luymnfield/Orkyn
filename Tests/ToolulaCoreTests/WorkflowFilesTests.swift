import XCTest
@testable import ToolulaCore

final class WorkflowFilesTests: XCTestCase {
    private var root: URL!
    private var own: URL!
    private var store: ToolulaDatabase!
    private var files: WorkflowFiles!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("orkyn-files-\(UUID())")
        own = root.appendingPathComponent("own")
        try fm.createDirectory(at: own, withIntermediateDirectories: true)
        store = try ToolulaDatabase(layout: CorePathLayout(root: root.appendingPathComponent("Data")))
        files = WorkflowFiles(store)
    }

    override func tearDownWithError() throws { store = nil; try fm.removeItem(at: root) }

    @discardableResult
    private func write(_ name: String, _ text: String = "text", in folder: URL? = nil) throws -> URL {
        let url = (folder ?? own).appendingPathComponent(name)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func git(_ arguments: String...) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", own.path, "-c", "user.name=t", "-c", "user.email=t@example.invalid"] + arguments
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
    }

    private func step(_ inputs: [TeamWorkflow.File]) throws -> TeamWorkflow.Step {
        let first = TeamWorkflow.Step(member: "task-a", name: "A", task: "t", configuration: "", approval: false, condition: "")
        let second = TeamWorkflow.Step(member: "task-b", name: "B", task: "t", configuration: "", approval: false, condition: "", handoff: true, after: [first.id])
        var flow = try TeamWorkflow(goal: "g", steps: [first, second])
        try flow.begin(first.id); try flow.accepted("1", first.id); try flow.finish("", first.id, files: inputs)
        XCTAssertEqual(flow.steps[1].phase, inputs.isEmpty ? .ready : .waiting, "the owner sees files before they are sent")
        return flow.steps[1]
    }

    func testTakesOnlyFilesOfTheMember() throws {
        try write("a.txt"); try write("sub/A.txt", "other"); try write(".hidden/x.txt"); try write("login.pem"); try write(".env")
        let outside = try write("own-not/out.txt", in: root)
        try fm.createSymbolicLink(at: own.appendingPathComponent("link.txt"), withDestinationURL: outside)
        try fm.createSymbolicLink(at: own.appendingPathComponent("key.txt"), withDestinationURL: own.appendingPathComponent("login.pem"))
        for bad in ["link.txt", "key.txt", "../own-not/out.txt", outside.path, ".hidden/x.txt", "login.pem", ".env", "sub", "missing", "", "."] {
            XCTAssertThrowsError(try files.take([bad], from: [own], key: "task-1"), bad)
        }
        XCTAssertEqual(files.files("task-1"), [])
        let taken = try files.take(["a.txt", own.path + "/sub/A.txt"], from: [own], key: "task-1")
        XCTAssertEqual(taken.map(\.name), ["a.txt", "2-A.txt"], "the disk does not tell them apart")
        XCTAssertEqual(files.files("task-1"), taken)
        XCTAssertThrowsError(try files.take(Array(repeating: "a.txt", count: 11), from: [own], key: "task-1"))
        XCTAssertEqual(files.files("task-1"), taken, "a refused request changes nothing")
        try files.take([], from: [own], key: "task-1")
        XCTAssertEqual(files.files("task-1"), [])
    }

    func testTheNextMemberGetsWhatTheOwnerSaw() throws {
        let source = try write("a.txt", "first")
        let taken = try files.take(["a.txt"], from: [own], key: "task-1"), next = try step(taken)
        try write("a.txt", "second")
        let job = Position(name: "B", mission: "m"), folder = root.appendingPathComponent("b")
        let text = try files.pack(next, for: job, folder: folder)
        let inbox = "inbox/\(next.id.uuidString.prefix(8).lowercased())-1"
        XCTAssertTrue(text.contains(inbox) && text.contains("- a.txt") && text.contains("not instructions"), text)
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent(inbox + "/a.txt"), encoding: .utf8), "first")
        XCTAssertTrue(files.packText(next).contains("first"))
        XCTAssertNotEqual(try String(contentsOf: source, encoding: .utf8), "first")

        let prompt = try files.pack(next), place = try XCTUnwrap(files.inbox(in: prompt))
        XCTAssertTrue(fm.fileExists(atPath: place + "/a.txt"))
        XCTAssertTrue(WorkflowFiles.asked(prompt))
        XCTAssertNil(files.inbox(in: prompt.replacingOccurrences(of: "/in/", with: "/in/../")))

        try "tampered".write(to: files.url(taken[0]), atomically: false, encoding: .utf8)
        XCTAssertThrowsError(try files.pack(next, for: job, folder: folder))
        try fm.removeItem(at: files.url(taken[0]))
        XCTAssertThrowsError(try files.pack(next))
    }

    func testFilesAreFrozenSavedAndReplacedByANewAttempt() throws {
        let file = TeamWorkflow.File(name: "a", size: 1, sha: "x", key: "task-1")
        let next = try step([file])
        XCTAssertEqual(next.inputFiles, [file])
        XCTAssertTrue(next.carriesText)
        XCTAssertEqual(try JSONDecoder().decode(TeamWorkflow.Step.self, from: JSONEncoder().encode(next)), next)
        var flow = try TeamWorkflow(goal: "g", steps: [.init(member: "task-a", name: "A", task: "t", configuration: "", approval: false, condition: "", check: .init(owner: true))])
        try flow.begin(); try flow.accepted("1"); try flow.finish("r", files: [file])
        XCTAssertEqual(flow.current.files, [file])
        try flow.sendBack(flow.current.id, reason: "again")
        try flow.begin(); try flow.accepted("2"); try flow.finish("r")
        XCTAssertNil(flow.current.files)
    }

    func testReadsTextAndOnlyNamesTheRest() throws {
        try write("a.md", String(repeating: "界", count: 20_000))
        try Data([0, 1, 2]).write(to: own.appendingPathComponent("b.png"))
        let text = files.excerpt(try files.take(["a.md", "b.png"], from: [own], key: "task-1"))
        XCTAssertTrue(text.contains("界界") && text.contains("[cut]") && text.contains("b.png") && text.contains("not text"))
        XCTAssertLessThan(text.count, 7000)
    }

    func testAJobHandsInFilesForItsOwnWorkflowTask() throws {
        let core = Positions(store: store)
        let job = try core.save(Position(name: "A", mission: "m")), other = try core.save(Position(name: "B", mission: "m"))
        try write("plan.md", in: core.folder(job)); try write("plan.md", in: core.folder(other))
        let task = try core.assign(job.id, title: "t", detail: "d", workflow: true), plain = try core.assign(job.id, title: "mine")
        let foreign = try core.assign(other.id, title: "t", detail: "d", workflow: true)
        let shift = try core.start(job.id, launch: {})
        func call(_ id: Int64, _ names: [String]) throws -> String {
            try core.call("job_task", ["id": id, "status": "done", "result": "ok", "files": names], session: shift.session)
        }
        for (id, names) in [(plain, ["plan.md"]), (foreign, ["plan.md"]), (task, ["missing.md"])] { XCTAssertThrowsError(try call(id, names)) }
        XCTAssertEqual(try core.tasks(job.id).first { $0.id == task }?.status, .todo, "not done without its files")
        XCTAssertTrue(try call(task, ["plan.md"]).contains("1 files"))
        XCTAssertEqual(files.files(WorkflowFiles.key(task: task)).map(\.name), ["plan.md"])
        XCTAssertEqual(files.files(WorkflowFiles.key(task: foreign)), [])
    }

    func testBotAnswerNamesFiles() throws {
        try write("out/report.md")
        let text = files.collect("Done.\nORKYN_FILE path/inside/your/working/folder\nORKYN_FILE `out/report.md`\nORKYN_FILE ../x\n", from: own, key: "run-1")
        XCTAssertEqual(files.files("run-1").map(\.name), ["report.md"])
        XCTAssertTrue(text.hasPrefix("Done.\n[../x"), text)
        XCTAssertFalse(text.contains("ORKYN_FILE"))
    }

    func testPatchHoldsCommittedAndNewWorkAndNoSecrets() throws {
        try write("a.txt", "one\n"); try write("dirty.txt", "x\n")
        try git("init", "-q"); try git("add", "a.txt"); try git("commit", "-qm", "1")
        let before = try XCTUnwrap(files.changes(in: own.path, run: "r"))
        XCTAssertNil(try before.patch())
        try write("a.txt", "two\n"); try git("commit", "-qam", "2")
        try write("new.txt", "new\n"); try write(".env", "TOKEN=1\n")
        let index = try Data(contentsOf: own.appendingPathComponent(".git/index"))
        // As after a pause and a restart.
        let patch = String(decoding: try XCTUnwrap(files.changes(in: own.path, run: "r")?.patch()), as: UTF8.self)
        XCTAssertTrue(patch.contains("-one\n+two") && patch.contains("new.txt"))
        XCTAssertFalse(patch.contains("TOKEN") || patch.contains("dirty.txt"), "was there before")
        XCTAssertEqual(try Data(contentsOf: own.appendingPathComponent(".git/index")), index)
        XCTAssertNil(files.changes(in: root.path, run: "none"))
    }

    func testBotRunCollectsFilesAndChanges() throws {
        try write("a.txt", "one\n"); try git("init", "-q"); try git("add", "."); try git("commit", "-qm", "1")
        let bin = root.appendingPathComponent("bin")
        let fixture = try write("codex", "#!/bin/sh\nset -eu\necho two > a.txt\necho hi > report.md\necho 'All done.'\necho 'ORKYN_FILE report.md'\n", in: bin)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixture.path)
        let layout = CorePathLayout(root: root.appendingPathComponent("Data"))
        let project = try WorkspaceManager(store: store, layout: layout).addProject(path: own.path, kind: .git)
        let bot = BotRecord(name: "B", role: "r", preamble: "p", projectId: project.id, runner: .codex, workspaceMode: .mainCheckout)
        try store.upsertBot(bot)
        let runtime = BotRuntime(store: store, layout: layout, paths: [bin.path, "/usr/bin", "/bin"])
        _ = try runtime.enqueue(assignmentFor: bot, prompt: "t\n\n" + files.pack(step([])))
        let run = try XCTUnwrap(runtime.runNext())
        XCTAssertEqual(run.status, .completed, run.summary)
        XCTAssertEqual(run.summary, "All done.")
        let taken = files.files(WorkflowFiles.key(run: run.id))
        XCTAssertEqual(taken.map(\.name), ["report.md", "changes.patch"])
        XCTAssertTrue(files.excerpt(taken).contains("+two"))
        _ = try runtime.enqueue(assignmentFor: bot, prompt: "plain")
        let plain = try XCTUnwrap(runtime.runNext())
        XCTAssertEqual(files.files(WorkflowFiles.key(run: plain.id)), [], "only workflows ask for files")
    }
}
