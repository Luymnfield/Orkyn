import XCTest
import ToolulaCore
@testable import ToolulaAI

final class FleetSupervisorTests: XCTestCase {
    @MainActor func testModelCannotSelectProviderOrWorkspace() async throws {
        let plan = try await FleetSupervisor.propose(goal: "  整理照片   ", model: "test", parentId: "parent", provider: .codex) {
            model, system, prompt in
            XCTAssertEqual(model, "test")
            XCTAssertEqual(prompt, "整理照片")
            XCTAssertTrue(system.contains("acceptance"))
            return """
            {"parentId":"other","provider":"gemini","id":"other","suggestedTokens":25000,"budget":{"tokens":1},"title":"照片",
             "tasks":[{"id":1,"role":"索引","task":"建立索引","acceptance":"检索通过","dependsOn":[]}]}
            """
        }
        XCTAssertEqual(plan.parentId, "parent")
        XCTAssertEqual(plan.provider, .codex)
        XCTAssertNotEqual(plan.id, "other")
        XCTAssertEqual(plan.proposal.suggestedTokens, 25000)
        XCTAssertNil(plan.budget)
        XCTAssertEqual(plan.ready([]).map(\.role), ["索引"])
    }

    @MainActor func testCancelledGenerationIgnoresLateResponse() async throws {
        let task = Task {
            try await FleetSupervisor.propose(goal: "Test", model: "test", parentId: "parent", provider: .codex) { _, _, _ in
                "malformed"
            }
        }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancelled response was accepted")
        } catch is CancellationError {}
    }
}

extension FleetSupervisorTests {
    func testOrkynProjectNotesRespectLegacyPriority() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        for name in ["TOOLULA.md", "PELORUS.md", "ORKYN.md"] {
            try Data(name.utf8).write(to: directory.appendingPathComponent(name))
            XCTAssertEqual(ProjectNotes.files(workDir: directory.path).last?.lastPathComponent, name)
        }
    }
}
