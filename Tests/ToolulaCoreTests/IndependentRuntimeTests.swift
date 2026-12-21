import Foundation
import XCTest
@testable import ToolulaCore

final class IndependentRuntimeTests: XCTestCase {
    func testControlStringsAndIncompleteEscapes() {
        let c1 = "A\u{9d}title\u{9c}B\u{90}message\u{1b}\\C\u{9b}30mD"
        XCTAssertEqual(PromptText.clean(c1), "ABCD")
        XCTAssertEqual(PromptText.clean("你好\n\u{1b}]hidden"), "你好\n")
        XCTAssertEqual(PromptText.clean("a\u{202e}bc"), "abc")
        XCTAssertEqual(PromptText.clean("A\u{1b}(BB"), "AB")
        XCTAssertNil(ClaudePermissionPresentation.text("\u{1b}[0m\t "))
    }

    func testPatchRejectsPartialOrAmbiguousFileLists() {
        let entry: AgentJSON = ["path": "old", "kind": ["type": "update", "movePath": "new"], "diff": "+a"]
        XCTAssertEqual(PatchReview.render([entry]), "#1  UPDATE  \"old\" → \"new\"\n\n── #1 ──\n+a")
        for path in ["", "a\nb", "a\u{1B}[9mb"] {
            var broken = entry
            broken["path"] = path
            XCTAssertTrue(PatchReview.render([entry, broken]).isEmpty)
        }
    }

    func testApprovalNeedsExplicitOneTimeOption() throws {
        let duplicate = [["kind": "allow_once", "optionId": "1"], ["kind": "allow_once", "optionId": "2"]]
        XCTAssertNil(ACPChoice(duplicate))
        let review = try CodexReview.prepare("item/commandExecution/requestApproval",
                                            ["command": "ls", "availableDecisions": ["acceptForSession", "cancel"]], patch: nil)
        XCTAssertNil(review?.body)
        XCTAssertEqual(review?.no["decision"] as? String, "cancel")
        XCTAssertNil(try CodexReview.prepare("item/fileChange/requestApproval", [:], patch: nil)?.body)
    }

    func testStatusWindowsExpireAndOnlyApprovedFieldsSurvive() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let status = root.appendingPathComponent("status.json")
        let now = Date(timeIntervalSince1970: 1800000000)
        let input = #"{"rate_limits":{"five_hour":{"used_percentage":86,"resets_at":1800000030},"seven_day":{"used_percentage":35,"resets_at":1800000200},"spend_limit":{"currency":"USD"}},"session_id":"private"}"#
        XCTAssertEqual(try ClaudeStatus.record(Data(input.utf8), at: status, now: now).count, 2)
        XCTAssertFalse(try String(contentsOf: status, encoding: .utf8).contains("private"))
        let options = LocalUsageScanOptions(homeDirectory: root, claudeStatusFile: status, nowMs: 1800000031000)
        XCTAssertEqual(LocalUsageScanner.quotaReadings(options: options).map(\.label), ["Claude Weekly"])
        XCTAssertThrowsError(try ClaudeStatus.record(Data(count: 262145), at: status))
        _ = try ClaudeStatus.record(Data("{}".utf8), at: status)
        XCTAssertTrue(LocalUsageScanner.quotaReadings(options: options).isEmpty)
    }

    func testForeignHomeCannotProvideQuotaOrStats() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let foreign = root.appendingPathComponent("Library/Application Support/orca")
        try FileManager.default.createDirectory(at: foreign, withIntermediateDirectories: true)
        let series = #"{"series":{"local|claude|default|session":{"windowMinutes":300,"points":[[1800000000000,99,1800000100000]]}}}"#
        try Data(series.utf8).write(to: foreign.appendingPathComponent("orca-usage-readings.json"))
        try Data(#"{"aggregates":{"totalAgentsSpawned":12,"totalAgentTimeMs":95000}}"#.utf8)
            .write(to: foreign.appendingPathComponent("orca-stats.json"))
        let result = LocalUsageScanner.scan(options: LocalUsageScanOptions(homeDirectory: root, nowMs: 1800000000000))
        XCTAssertTrue(result.quotaReadings.isEmpty)
        XCTAssertNil(result.runtimeStats)
    }
}
