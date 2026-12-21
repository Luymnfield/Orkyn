import AppKit
import SwiftUI
import XCTest
import ToolulaCore
@testable import ToolulaAI

final class PluginThemesTests: XCTestCase {
    @MainActor func testSelectionRestoresAndClearsWhenDisabled() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let json = """
        {"manifest":{"manifestVersion":2,"id":"demo","version":"1","name":"Demo"},
        "source":"test","installPath":"demo","enabled":true,"installedAt":0,
        "palettes":[{"id":"sky","title":"Sky","mode":"dark","terminal":false,"colors":{"--background":255}},
                    {"id":"sea","title":"Sea","mode":"light","terminal":true,"colors":{"background":16711680}}]}
        """
        var plugin = try JSONDecoder().decode(OrkynInstalledPlugin.self, from: Data(json.utf8))
        let themes = PluginThemes(defaults: defaults)
        for palette in plugin.palettes ?? [] { themes.toggle(palette) }
        let restored = PluginThemes(defaults: defaults)
        restored.reload([plugin])
        XCTAssertEqual(restored.active["dark"]?.id, "sky")
        XCTAssertEqual(restored.active["terminal"]?.id, "sea")
        _ = NSApplication.shared
        let terminal = TerminalSurface()
        terminal.updateColors(.light, palette: restored.active["terminal"])
        XCTAssertEqual(terminal.view.nativeBackgroundColor.usingColorSpace(.sRGB)?.redComponent, 1)
        plugin.enabled = false
        restored.reload([plugin])
        XCTAssertTrue(restored.active.isEmpty)
        terminal.updateColors(.light)
        XCTAssertNotEqual(terminal.view.nativeBackgroundColor.usingColorSpace(.sRGB)?.redComponent, 1)
        plugin.enabled = true
        restored.reload([plugin])
        XCTAssertTrue(restored.active.isEmpty)
    }
}
