import XCTest
@testable import ToolulaAI

final class SimulatorTests: XCTestCase {
    private let phone = "FECA1746-0123-4AB1-8988-B17CE47CE764"

    func testOnlyAvailableEmulatorsAreTargets() throws {
        let ios = Data(#"""
        {"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-18-0":[{"udid":"\#(phone)","name":"Phone","state":"Booted","isAvailable":true},
        {"udid":"7103C8A9-C7BB-4B4F-A51A-5869BB66D64F","name":"Old","state":"Shutdown","isAvailable":false}],
        "com.apple.CoreSimulator.SimRuntime.iOS-27-2-iPhone19-4":[{"udid":"6C527782-8516-4DD8-9D28-CAC905A40B53","name":"Duo","state":"Booting"}],
        "com.apple.CoreSimulator.SimRuntime.watchOS-27-0":[{"udid":"D2DE587A-B94B-461E-8230-C64895041174","name":"Watch","state":"Booted"}]}}
        """#.utf8)
        let phones = SimulatorDevice.sorted(try SimulatorDevice.ios(ios))
        XCTAssertEqual(phones.map(\.name), ["Duo", "Phone"])
        XCTAssertEqual(phones.map(\.system), ["iOS 27.2", "iOS 18.0"])
        XCTAssertEqual(phones.map(\.state), [.starting, .running])
        XCTAssertEqual(SimulatorDevice.android("List of devices attached\nemulator-5554\tdevice\nemulator-5556\toffline\nphysical\tdevice"), ["emulator-5554"])
    }

    func testLastUsedAndNewestComeFirst() {
        func device(_ name: String, _ system: String, _ used: String = "", _ state: SimulatorDevice.State = .off) -> SimulatorDevice {
            .init(platform: .ios, serial: name, name: name, system: system, state: state, lastUsed: used)
        }
        let sorted = SimulatorDevice.sorted([device("A", "iOS 9.3"), device("B", "iOS 27.2"), device("C", "iOS 18.0", "2026-11-01"), device("D", "iOS 18.0", "", .running)])
        XCTAssertEqual(sorted.map(\.name), ["D", "C", "B", "A"])
    }

    func testAddressesAsPeopleTypeThem() {
        XCTAssertEqual(SimulatorTools.address(" localhost:3000/a "), "http://localhost:3000/a")
        XCTAssertEqual(SimulatorTools.address("example.com:8080"), "https://example.com:8080")
        XCTAssertEqual(SimulatorTools.address("example.com"), "https://example.com")
        XCTAssertEqual(SimulatorTools.address("myapp://open/1"), "myapp://open/1")
        for bad in ["", "-x", "two words"] { XCTAssertNil(SimulatorTools.address(bad)) }
    }

    func testTouchMapsPreviewPixelsAndRejectsRotationAndOutOfBounds() throws {
        let start = CGPoint(x: 50, y: 100)
        let size = CGSize(width: 100, height: 200)
        let tap = SimulatorTools.AndroidInput.touch(from: start, to: start, preview: size)
        XCTAssertEqual(try tap.arguments(width: 1080, height: 2160), ["tap", "540", "1080"])
        XCTAssertThrowsError(try tap.arguments(width: 2160, height: 1080))
        let swipe = SimulatorTools.AndroidInput.touch(from: start, to: CGPoint(x: 100, y: 200), preview: size)
        XCTAssertEqual(try swipe.arguments(width: 1080, height: 2160), ["swipe", "540", "1080", "1079", "2159", "300"])
        let outside = SimulatorTools.AndroidInput.touch(from: start, to: CGPoint(x: -1, y: 170), preview: size)
        XCTAssertThrowsError(try outside.arguments(width: 1080, height: 2160))
    }

    func testProgressOfTheDownload() {
        XCTAssertEqual(SimulatorTools.progress("Downloading iOS 27.2: 11.0% (1 GB of 9 GB)\rDownloading iOS 27.2: 12.5% (…)") ?? 0, 0.125, accuracy: 0.0001)
        XCTAssertNil(SimulatorTools.progress("Finding content..."))
    }

    /// Stand-ins write down how they are called.
    func testCommandsForBothSystems() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("simulator-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("Xcode.app/Developer"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func tool(_ name: String, _ body: String) throws -> String {
            let file = folder.appendingPathComponent(name).path
            try "#!/bin/sh\necho \"\(name) $*\" >> '\(folder.path)/log'\n\(body)\n".write(toFile: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file)
            return file
        }
        func log() throws -> [String] {
            let file = folder.appendingPathComponent("log")
            defer { try? FileManager.default.removeItem(at: file) }
            return try String(contentsOf: file, encoding: .utf8).split(separator: "\n").map(String.init)
        }
        var tools = SimulatorTools()
        tools.xcode = folder.path + "/Xcode.app/Developer"
        tools.xcrun = try tool("xcrun", "case \"$2\" in boot) echo 'Unable to boot device in current state: Booted' >&2; exit 149;; ui) echo dark;; list) echo '{\"devices\":{}}';; shutdown) echo 'No such device' >&2; exit 1;; esac")
        tools.open = try tool("open", "")
        tools.adb = try tool("adb", "case \"$*\" in devices) printf 'List\\nemulator-5554\\tdevice\\n';; *'avd name') printf 'Pixel_9\\r\\nOK\\r\\n';; esac")
        tools.emulator = try tool("emulator", "printf 'Pixel_9\\nPixel_Tablet\\n'")

        let android = try tools.devices()
        XCTAssertEqual(android.map(\.name), ["Pixel 9", "Pixel Tablet"], "A running device is listed once")
        XCTAssertEqual(android.map(\.platform), [.android, .avd])
        _ = try log()

        let ios = SimulatorDevice(platform: .ios, serial: phone, name: "Phone", system: "iOS 27.2")
        XCTAssertThrowsError(try tools.input(.back, on: ios))
        XCTAssertThrowsError(try tools.input(.back, on: android[1]))
        try tools.input(.home, on: android[0])
        XCTAssertEqual(try log(), ["adb -s emulator-5554 shell input keyevent KEYCODE_HOME"])
        try tools.start(ios)
        XCTAssertEqual(try log(), ["xcrun simctl boot " + phone, "open devices://device/open?id=" + phone], "Already on is fine, and Xcode 27 has Device Hub")
        try FileManager.default.createDirectory(atPath: tools.xcode! + "/Applications/Simulator.app", withIntermediateDirectories: true)
        try tools.show(ios)
        XCTAssertTrue(try log()[0].hasSuffix("Simulator.app --args -CurrentDeviceUDID " + phone))
        try tools.switchAppearance(ios)
        XCTAssertEqual(try log().last, "xcrun simctl ui \(phone) appearance light")
        XCTAssertThrowsError(try tools.stop(ios)) { XCTAssertEqual($0.localizedDescription, "No such device") }
        _ = try log()
        try tools.visit("http://localhost:3000/it's", on: android[0])
        XCTAssertEqual(try log(), [#"adb -s emulator-5554 shell am start -a android.intent.action.VIEW -d 'http://10.0.2.2:3000/it'\''s'"#])
        XCTAssertTrue(SimulatorTools.fits(URL(fileURLWithPath: "/a/B.APK"), android[0]))
        XCTAssertFalse(SimulatorTools.fits(URL(fileURLWithPath: "/a/B.apk"), ios))
    }
}
