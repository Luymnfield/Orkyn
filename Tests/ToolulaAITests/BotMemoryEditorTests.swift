import XCTest
import ToolulaCore
@testable import ToolulaAI

@MainActor
final class BotMemoryEditorTests: XCTestCase {
    func testPromoteDraftAndExternalEdits() async throws {
        let layout = CorePathLayout(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        try layout.ensureDirectories()
        defer { try? FileManager.default.removeItem(at: layout.root) }
        let bot = BotRecord(name: "Scout", role: "Review", preamble: "Test")
        let memory = BotMemory(bot: bot, layout: layout)
        let editor = BotMemoryEditor(memory: memory)
        editor.reload(.soul)
        editor.reload(.memory)
        editor.edit(.soul, "My role")
        editor.remember("A journal entry")
        XCTAssertTrue(editor.dirty)
        XCTAssertTrue(try memory.context().isEmpty)
        editor.save(.memory)
        XCTAssertEqual(try memory.read(.memory).text, "- A journal entry\n")
        XCTAssertTrue(editor.dirty)
        try memory.save(.soul, text: "External role", replacing: memory.read(.soul))
        editor.save(.soul)
        XCTAssertNotNil(editor.issues[.soul])
        XCTAssertEqual(editor.text(.soul), "My role")
        XCTAssertTrue(editor.dirty)
        editor.reload(.soul)
        XCTAssertEqual(editor.text(.soul), "External role")
        XCTAssertFalse(editor.dirty)
    }
}
