import XCTest
@testable import ToolulaAI
@testable import ToolulaCore

final class StartPageTests: XCTestCase {
    func testChosenProjectIsAlwaysShown() {
        let projects = (1...5).map { ProjectRecord(id: "p\($0)", name: "P\($0)", rootPath: "/p\($0)", kind: .folder) }
        XCTAssertEqual(NewTask.shown(projects, chosen: "p2").map(\.id), ["p1", "p2", "p3"])
        XCTAssertEqual(NewTask.shown(projects, chosen: "p5").map(\.id), ["p1", "p2", "p5"])
        XCTAssertEqual(NewTask.shown(projects, chosen: nil).map(\.id), ["p1", "p2", "p3"])
        XCTAssertEqual(NewTask.shown(Array(projects.prefix(1)), chosen: "p1").map(\.id), ["p1"])
        XCTAssertTrue(NewTask.shown([], chosen: "p1").isEmpty)
    }

    func testDiscardingPreparedConversations() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let layout = CorePathLayout(root: folder.appendingPathComponent("home"))
        let db = try ToolulaDatabase(layout: layout)
        let project = try WorkspaceManager(store: db, layout: layout).addProject(path: folder.path, kind: .folder)
        let tree = try XCTUnwrap(db.listWorktrees(projectId: project.id).first)
        let sessions = try (0..<3).map { _ in
            var session = AgentSession(worktreeId: tree.id, provider: .claude)
            session.prepared = true
            try db.saveAgentSession(session)
            return session.id
        }
        func left() throws -> [UUID] { try sessions.filter { try db.agentSession(id: $0, worktreeId: tree.id) != nil } }
        try db.discardPreparedAgentSessions(only: sessions[0])
        XCTAssertEqual(try left(), Array(sessions[1...]))
        try db.discardPreparedAgentSessions(keeping: sessions[2])
        XCTAssertEqual(try left(), [sessions[2]])
        try db.discardPreparedAgentSessions()
        XCTAssertEqual(try left(), [])
    }
}
