import XCTest
@testable import ToolulaCore

final class PluginMarketplaceTests: XCTestCase {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var manager: OrcaPluginManager { OrcaPluginManager(layout: CorePathLayout(root: root)) }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    func testLiveCatalog() async throws {
        guard let ids = ProcessInfo.processInfo.environment["ORKYN_TEST_MARKET"] else {
            throw XCTSkip("Set ORKYN_TEST_MARKET to comma-separated official plugin IDs or all")
        }
        let market = PluginMarketplace()
        let catalog = try await market.catalog()
        let selected = catalog.filter { ids == "all" ? $0.compatible : ids.split(separator: ",").contains(Substring($0.id)) }
        XCTAssertFalse(selected.isEmpty)
        for plugin in selected {
            do {
                let item = try await market.install(plugin, manager: manager)
                XCTAssertEqual(manager.plugin(id: item.id)?.palettes, item.palettes)
                print("Verified", item.id, item.palettes?.count ?? 0)
                try manager.remove(id: item.id)
            } catch { XCTFail("\(plugin.id): \(error)") }
        }
    }
}

extension PluginMarketplaceTests {
    private func fixture(version: String = "1", execution: String = "data", mode: String = "100644",
                         path: String = "theme.json", mismatched: Bool = false,
                         capabilities: String = "[]") throws -> PluginMarketplace {
        let manifest = Data("""
        {"manifestVersion":2,"id":"orca-test","publisher":"stablyai","version":"\(version)","name":"Test",
         "execution":"\(execution)","capabilities":\(capabilities),
         "contributes":{"themes":[{"id":"sky","path":"theme.json","title":"Sky"}]}}
        """.utf8)
        let theme = Data(##"{"base":"dark","tokens":{"--background":"#010203","--foreground":"#ffffff"}}"##.utf8)
        let hash = PluginMarketplace.contentHash(["orca-plugin.json": manifest, "theme.json": theme])
        let catalog = Data("""
        {"catalogVersion":2,"owner":"stablyai","plugins":[{"id":"stablyai.orca-test","description":"Example","categories":["themes"],
         "source":{"kind":"git","url":"https://github.com/stablyai/orca-plugins.git","path":"plugins/test"},
         "releases":[{"version":"\(version)","name":"Test","execution":"\(execution)","contributes":[{"kind":"themes"}],
         "commit":"\(String(repeating:"a", count:40))","contentHash":"\(mismatched ? String(repeating:"b", count:64) : hash)"}]}]}
        """.utf8)
        let tree = Data("""
        {"truncated":false,"tree":[{"path":"plugins/test/orca-plugin.json","type":"blob","mode":"100644","size":\(manifest.count)},
          {"path":"plugins/test/\(path)","type":"blob","mode":"\(mode)","size":\(theme.count)}]}
        """.utf8)
        return PluginMarketplace { url, _ in
            if url.host == "api.github.com" { return tree }
            switch url.lastPathComponent {
            case "orca-catalog.json": return catalog
            case "orca-plugin.json": return manifest
            case "theme.json": return theme
            default: throw URLError(.badURL)
            }
        }
    }

    private func install(_ market: PluginMarketplace) async throws -> OrcaInstalledPlugin {
        let plugins = try await market.catalog()
        return try await market.install(XCTUnwrap(plugins.first), manager: manager)
    }

    func testTreeFramingAndDirectoryOrder() {
        let files = ["a.json": Data("123".utf8), "a/b": Data("abc".utf8)]
        XCTAssertEqual(PluginMarketplace.contentHash(files), "b122d819108fcb63c632a167e3fd26e57a58c4daa67a44f15fb013b2330e481c")
    }

    func testInstallUpgradeAndUninstall() async throws {
        let first = try await install(fixture())
        XCTAssertEqual(first.palettes?.first?.colors["--background"], 0x010203)
        XCTAssertEqual(first.id, "stablyai.orca-test")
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
        for invalid in try [fixture(execution: "trusted-worker"), fixture(mode: "120000"),
                            fixture(path: "../theme.json"), fixture(mismatched: true),
                            fixture(capabilities: #"[{"kind":"network"}]"#)] {
            do {
                _ = try await install(invalid)
                XCTFail("Accepted invalid plugin")
            } catch is OrcaPluginError {}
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
        let old = try manager.install(source: dir.path)
        try manager.setEnabled(id: old.id, enabled: false)
        _ = try await install(fixture())
        let restored = try XCTUnwrap(manager.plugin(id: old.id))
        XCTAssertFalse(restored.enabled)
        XCTAssertThrowsError(try OrcaWorkerHost.call(plugin: restored, method: "test", manager: manager)) {
            XCTAssertTrue($0.localizedDescription.contains("disabled"))
        }
        XCTAssertEqual(manager.list().count, 2)
    }
}
