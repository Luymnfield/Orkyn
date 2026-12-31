import XCTest
@testable import ToolulaAI

final class GreetingTests: XCTestCase {
    func testOwnNameWinsAndAnEmptyOneFallsBackToTheMac() {
        XCTAssertEqual(Greeting.name("  Mia \n Lee ", detected: "Mac"), "Mia Lee")
        XCTAssertEqual(Greeting.name(" \n ", detected: "Mac"), "Mac")
        XCTAssertEqual(Greeting.name(String(repeating: "a", count: 90), detected: "Mac").count, 40)
        XCTAssertFalse(Greeting.detected.isEmpty)
    }

    @MainActor func testEveryLineNamesThePersonAndNoneComesTwiceInARow() {
        let lines = Greeting.lines("Mia %@")
        XCTAssertEqual(Set(lines).count, lines.count)
        XCTAssertTrue(lines.allSatisfy { $0.contains("Mia %@") })
        let picks = (0..<300).map { _ in Greeting.pick() }
        XCTAssertFalse(zip(picks, picks.dropFirst()).contains { $0 == $1 })
        XCTAssertEqual(Set(picks), Set(lines.indices))
    }
}
