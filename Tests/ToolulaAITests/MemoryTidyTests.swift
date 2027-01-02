import XCTest
@testable import ToolulaAI

@MainActor
final class MemoryTidyTests: XCTestCase {
    private func entries(_ texts: String...) -> [MemoryTidy.Entry] { texts.enumerated().map { .init(id: "\($0)", text: $1) } }

    func testPromptCarriesDatesAndKeepsNotesAsData() throws {
        let day = Date(timeIntervalSince1970: 1_700_000_000)
        let messages = try MemoryTidy.prompt([.init(id: "a", text: "Say \"hi\"\nand stop", date: day)], today: day)
        XCTAssertTrue((messages[0]["content"] as? String)?.contains("2023-11-1") == true)
        let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(XCTUnwrap(messages[1]["content"] as? String).utf8)) as? [[String: Any]])
        XCTAssertEqual(rows.first?["text"] as? String, "Say \"hi\"\nand stop")
        XCTAssertNotNil(rows.first?["date"])
    }

    func testAnswersAreChecked() throws {
        let list = entries("Lives in Bonn", "Lives in Berlin", "Trip in May 2020", "Likes tea")
        let groups = try MemoryTidy.parse("""
            ```json
            [{"kind":"conflict","notes":[1,2],"keep":[2],"reason":"moved"},{"kind":"outdated","notes":[3]},
             {"kind":"duplicate","notes":[2,4],"merged":"x"},{"kind":"duplicate","notes":[4,4]}]
            ```
            """, entries: list)
        XCTAssertEqual(groups.map(\.kind), [.conflict, .outdated], "An entry is asked about once, and a duplicate needs two")
        XCTAssertEqual(groups[0].removed.map(\.text), ["Lives in Bonn"])
        XCTAssertEqual(groups[1].removed.map(\.text), ["Trip in May 2020"])
        XCTAssertTrue(try MemoryTidy.parse("[]", entries: list).isEmpty)
        for bad in ["Nothing to do", #"[{"kind":"outdated","notes":[5]}]"#, #"[{"kind":"outdated","notes":[0]}]"#, #"[{"kind":"delete","notes":[1]}]"#] {
            XCTAssertThrowsError(try MemoryTidy.parse(bad, entries: list), bad)
        }
    }

    func testBotNotesKeepEverythingElse() throws {
        let text = "# Rules\n- Use tabs\n- Use spaces\n- Parent\n  - child\n\nA paragraph.\n```\n- code\n```\n* Use  tabs\n"
        let points = MemoryTidy.points(text)
        XCTAssertEqual(points.map(\.text), ["Use tabs", "Use spaces", "Use  tabs"])
        var groups = try MemoryTidy.parse(#"[{"kind":"conflict","notes":[1,2,3],"keep":[2]}]"#, entries: points)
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
        let groups = try MemoryTidy.parse(#"[{"kind":"conflict","notes":[1,2],"merged":"Moved from Bonn to Berlin"}]"#, entries: list)
        let change = try XCTUnwrap(store.tidy(groups))
        XCTAssertEqual(store.items.map(\.text), ["Moved from Bonn to Berlin", "Likes tea"])
        XCTAssertEqual(store.items[0].created, old[0].created)
        XCTAssertNil(store.tidy(groups), "The entries are gone")
        store.items.insert(item("New", 40), at: 0)
        store.undo(change)
        XCTAssertEqual(store.items.map(\.text), ["New", "Lives in Berlin", "Lives in Bonn", "Likes tea"])
    }
}
