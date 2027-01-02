import AppKit
import SwiftUI
import XCTest
@testable import ToolulaAI

final class QuietOceanTests: XCTestCase {
    func testReadingSurfacesAndActionsInBothAppearances() throws {
        for style in [NSAppearance.Name.aqua, .darkAqua] {
            let appearance = try XCTUnwrap(NSAppearance(named: style))
            appearance.performAsCurrentDrawingAppearance {
                let backgrounds = [PelorusTheme.canvas, PelorusTheme.sidebar, PelorusTheme.surface, PelorusTheme.surfaceMuted]
                for background in backgrounds {
                    check(PelorusTheme.ink, on: background, minimum: 7)
                    check(PelorusTheme.subtle, on: background)
                    check(PelorusTheme.accentText, on: background)
                }
                check(PelorusTheme.accentText, on: PelorusTheme.navSelected)
                check(PelorusTheme.onAccent, on: PelorusTheme.accent)
                check(PelorusTheme.ink, on: PelorusTheme.userBubble, minimum: 7)
                check(PelorusTheme.amber, on: PelorusTheme.canvas)
                check(PelorusTheme.live, on: PelorusTheme.canvas)
            }
        }
    }

    private func check(_ foreground: Color, on background: Color, minimum: Double = 4.5,
                       file: StaticString = #filePath, line: UInt = #line) {
        func luminance(_ color: Color) -> Double {
            guard let rgb = NSColor(color).usingColorSpace(.sRGB) else {
                XCTFail("Expected an sRGB color", file: file, line: line)
                return .nan
            }
            func linear(_ component: CGFloat) -> Double {
                let x = Double(component)
                return x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(rgb.redComponent) + 0.7152 * linear(rgb.greenComponent) + 0.0722 * linear(rgb.blueComponent)
        }
        let a = luminance(foreground)
        let b = luminance(background)
        XCTAssertGreaterThanOrEqual((max(a, b) + 0.05) / (min(a, b) + 0.05), minimum,
                                    "\(NSAppearance.currentDrawing().name.rawValue)", file: file, line: line)
    }

    /// Colours that are never equal make SwiftUI draw every text again on each change.
    func testTheSameColourIsEqualEachTime() {
        XCTAssertEqual(PelorusTheme.ink, PelorusTheme.ink)
        XCTAssertEqual(PelorusTheme.subtle, PelorusTheme.subtle)
        XCTAssertNotEqual(PelorusTheme.ink, PelorusTheme.subtle)
    }
}
