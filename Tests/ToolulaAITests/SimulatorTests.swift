import XCTest
@testable import ToolulaAI

final class SimulatorTests: XCTestCase {
    func testOnlyAvailableEmulatorsAreTargets() throws {
        let ios = Data(#"{"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-18-0":[{"udid":"FECA1746-0123-4AB1-8988-B17CE47CE764","name":"Phone","state":"Booted"}],"watchOS":[]}}"#.utf8)
        let phones = try SimulatorDevice.ios(ios)
        XCTAssertEqual(phones.map(\.name), ["Phone · iOS 18.0"])
        XCTAssertTrue(phones[0].running)
        let adb = "List of devices attached\nemulator-5554\tdevice\nemulator-5556\toffline\nphysical\tdevice"
        XCTAssertEqual(SimulatorDevice.android(adb).map(\.serial), ["emulator-5554"])
    }
}
