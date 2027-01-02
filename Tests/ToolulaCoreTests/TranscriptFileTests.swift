import Foundation
import XCTest
@testable import ToolulaCore

final class TranscriptFileTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    override func setUpWithError() throws { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func file(_ text: String, _ name: String = "a.jsonl") throws -> URL {
        let url = root.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        return url
    }

    private func read(_ url: URL, from: UInt64 = 0, to: UInt64 = .max) throws -> [String] {
        var found: [String] = []
        try TranscriptFile.lines(url, from: from, to: to) { found.append(String(decoding: $0, as: UTF8.self)); return true }
        return found
    }

    private func json(_ value: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: value), as: UTF8.self)
    }

    private func same(_ a: [AgentEntry], _ b: [AgentEntry], line: UInt = #line) {
        XCTAssertEqual(a.map(\.kind), b.map(\.kind), line: line)
        XCTAssertEqual(a.map(\.text), b.map(\.text), line: line)
        XCTAssertEqual(a.map(\.detail), b.map(\.detail), line: line)
        XCTAssertEqual(a.map(\.succeeded), b.map(\.succeeded), line: line)
    }

    func testEveryLineIsReadOnceWhereverTheFileIsCut() throws {
        let lines = ["eins", "二二", "three", "4", "last without break"]
        let url = try file(lines.joined(separator: "\n"))
        let size = UInt64(try Data(contentsOf: url).count)
        for cut in 0...size {
            XCTAssertEqual(try read(url, to: cut) + read(url, from: cut), lines, "cut at \(cut)")
        }
        XCTAssertEqual(try read(file("", "empty")), [])
        XCTAssertEqual(try read(file("a\n\nb\n", "blank")), ["a", "b"])
    }

    func testLinesAcrossChunksAndOversizedLines() throws {
        let long = String(repeating: "x", count: 3 << 20), huge = String(repeating: "y", count: 18 << 20)
        XCTAssertEqual(try read(file([long, "b", huge, "c", long].joined(separator: "\n") + "\n")).map(\.count), [long.count, 1, 1, long.count])
    }

    func testTheEndOfALongClaudeTranscriptEqualsAFullRead() throws {
        var lines: [String] = []
        for i in 0..<400 {
            lines.append(json(["type": "user", "message": ["role": "user", "content": "问题 \(i)"]]))
            lines.append(json(["type": "assistant", "message": ["id": "m\(i)", "role": "assistant", "content": [
                ["type": "tool_use", "id": "t\(i)", "name": "Edit", "input": ["file_path": "f\(i).swift"]]]]]))
            lines.append(json(["type": "user", "message": ["role": "user", "content": [
                ["type": "tool_result", "tool_use_id": "t\(i)", "content": "ok", "is_error": i % 7 == 0]]]]))
            lines.append(json(["type": "assistant", "message": ["id": "n\(i)", "role": "assistant", "content": [["type": "text", "text": "答案 \(i)"]]]]))
        }
        try compare(file(lines.joined(separator: "\n") + "\n")) { ClaudeSessionImport.parser() }
    }

    func testTheEndOfALongCodexTranscriptEqualsAFullRead() throws {
        var lines: [String] = []
        for i in 0..<400 {
            for (type, text) in [("user_message", "问题 \(i)"), ("agent_message", "答案 \(i)")] {
                lines.append(json(["type": "event_msg", "payload": ["type": type, "message": text]]))
            }
        }
        try compare(file(lines.joined(separator: "\n") + "\n"), CodexSessionImport.parser)
    }

    private func compare(_ url: URL, _ parser: () -> TranscriptFile.Parser) throws {
        let full = parser()
        try TranscriptFile.lines(url) { full.handle($0); return true }
        let all = full.entries()
        XCTAssertGreaterThan(all.count, 500)
        for window: UInt64 in [700, 3001, 20_000] {
            let found = try TranscriptFile.latest(url, limit: 90, window: window, parser: parser)
            XCTAssertEqual(found.count, 90)
            same(Array(found[..<1]), Array(all[..<1]))
            XCTAssertEqual(found[1].kind, .interrupted)
            XCTAssertEqual(found[1].detail, "omitted")
            same(Array(found[2...]), Array(all.suffix(88)))
        }
        same(try TranscriptFile.latest(url, limit: 5000, window: 700, parser: parser), all)
    }

    func testMemoReadsAgainOnlyWhenTheFileChanged() throws {
        let memo = FileMemo<String>(), url = try file("one")
        var reads = 0
        func value() -> String? { memo.value(url) { reads += 1; return try? String(contentsOf: url, encoding: .utf8) } }
        XCTAssertEqual(value(), "one"); XCTAssertEqual(value(), "one")
        XCTAssertEqual(reads, 1)
        _ = try file("three")
        XCTAssertEqual(value(), "three")
        // The same length, another date.
        _ = try file("seven")
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 60)], ofItemAtPath: url.path)
        XCTAssertEqual(value(), "seven")
        XCTAssertEqual(reads, 3)
        try FileManager.default.removeItem(at: url)
        XCTAssertNil(value())
    }
}
