import XCTest
@testable import ToolulaCore

final class PluginMarketplaceTests: XCTestCase {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var manager: OrkynPluginManager { OrkynPluginManager(layout: CorePathLayout(root: root)) }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    func testOfflineCatalogAndRoundtrip() async throws {
        let market = PluginMarketplace()
        let catalog = try await market.catalog()
        XCTAssertEqual(Set(catalog.map(\.id)).count, 17)
        for theme in catalog {
            let item = try await market.install(theme, manager: manager)
            XCTAssertEqual(item.palettes?.count, 4)
            XCTAssertEqual(manager.plugin(id: item.id)?.palettes, item.palettes)
            XCTAssertEqual(try OrkynPluginManifest.load(from: URL(fileURLWithPath: item.installPath)), item.manifest)
            XCTAssertThrowsError(try MarketPlugin(theme.bytes))
        }
    }

    func testImportSDKExampleAndPreservePreviouslyInstalledPalette() async throws {
        let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Examples/Plugins/harbor.json")
        let older = manager.pluginsDir.appendingPathComponent("legacy.night")
        try FileManager.default.createDirectory(at: older, withIntermediateDirectories: true)
        let previous = """
        [{"manifest":{"manifestVersion":2,"id":"legacy.night","name":"Night","version":"2"},
          "installPath":"\(older.path)","enabled":true,"source":"previous","installedAt":"2026-10-10T00:00:00Z",
          "contentHash":"legacy","palettes":[{"id":"legacy.night/app/blue","title":"Blue",
          "mode":"dark","terminal":false,"colors":{"--background":255}}]}]
        """
        try Data(previous.utf8).write(to: manager.registryURL)
        let market = PluginMarketplace()
        let imported = try market.readTheme(path)
        let item = try await market.install(imported, manager: manager)
        XCTAssertEqual(item.id, "studio.harbor")
        XCTAssertEqual(item.palettes?.count, 4)
        XCTAssertEqual(manager.plugin(id: "legacy.night")?.palettes?.first?.colors["--background"], 255)
        try manager.remove(id: item.id)
        XCTAssertEqual(manager.list().first?.contentHash, "legacy")
    }

    func testImportedDataCannotDeclareExecutableBehavior() async throws {
        let body = String(decoding: try fixture().bytes, as: UTF8.self)
        let text = #"{"main":"worker.js","execution":"trusted-worker","# + body.dropFirst()
        let plugin = try MarketPlugin(Data(text.utf8))
        let item = try await install(plugin)
        XCTAssertEqual(item.manifest.execution, "data")
        XCTAssertNil(item.manifest.main)
        XCTAssertEqual(item.contentHash, try fixture().contentHash)
        XCTAssertThrowsError(try OrkynWorkerHost.call(plugin: item, method: "test", manager: manager))
    }

    private func fixture(version: String = "1") throws -> MarketPlugin {
        let json = """
        {"format":1,"id":"local.test","name":"Rain","license":"MIT","version":"\(version)",
        "light":{"background":"#010203","foreground":"#101010","surface":"#dddddd","accent":"#ff7777"},
        "dark":{"background":"#111111","foreground":"#efefef","surface":"#212121","accent":"#335599"}}
        """
        return try MarketPlugin(Data(json.utf8))
    }

    private func install(_ plugin: MarketPlugin) async throws -> OrkynInstalledPlugin {
        try await PluginMarketplace().install(plugin, manager: manager)
    }

    func testInstallUpgradeAndUninstall() async throws {
        let first = try await install(fixture())
        XCTAssertEqual(first.palettes?.first?.colors["--background"], 0x010203)
        XCTAssertEqual(first.id, "local.test")
        try manager.setEnabled(id: first.id, enabled: false)
        let next = try await install(fixture(version: "2"))
        XCTAssertFalse(next.enabled)
        XCTAssertEqual(manager.plugin(id: first.id)?.manifest.version, "2")
        try manager.setEnabled(id: first.id, enabled: true)
        XCTAssertEqual(manager.list().first?.enabled, true)
        try manager.remove(id: first.id)
        XCTAssertTrue(manager.list().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: next.installPath))
    }

    func testRejectUnsupportedOrInvalidUpdatesAndKeepInstallation() async throws {
        let first = try await install(fixture())
        let json = String(decoding: try fixture().bytes, as: UTF8.self)
        for invalid in [json.replacingOccurrences(of: "local.test", with: "../bad"),
                        json.replacingOccurrences(of: "#010203", with: "invalid"),
                        json.replacingOccurrences(of: "local.test", with: "orkyn.test"),
                        json + String(repeating: " ", count: 65537)] {
            XCTAssertThrowsError(try MarketPlugin(Data(invalid.utf8)))
            XCTAssertEqual(manager.list().first?.contentHash, first.contentHash)
            XCTAssertTrue(FileManager.default.fileExists(atPath: first.installPath + "/theme.json"))
        }
        XCTAssertThrowsError(try manager.remove(id: ".."))
        XCTAssertThrowsError(try manager.remove(id: "registry.json"))
        XCTAssertEqual(manager.list().count, 1)
    }

    func testLegacyWorkerPreservedAndDisabledCallsRejected() async throws {
        let dir = root.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let json = #"{"manifestVersion":2,"id":"model-usage","name":"Usage","version":"1","execution":"trusted-worker","main":"worker.js"}"#
        try Data(json.utf8).write(to: dir.appendingPathComponent("orca-plugin.json"))
        XCTAssertThrowsError(try manager.install(source: dir.path))
        try Data(json.utf8).write(to: dir.appendingPathComponent("orkyn-plugin.json"))
        let old = try manager.install(source: dir.path)
        let native = URL(fileURLWithPath: old.installPath).appendingPathComponent("orkyn-plugin.json")
        try FileManager.default.removeItem(at: native)
        XCTAssertThrowsError(try OrkynWorkerHost.call(plugin: old, method: "test", manager: manager)) {
            XCTAssertTrue($0.localizedDescription.contains("orkyn-plugin.json"))
        }
        XCTAssertThrowsError(try OrkynWorkerHost.fetchUsageSnapshot(plugin: old, forceRefresh: false, manager: manager))
        try manager.setEnabled(id: old.id, enabled: false)
        _ = try await install(fixture())
        let restored = try XCTUnwrap(manager.plugin(id: old.id))
        XCTAssertFalse(restored.enabled)
        XCTAssertThrowsError(try OrkynWorkerHost.call(plugin: restored, method: "test", manager: manager)) {
            XCTAssertTrue($0.localizedDescription.contains("disabled"))
        }
        XCTAssertEqual(manager.list().count, 2)
    }
}
