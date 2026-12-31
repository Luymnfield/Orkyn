import XCTest
import WebKit
@testable import ToolulaAI

@MainActor
final class EmbeddedBrowserTests: XCTestCase {
    /// Settings cover the workbench, and the page appears again afterwards.
    func testAppearingAgainKeepsThePage() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("a.html")
        try Data("<title>A</title><input id=i>".utf8).write(to: file)
        let controller = EmbeddedBrowserController(), page = "page_" + UUID().uuidString
        var loads = 0
        func appear() { controller.configure(pageId: page, profileId: "default", initialURL: file.absoluteString) { _, _ in loads += 1 } }
        appear()
        for _ in 0..<500 where loads == 0 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(loads, 1)
        _ = try await controller.webView.evaluateJavaScript("document.getElementById('i').value = 'half typed'")
        appear()
        try await Task.sleep(for: .seconds(1))
        let typed = try await controller.webView.evaluateJavaScript("document.getElementById('i').value") as? String
        XCTAssertEqual(typed, "half typed")
        XCTAssertEqual(loads, 1)
        XCTAssertTrue(controller.webView.backForwardList.backList.isEmpty)
    }
}
