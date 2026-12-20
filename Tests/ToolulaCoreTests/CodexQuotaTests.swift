import Foundation
import XCTest
@testable import ToolulaCore

final class CodexQuotaTests: XCTestCase {
    private func session(_ lines: [String]) throws -> (URL, Int64) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("codex-\(UUID()).jsonl")
        try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return (url, 1_000)
    }

    private func event(_ limits: String, at: String = "2026-12-20T10:00:00Z") -> String {
        #"{"timestamp":"\#(at)","type":"event_msg","payload":{"type":"token_count","rate_limits":\#(limits)}}"#
    }

    func testLatestWindowsAndResetHandling() throws {
        let now: Int64 = 1_800_000_000_000
        let file = try session([
            event(#"{"limit_id":"codex","primary":{"used_percent":10.0,"window_minutes":300,"resets_at":1800009000},"secondary":null}"#),
            event(#"{"limit_id":"codex","primary":{"used_percent":100.0,"window_minutes":300,"resets_at":1800009000},"secondary":{"used_percent":47.0,"window_minutes":10080,"resets_at":1800500000}}"#),
            event(#"{"limit_id":"premium","primary":null,"secondary":null}"#),
        ])
        let readings = LocalUsageScanner.latestCodexQuota([file], nowMs: now)
        XCTAssertEqual(readings.map(\.key), ["local|codex|default|session", "local|codex|default|weekly"])
        XCTAssertEqual(readings.map(\.usedPercent), [100, 47])
        XCTAssertEqual(readings.first?.resetsAt, 1_800_009_000_000)

        // After the 5h window resets only the weekly reading remains.
        let later = LocalUsageScanner.latestCodexQuota([file], nowMs: 1_800_009_000_001)
        XCTAssertEqual(later.map(\.usedPercent), [47])
        XCTAssertTrue(LocalUsageScanner.latestCodexQuota([try session([event(#"{"primary":null}"#)])], nowMs: now).isEmpty)
    }
}
