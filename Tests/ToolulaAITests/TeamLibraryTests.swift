import XCTest
import ToolulaCore
@testable import ToolulaAI

final class TeamLibraryTests: XCTestCase {
    func testKnowledgeExplicitConsentAndDisabledSkill() {
        var skill = Skill(name: "plan", description: "", instructions: "write steps")
        var k = TeamKnowledge()
        func ref(_ shared: Bool) -> String {
            k.reference(shared: shared, preferences: "private", journal: "job", skills: [skill])
        }
        XCTAssertEqual(ref(true), "")
        k = TeamKnowledge(memory: true, personal: true, skill: skill.id)
        XCTAssertEqual(ref(false), "job\n\nplan\nwrite steps")
        skill.enabled = false
        XCTAssertEqual(ref(true), "private\n\njob")
    }

    func testCollectReportsOnlyFilesInMemberFolder() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = try ToolulaDatabase(layout: CorePathLayout(root: root))
        let roles = Positions(store: db)
        let job = try roles.save(Position(name: "Editor", mission: "Review"))
        let dir = roles.folder(job)
        let file = dir.appendingPathComponent("out.txt")
        try Data().write(to: file)
        try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent("link.txt"), withDestinationURL: file)
        let owner = TeamMember.job(job).id
        let history = MemberHistory(file: root.appendingPathComponent("test.json"))
        try history.update(owner, adding: MemberTurn(question: "What", reply: "Answer", model: "test"))
        let results = try TeamArtifact.collect(db, history: history)
        XCTAssertTrue(results.contains { $0.matches("answer", owner: owner) })
        XCTAssertFalse(results.contains { $0.matches("answer", owner: "another") })
        XCTAssertTrue(results.contains { $0.file?.lastPathComponent == "out.txt" })
        XCTAssertFalse(results.contains { $0.file?.lastPathComponent == "link.txt" })
    }
}
