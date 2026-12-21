import XCTest
@testable import ToolulaAI

final class ProviderCatalogTests: XCTestCase {
    func testRegionalPresetsAndSearch() throws {
        let catalog = Provider.presets
        XCTAssertEqual(Set(catalog.map(\.id)).count, catalog.count)
        XCTAssertEqual(Set(catalog.map(\.baseURL)).count, catalog.count)
        for preset in catalog where preset.needsKey {
            let url = try XCTUnwrap(URL(string: preset.baseURL))
            XCTAssertEqual(url.scheme, "https")
            XCTAssertNotNil(url.host)
            XCTAssertEqual(URL(string: preset.keyURL)?.scheme, "https")
            XCTAssertTrue(preset.matches(try XCTUnwrap(url.host)))
            XCTAssertTrue(SettingsPage.results(for: preset.name).contains(.cloud))
        }
        let queries = ["月之暗面 cn": "api.moonshot.cn", "KIMI global": "api.moonshot.ai",
                       "智谱 cn": "open.bigmodel.cn", "glm 国际": "api.z.ai", "通义千问": "dashscope.aliyuncs.com",
                       "硅基流动": "api.siliconflow.cn", "MiniMax": "api.minimax.io",
                       "together": "api.together.ai", "Fireworks": "api.fireworks.ai"]
        for (query, host) in queries {
            let matches = catalog.filter { $0.matches(query) }
            XCTAssertEqual(matches.compactMap { URL(string: $0.baseURL)?.host }, [host])
            XCTAssertEqual(matches.first?.kind, "openai")
        }
    }

    func testModelIDsSurviveRefreshAndRelaunch() throws {
        var p = Provider(name: "Example", baseURL: "https://example.org/v1")
        let data = Data(#"{"data":[{"id":"accounts/demo/models/model-a"},{"id":"a"},{"id":"a"},{"id":" "},{}]}"#.utf8)
        XCTAssertTrue(try p.applyCatalog(data))
        XCTAssertEqual(p.models, ["a", "accounts/demo/models/model-a"])
        XCTAssertEqual(p.enabledModels, p.models)
        p.enabledModels = []
        p.addManualModel(" custom/deployment ")
        p.addManualModel("custom/deployment")
        p = try JSONDecoder().decode(Provider.self, from: JSONEncoder().encode(p))
        XCTAssertTrue(try p.applyCatalog(data))
        XCTAssertEqual(p.models, ["a", "accounts/demo/models/model-a", "custom/deployment"])
        XCTAssertEqual(p.enabledModels, ["custom/deployment"])
        let before = p
        XCTAssertFalse(try p.applyCatalog(Data(#"{"data":[]}"#.utf8)))
        XCTAssertEqual(before, p)
    }

    func testExistingProvidersAndGeminiModelPrefix() throws {
        let json = #"{"id":"12345678-0000-0000-0000-123456789012","name":"Gemini","baseURL":"https://generativelanguage.googleapis.com/v1beta/openai","needsKey":true,"models":["abc"],"enabledModels":[],"kind":"openai"}"#
        var p = try JSONDecoder().decode(Provider.self, from: Data(json.utf8))
        XCTAssertNil(p.manualModels)
        XCTAssertTrue(try p.applyCatalog(Data(#"{"data":[{"id":"models/abc"}]}"#.utf8)))
        XCTAssertEqual(p.models, ["abc"])
        XCTAssertTrue(p.enabledModels.isEmpty)
    }
}
