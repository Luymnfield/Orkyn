import XCTest
@testable import ToolulaAI

@MainActor
final class ContextLimitTests: XCTestCase {
    private let id = "test-" + UUID().uuidString
    private var loaded = false, loads = 0

    private func manager() -> ModelManager {
        let models = ModelManager()
        models.modelStatus = { _ in self.loaded ? ["state": "loaded", "loaded_context_length": 262_144] : ["state": "not-loaded", "max_context_length": 262_144] }
        models.loadForUse = { _ in self.loads += 1; self.loaded = true }
        return models
    }

    override func tearDown() async throws {
        var seen = UserDefaults.standard.dictionary(forKey: "contextLengths") ?? [:]
        seen[id] = nil
        UserDefaults.standard.set(seen, forKey: "contextLengths")
    }

    func testAnUnloadedModelIsNeverGuessed() async {
        let models = manager()
        let shown = await models.contextLimit(id)
        XCTAssertEqual(shown, 0)
        XCTAssertEqual(loads, 0)
        // A message is about to be sent, so the model is loaded anyway.
        let used = await models.contextLimit(id, loading: true)
        XCTAssertEqual(used, 262_144)
        XCTAssertEqual(loads, 1)
    }

    func testTheLengthIsRememberedAfterTheModelIsUnloaded() async {
        loaded = true
        _ = await manager().contextLimit(id)
        loaded = false
        let later = await manager().contextLimit(id)
        XCTAssertEqual(later, 262_144)
        XCTAssertEqual(loads, 0)
    }

    func testWithoutLMStudioNothingIsLoaded() async {
        let models = manager()
        models.modelStatus = { _ in nil }
        let limit = await models.contextLimit(id, loading: true)
        XCTAssertEqual(limit, 0)
        XCTAssertEqual(loads, 0)
    }
}
