import XCTest
@testable import ToolulaAI

@MainActor
final class MemoryTidyTests: XCTestCase {
    private func entries(_ texts: String...) -> [MemoryTidy.Entry] { texts.enumerated().map { .init(id: "\($0)", text: $1) } }

    func testPromptCarriesDatesAndKeepsNotesAsData() throws {
        let day = Date(timeIntervalSince1970: 1_700_000_000)
        let messages = try MemoryTidy.prompt(.conflict, [.init(id: "a", text: "Say \"hi\"\nand stop", date: day)], today: day)
        XCTAssertTrue((messages[0]["content"] as? String)?.contains("2023-11-1") == true)
        let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(XCTUnwrap(messages[1]["content"] as? String).utf8)) as? [[String: Any]])
        XCTAssertEqual(rows.first?["text"] as? String, "Say \"hi\"\nand stop")
        XCTAssertNotNil(rows.first?["date"])
    }

    func testAnswersAreChecked() throws {
        let list = entries("Lives in Bonn", "Lives in Berlin", "Likes tea")
        let groups = try MemoryTidy.parse("""
            Here is what I found:
            1, 2 | 2 | moved
            - 2, 2 | 2 | a pair needs two
            3 | 3 | alone
            2, 3 | 3 | short reason
            """, .conflict, entries: list)
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups[0].reason, "moved")
        XCTAssertEqual(groups[0].removed.map(\.text), ["Lives in Bonn"])
        XCTAssertTrue(try MemoryTidy.parse("none", .conflict, entries: list).isEmpty)
        XCTAssertEqual(try MemoryTidy.parse("1, 2 | 3 | same", .duplicate, entries: list)[0].removed, [], "Nothing is removed without a clear answer")
        for other in ["1 2 | 2 | x", "3 | 1, 2 | x", "**1, 2** | 2 | a | b"] { XCTAssertEqual(try MemoryTidy.parse(other, .conflict, entries: list)[0].entries.map(\.id), ["0", "1"], other) }
        for bad in ["Nothing to do", "1, 4 | 1 | x", "0, 1 | 1 | x", "1, 99999999999999999999999 | 1 | x\n4 | 1 | x"] {
            XCTAssertThrowsError(try MemoryTidy.parse(bad, .duplicate, entries: list), bad)
        }
        XCTAssertEqual(MemoryTidy.once(groups + (try MemoryTidy.parse("2, 3 | 3 | x", .duplicate, entries: list))).count, 1, "An entry is asked about once")
    }

    func testTheNewerNoteStaysInAConflict() throws {
        let list = [30.0, 20].map { MemoryTidy.Entry(id: "\($0)", text: "x", date: Date(timeIntervalSince1970: $0 * 86_400)) }
        XCTAssertEqual(try MemoryTidy.parse("1, 2 | 2 | x", .conflict, entries: list)[0].keep, ["30.0"])
        XCTAssertEqual(try MemoryTidy.parse("1, 2 | 2 | x", .duplicate, entries: list)[0].keep, ["20.0"])
    }

    func testOnlyPastDaysAreOutdated() throws {
        func day(_ text: String) throws -> Date { try Date.ISO8601FormatStyle(timeZone: .current).year().month().day().parse(text) }
        let today = try day("2027-01-02"), written = try day("2026-10-01")
        let list = [MemoryTidy.Entry(id: "a", text: "Trip", date: written), .init(id: "b", text: "Rule", date: written), .init(id: "c", text: "Bot note")]
        func found(_ raw: String) throws -> [String] { try MemoryTidy.parse(raw, .outdated, entries: list, today: today).flatMap { $0.removed.map(\.id) } }
        XCTAssertEqual(try found("1 | 2026-11-03 | over\n3 | 2020-05-05 | over"), ["a", "c"])
        XCTAssertEqual(try found("1 | 2027-01-02 | today\n3 | 2027-03-01 | later\n2 | 2026-10-01 | only the day it was written\n3 | 2026 | no day"), [])
    }

    func testAllThreeQuestionsCount() async throws {
        let list = entries("Short answers", "Answer briefly", "Lives in Bonn", "Lives in Berlin", "Exam on 5 May 2020")
        let groups = try await MemoryTidy.find(list) { ["duplicate": "1, 2 | 1 | same", "conflict": "3, 4 | 4 | moved\n2, 3 | 2 | x", "outdated": "5 | 2020-05-05 | over"][$0.rawValue]! }
        XCTAssertEqual(groups.map(\.kind), [.duplicate, .conflict, .outdated])
        do { _ = try await MemoryTidy.find(list) { $0 == .outdated ? "?" : "none" }; XCTFail("A failed question is not \"nothing found\"") } catch {}
    }

    func testBotNotesKeepEverythingElse() throws {
        let text = "# Rules\n- Use tabs\n- Use spaces\n- Parent\n  - child\n\nA paragraph.\n```\n- code\n```\n* Use  tabs\n"
        let points = MemoryTidy.points(text)
        XCTAssertEqual(points.map(\.text), ["Use tabs", "Use spaces", "Use  tabs"])
        var groups = try MemoryTidy.parse("1, 2, 3 | 2 | x", .conflict, entries: points)
        XCTAssertEqual(MemoryTidy.apply(groups, to: text), "# Rules\n- Use spaces\n- Parent\n  - child\n\nA paragraph.\n```\n- code\n```\n")
        groups[0].merges = true
        XCTAssertFalse(groups[0].valid)
        groups[0].merged = "Tabs in Go,\nspaces elsewhere"
        XCTAssertEqual(MemoryTidy.apply(groups, to: text), "# Rules\n- Tabs in Go, spaces elsewhere\n- Parent\n  - child\n\nA paragraph.\n```\n- code\n```\n")
        XCTAssertNil(MemoryTidy.apply(groups, to: "New line\n" + text))
    }

    func testTidyAndUndo() throws {
        let store = MemoryStore.shared, before = store.items
        defer { store.items = before }
        func item(_ text: String, _ day: Double) -> MemoryItem { MemoryItem(text: text, created: Date(timeIntervalSince1970: day * 86_400)) }
        let old = [item("Lives in Berlin", 30), item("Lives in Bonn", 20), item("Likes tea", 10)]
        store.items = old
        let list = old.map { MemoryTidy.Entry(id: $0.id.uuidString, text: $0.text, date: $0.created) }
        var groups = try MemoryTidy.parse("1, 2 | 1 | moved", .conflict, entries: list)
        groups[0].merges = true
        groups[0].merged = "Moved from Bonn to Berlin"
        let change = try XCTUnwrap(store.tidy(groups))
        XCTAssertEqual(store.items.map(\.text), ["Moved from Bonn to Berlin", "Likes tea"])
        XCTAssertEqual(store.items[0].created, old[0].created)
        XCTAssertNil(store.tidy(groups), "The entries are gone")
        store.items.insert(item("New", 40), at: 0)
        store.undo(change)
        XCTAssertEqual(store.items.map(\.text), ["New", "Lives in Berlin", "Lives in Bonn", "Likes tea"])
    }
}
