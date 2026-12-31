import os
import Security
import XCTest
@testable import ToolulaCore

final class KeychainItemsTests: XCTestCase {
    func testASlowReadIsAnnouncedAndItsItemLeftAlone() async throws {
        let said = OSAllocatedUnfairLock(initialState: [Bool]())
        KeychainItems.onWait { waiting in said.withLock { $0.append(waiting) } }
        defer { KeychainItems.onWait(nil) }
        let answer = DispatchSemaphore(value: 0)
        let read = Task { await KeychainItems.load { KeychainItems.reading("orkyn-test", "one", patience: 0.05) { answer.wait(); return 7 } } }
        for _ in 0..<400 where said.withLock({ $0.isEmpty }) { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(said.withLock { $0 }, [true])
        // The item is not in the Keychain, so only the running read can say that it exists.
        XCTAssertTrue(KeychainItems.exists([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "orkyn-test", kSecAttrAccount as String: "one"]))
        XCTAssertFalse(KeychainItems.isReading("orkyn-test\ntwo"))
        answer.signal()
        let value = await read.value
        XCTAssertEqual(value, 7)
        XCTAssertEqual(said.withLock { $0 }, [true, false])
        XCTAssertFalse(KeychainItems.isReading("orkyn-test\none"))
    }

    func testAQuickReadSaysNothing() async throws {
        let said = OSAllocatedUnfairLock(initialState: 0)
        KeychainItems.onWait { _ in said.withLock { $0 += 1 } }
        defer { KeychainItems.onWait(nil) }
        XCTAssertEqual(KeychainItems.reading("orkyn-test", "quick", patience: 0.05) { 1 }, 1)
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(said.withLock { $0 }, 0)
    }
}
