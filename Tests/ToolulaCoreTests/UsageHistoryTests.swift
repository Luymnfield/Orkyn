import XCTest
@testable import ToolulaCore

final class UsageHistoryTests: XCTestCase {
    private var home: URL!
    private let now: Int64 = 1_800_000_000_000 // 2027-01-15 08:00 UTC
    private var calendar: Calendar { var calendar = Calendar(identifier: .gregorian); calendar.timeZone = .gmt; return calendar }

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("usage-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: home) }

    private func write(_ path: String, _ lines: [String], modified: Double? = nil) throws {
        let file = home.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: modified ?? Double(now) / 1000)], ofItemAtPath: file.path)
    }
    private func claude(_ id: String, _ at: String, output: Int, cwd: String = "/work/shelf") -> String {
        #"{"type":"assistant","timestamp":"\#(at)","sessionId":"s","cwd":"\#(cwd)","message":{"id":"\#(id)","model":"claude-opus-5-6","usage":{"input_tokens":10,"output_tokens":\#(output),"cache_read_input_tokens":100}}}"#
    }
    private func codex(_ last: String, total: Int) -> String {
        #"{"timestamp":"2027-01-15T07:00:00.000Z","type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":\#(last),"total_token_usage":{"input_tokens":\#(total)}}}}"#
    }
    private func load(days: Int = 30) -> [UsageCell] {
        UsageHistory.load(days: days, options: LocalUsageScanOptions(homeDirectory: home, codexHomeDirectory: home.appendingPathComponent(".codex"), nowMs: now), calendar: calendar)
    }

    func testAnswersCountOnceAcrossFilesAndDays() throws {
        try write(".claude/projects/a/one.jsonl", [claude("m1", "2027-01-14T09:00:00.000Z", output: 1), claude("m1", "2027-01-14T09:00:01.000Z", output: 5),
                                                   claude("old", "2026-12-01T09:00:00.000Z", output: 900)])
        try write(".claude/projects/a/two.jsonl", [claude("m1", "2027-01-14T09:00:01.000Z", output: 5), claude("m2", "2027-01-15T01:00:00.000Z", output: 7, cwd: "/work/other")])
        let cells = load()
        XCTAssertEqual(cells.map(\.tokens.output), [5, 7])
        XCTAssertEqual(cells.map(\.tokens.allTotal), [115, 117])
        XCTAssertEqual(cells.map(\.answers), [1, 1])
        XCTAssertEqual(cells.map(\.project), ["/work/shelf", "/work/other"])
        XCTAssertEqual(calendar.dateComponents([.day], from: cells[0].day, to: cells[1].day).day, 1)
        XCTAssertEqual(load(days: 1).map(\.tokens.output), [7])
        // A changed file is read again.
        try write(".claude/projects/a/two.jsonl", [claude("m2", "2027-01-15T01:00:00.000Z", output: 70)])
        XCTAssertEqual(load(days: 1).map(\.tokens.output), [70])
    }

    func testCodexCacheReasoningAndRepeatsAreNotCountedTwice() throws {
        let usage = #"{"input_tokens":1000,"cached_input_tokens":800,"output_tokens":50,"reasoning_output_tokens":30,"total_tokens":1050}"#
        try write(".codex/sessions/2027/01/15/rollout-1.jsonl", [#"{"timestamp":"2027-01-15T06:59:00.000Z","type":"session_meta","payload":{"id":"c1","cwd":"/work/shelf"}}"#,
                                                                 #"{"timestamp":"2027-01-15T06:59:01.000Z","type":"turn_context","payload":{"model":"gpt-x"}}"#,
                                                                 codex(usage, total: 1000), codex(usage, total: 1000), codex(usage, total: 2000)])
        let cell = try XCTUnwrap(load().first)
        XCTAssertEqual(cell.tokens, TokenBreakdown(input: 400, output: 100, cacheRead: 1600))
        XCTAssertEqual(cell.tokens.allTotal, 2100)
        XCTAssertEqual(cell.answers, 2)
        XCTAssertEqual(cell.model, "gpt-x")
        XCTAssertEqual(cell.project, "/work/shelf")
        let scan = LocalUsageScanner.scan(options: LocalUsageScanOptions(homeDirectory: home, codexHomeDirectory: home.appendingPathComponent(".codex"), nowMs: now))
        XCTAssertEqual(scan.totals.last5h.tokens.allTotal, 2100)
    }

    func testQuickDatesMatchTheFormatter() {
        let formatter = ISO8601DateFormatter()
        for text in ["2027-01-15T08:00:00Z", "2024-02-29T23:59:59Z", "1999-12-31T00:00:01Z"] {
            XCTAssertEqual(LocalUsageScanner.utcMs(text), formatter.date(from: text).map { Int64($0.timeIntervalSince1970) * 1000 })
        }
        XCTAssertEqual(LocalUsageScanner.utcMs("2027-01-15T08:00:00.123Z"), 1_800_000_000_123)
        for text in ["2027-01-15T08:00:00+01:00", "2027-13-15T08:00:00Z", "2027-01-15 08:00:00Z", "", "2027-01-1xT08:00:00Z"] { XCTAssertNil(LocalUsageScanner.utcMs(text)) }
    }

    /// Set USAGE_REAL=1 to time it with the logs of this Mac. Only sums are printed.
    func testRealLogs() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["USAGE_REAL"] == "1")
        for _ in 0..<2 {
            let start = Date(), cells = UsageHistory.load()
            print("usage", String(format: "%.2f s", Date().timeIntervalSince(start)), "cells", cells.count, "answers", cells.map(\.answers).reduce(0, +),
                  "days", Set(cells.map(\.day)).count, "tokens", cells.map(\.tokens.allTotal).reduce(0, +))
        }
    }
}
