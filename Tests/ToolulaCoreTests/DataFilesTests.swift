import XCTest
@testable import ToolulaCore

final class DataFilesTests: XCTestCase {
    func testTables() {
        let table = DelimitedTable("\u{FEFF}name,note\r\n\"Smith, A\",\"said \"\"hi\"\"\nand left\"\r\n\r\nLi,\n")
        XCTAssertEqual(table.header, ["name", "note"])
        XCTAssertEqual(table.rows, [["Smith, A", "said \"hi\"\nand left"], ["Li", ""]])
        XCTAssertFalse(table.cut)
        XCTAssertEqual(DelimitedTable("a;b;c\n1,5;2;3").rows, [["1,5", "2", "3"]])
        XCTAssertEqual(DelimitedTable("a, b\tc\n1\t2", tab: true).header, ["a, b", "c"])
        XCTAssertEqual(DelimitedTable("").header, [])
        XCTAssertEqual(DelimitedTable("only").header, ["only"])
        let long = DelimitedTable("n\n" + (0..<6000).map(String.init).joined(separator: "\n"))
        XCTAssertEqual(long.rows.count, DelimitedTable.rowLimit); XCTAssertTrue(long.cut)
        let full = DelimitedTable("n\n" + (0..<5000).map(String.init).joined(separator: "\n") + "\n")
        XCTAssertEqual(full.rows.count, 5000); XCTAssertFalse(full.cut)
        let wide = DelimitedTable(Array(repeating: "x", count: 150).joined(separator: ","))
        XCTAssertEqual(wide.header.count, 100); XCTAssertTrue(wide.cut)
    }

    func testNotebook() throws {
        let book = try XCTUnwrap(Notebook(##"{"metadata":{"language_info":{"name":"python"}},"cells":[{"cell_type":"markdown","source":["# A\n","b"]},{"cell_type":"code","execution_count":3,"source":"1/0","outputs":[{"output_type":"stream","text":["x\n"]},{"output_type":"error","ename":"E","evalue":"v","traceback":["\u001b[0;31mE\u001b[0m: v"]},{"output_type":"display_data","data":{"image/png":"aGk=\n"}},{"output_type":"display_data","data":{"text/html":"<script>"}}]}]}"##))
        XCTAssertEqual(book.cells.map(\.source), ["# A\nb", "1/0"])
        XCTAssertEqual(book.cells[1].number, 3)
        XCTAssertEqual(book.cells[1].outputs, [.text("x\n"), .error("E: v"), .picture(Data("hi".utf8)), .hidden])
        for bad in ["", "[]", "{", "{\"cells\":1}"] { XCTAssertNil(Notebook(bad)) }
    }

    func testNames() {
        let text = "let größe = photo_1.load(2x) 😀 end"
        func at(_ word: String) -> String? { CodeDefinitions.name(in: text, at: (text as NSString).range(of: word).location) }
        XCTAssertEqual(at("öße"), "größe"); XCTAssertEqual(at("to_1"), "photo_1"); XCTAssertEqual(at("end"), "end")
        XCTAssertEqual(CodeDefinitions.name(in: text, at: 3), "let")
        XCTAssertNil(at("2x")); XCTAssertNil(at("= ")); XCTAssertNil(CodeDefinitions.name(in: "a", at: 9))
    }

    func testDefinitions() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        func write(_ path: String, _ text: String) throws {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
        let main = "import Foundation\nfunc run() {\n    let album = Album()\n    album.load()\n}\nfunc other() {\n    let album = 2\n}\n"
        try write("main.swift", main)
        try write("Album.swift", "// class Album\n/* struct Album\n struct Album */\nfinal class Album {\n    func load() {}\n    func loadAll() {}\n    func x() {\n        let album = 1\n    }\n}\n")
        try write("album.py", "class Album:\n    size = 1\n")
        try write("app.ts", "export const render = () => 1\nclass View {\n  async paint(a: number): Promise<void> {\n    return paint(1)\n  }\n}\n")
        try write("go.go", "func (s *Store) Save(id int) error {\n}\n")
        try write("a.c", "static int *grow(int n) {\n  if (grow(1)) {\n  }\n}\nint grow(int n);\n")
        let files = try await WorktreeFiles(root: root)
        func find(_ name: String, _ path: String, _ line: Int = 1) throws -> [String] {
            try CodeDefinitions.find(name, from: path, line: line, text: String(contentsOf: root.appendingPathComponent(path), encoding: .utf8), in: files).map { "\($0.path):\($0.line)" }
        }
        XCTAssertEqual(try find("Album", "main.swift", 3), ["Album.swift:4"])
        XCTAssertEqual(try find("load", "main.swift", 4), ["Album.swift:5"])
        XCTAssertEqual(try find("album", "main.swift", 4), ["main.swift:3", "main.swift:7"])
        XCTAssertEqual(try find("Album", "album.py", 9), ["album.py:1"])
        XCTAssertEqual(try find("size", "album.py", 9), ["album.py:2"])
        XCTAssertEqual(try find("render", "app.ts", 9), ["app.ts:1"])
        XCTAssertEqual(try find("paint", "app.ts", 4), ["app.ts:3"])
        XCTAssertEqual(try find("Save", "go.go", 9), ["go.go:1"])
        XCTAssertEqual(try find("grow", "a.c", 9), ["a.c:1"])
        XCTAssertEqual(try find("missing", "a.c"), [])
        // On this project itself: right and fast.
        let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let own = try await WorktreeFiles(root: project), start = Date()
        let places = try CodeDefinitions.find("WorktreeFiles", from: "Sources/ToolulaAI/CodeEditor.swift", line: 1, text: "", in: own)
        print("definition in", Date().timeIntervalSince(start))
        XCTAssertEqual(places.first?.path, "Sources/ToolulaCore/WorktreeFiles.swift")
    }
}
