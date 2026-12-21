import AppKit
import SwiftUI
import XCTest
import ToolulaCore
@testable import ToolulaAI

final class WorkbenchExperienceTests: XCTestCase {
    func testPaletteRankingAndStableCutoff() {
        let commands = (0..<10000).map { index in
            PaletteCommand(id: String(index), kind: .action, icon: "book",
                           title: index.isMultiple(of: 5) ? "Project \(index)" : "My project \(index)") {}
        }
        XCTAssertEqual(PaletteSearch.filter(commands, "  PrOject ").map(\.id), (0..<60).map { String(5 * $0) })
        XCTAssertEqual(PaletteSearch.filter(commands, "", limit: 3).map(\.id), ["0","1","2"])
        XCTAssertTrue(PaletteSearch.filter(commands, "", limit: 0).isEmpty)
        let keys = WorkspaceCommand.allCases.map(\.shortcut)
        XCTAssertEqual(Set(keys).count, keys.count)
    }

    @MainActor func testGuideInBothAppearances() throws {
        _ = NSApplication.shared
        for mode in [ColorScheme.light, .dark] {
            let view = StartGuide().environmentObject(AppState()).environment(\.colorScheme, mode)
            let renderer = ImageRenderer(content: view)
            let image = try XCTUnwrap(renderer.nsImage)
            XCTAssertEqual(image.size.width, 525, accuracy: 1)
            XCTAssertLessThan(image.size.height, 620)
            if let dir = ProcessInfo.processInfo.environment["ORKYN_PREVIEW_DIR"] {
                let bitmap = NSBitmapImageRep(data: try XCTUnwrap(image.tiffRepresentation))
                let png = try XCTUnwrap(bitmap?.representation(using: .png, properties: [:]))
                try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("guide-\(mode).png"))
            }
        }
    }
}

extension WorkbenchExperienceTests {
    /// Opt in with an isolated home. No network or real accounts are needed.
    @MainActor func testWindowPreviews() async throws {
        guard let dir = ProcessInfo.processInfo.environment["ORKYN_PREVIEW_DIR"],
              let home = ProcessInfo.processInfo.environment["TOOLULA_TEST_HOME"], !home.isEmpty,
              ProcessInfo.processInfo.environment["ORKYN_TEST_MARKET"] != nil else { return }
        _ = NSApplication.shared
        for dark in [false, true] {
            for panel in ["resources", "market", "accounts", "remote", "pair"] {
                let market = panel == "market"
                let initial = try? JSONDecoder().decode(ResourceRevision.self, from: Data(contentsOf: URL(fileURLWithPath: dir).appendingPathComponent("example.json")))
                let size = panel == "resources" ? CGSize(width: 940, height: 640) : panel == "accounts" ? CGSize(width: 640, height: 465) : market ? CGSize(width: dark ? 900 : 720, height: dark ? 630 : 480)
                                  : CGSize(width: dark ? 660 : 570, height: dark ? 610 : 535)
                let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless],
                                      backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                defer { window.close() }
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                let content = panel == "resources" ? AnyView(GitHubResourceCenter(initial: initial)) : panel == "accounts" ? AnyView(AccountCenter()) : market ? AnyView(PluginMarketView()) : AnyView(RemoteView(initialPage: panel == "pair" ? 1 : 0).environmentObject(AppState()))
                let host = NSHostingView(rootView: content.environment(\.colorScheme, dark ? .dark : .light))
                window.contentView = host
                window.setContentSize(size)
                window.setFrameOrigin(NSPoint(x: -5200, y: -5200))
                window.orderBack(nil)
                try await Task.sleep(for: .milliseconds(market ? 2300 : 350))
                host.layoutSubtreeIfNeeded()
                XCTAssertEqual(host.bounds.width, size.width, accuracy: 1)
                XCTAssertEqual(host.bounds.height, size.height, accuracy: 1)
                XCTAssertLessThanOrEqual(host.fittingSize.width, size.width + 1, panel)
                let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: rep)
                let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                let name = panel + (dark ? "-dark.png" : "-light.png")
                try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
            }
        }
    }
}
