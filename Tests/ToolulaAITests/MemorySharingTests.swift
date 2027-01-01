import XCTest
@testable import ToolulaAI
@testable import ToolulaCore

@MainActor
final class MemorySharingTests: XCTestCase {
    override func tearDown() async throws { UserDefaults.standard.removeObject(forKey: "memoryForAgents") }

    func testNothingIsSharedBeforeTheAnswerAndTheQuestionComesOnce() throws {
        UserDefaults.standard.removeObject(forKey: "memoryForAgents")
        let memory = MemoryStore(), kept = memory.items, on = memory.enabled
        defer { memory.items = kept; memory.enabled = on }
        func shared() -> [String] { SharedKnowledge().notes }
        memory.enabled = true
        memory.items = []
        memory.offerSharing()
        XCTAssertFalse(memory.askingToShare)
        memory.items = [MemoryItem(text: "likes tea")]
        memory.offerSharing()
        XCTAssertTrue(memory.askingToShare)
        XCTAssertEqual(shared(), [])
        memory.decideSharing(true)
        XCTAssertEqual(shared(), ["likes tea"])
        memory.offerSharing()
        XCTAssertFalse(memory.askingToShare)
        // Switching memory off stops sharing as well.
        memory.enabled = false
        XCTAssertEqual(shared(), [])
        memory.enabled = true
        memory.decideSharing(false)
        XCTAssertEqual(shared(), [])
    }

    func testASkillIsAddedByName() {
        XCTAssertEqual(SkillMenu.adding("Code review", to: ""), "/Code review ")
        XCTAssertEqual(SkillMenu.adding("Code review", to: "Each day"), "Each day /Code review ")
    }
}
