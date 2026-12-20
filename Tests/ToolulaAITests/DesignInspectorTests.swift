import WebKit
import XCTest
@testable import ToolulaAI

final class DesignInspectorTests: XCTestCase {
    @MainActor private func wait(until condition: () -> Bool) async throws {
        for _ in 0..<150 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTFail("WebKit fixture timed out")
    }

    @MainActor func testSelectionPreviewRestoreAndDetach() async throws {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 640, height: 480), configuration: config)
        let picker = DesignInspector()
        defer { picker.stop() }
        web.loadHTMLString("""
            <title>Picker fixture</title><body>
            <button onclick="window.clicked=true" style="border-top-left-radius:7px;font-size:16px!important">Private label</button>
            <input type="password" value="never-copy" id="private-id" class="private-class">
            </body>
            """, baseURL: nil)
        try await wait { web.title == "Picker fixture" && !web.isLoading }
        picker.start(web)
        let button = "document.querySelector('button')"
        let field = "document.querySelector('input')"
        _ = try await web.evaluateJavaScript("\(button).click()")
        try await wait { picker.sample != nil }
        let original = try XCTUnwrap(picker.sample)
        XCTAssertFalse(original.draft(note: "").contains("Private label"))
        let intercepted = try await web.evaluateJavaScript("!window.clicked && !window.orkynDesign") as? Bool
        XCTAssertEqual(intercepted, true)
        picker.preview(.larger)
        try await wait { picker.sample?.fontSize == 17 }
        picker.preview(.rounder)
        try await wait { picker.sample?.radius == "9px" }
        picker.preview(.restore)
        try await wait { picker.sample?.modified == false }
        XCTAssertEqual(picker.sample, original)
        picker.preview(.smaller)
        try await wait { picker.sample?.fontSize == 15 }
        _ = try await web.evaluateJavaScript("\(button).style.color = 'red'; \(field).click()")
        let pageChange = try await web.evaluateJavaScript("\(button).style.color") as? String
        XCTAssertEqual(pageChange, "red")
        try await wait { picker.sample?.path.contains("input") == true }
        let draft = try XCTUnwrap(picker.sample).draft(note: "Make the input larger")
        XCTAssertTrue(draft.contains("Make the input larger"))
        for token in ["never-copy", "private-id", "private-class"] { XCTAssertFalse(draft.contains(token)) }
        let before = try await web.evaluateJavaScript("\(button).style.fontSize + \(button).style.getPropertyPriority('font-size')") as? String
        XCTAssertEqual(before, "16pximportant")
        picker.preview(.larger)
        try await wait { picker.sample?.modified == true }
        picker.stop()
        XCTAssertNil(picker.sample)
        let restored = try await web.evaluateJavaScript("\(button).click(); window.clicked && !\(field).style.fontSize") as? Bool
        XCTAssertEqual(restored, true)
    }
}
