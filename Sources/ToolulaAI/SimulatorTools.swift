import Foundation
import ImageIO

/// A simulated iPhone, a running Android emulator or an Android device that is switched off (`avd`).
struct SimulatorDevice: Identifiable, Hashable, Sendable {
    enum Platform: String, Sendable { case ios, android, avd }
    enum State: Sendable { case off, starting, running }
    let platform: Platform
    let serial, name, system: String
    var state = State.off
    var lastUsed = ""
    var id: String { platform.rawValue + ":" + serial }
    var tablet: Bool { name.contains("iPad") || name.localizedCaseInsensitiveContains("tablet") }

    /// The devices that can start. Those whose iOS version was removed are left out.
    static func ios(_ data: Data) throws -> [Self] {
        struct List: Decodable {
            struct Device: Decodable {
                let udid, name, state: String
                let isAvailable: Bool?
                let lastUsedAt: String?
            }
            let devices: [String: [Device]]
        }
        return try JSONDecoder().decode(List.self, from: data).devices.filter { $0.key.contains(".iOS-") }.flatMap { runtime, devices in
            let parts = (runtime.components(separatedBy: ".iOS-").last ?? "").split(separator: "-").prefix { Int($0) != nil }
            return devices.compactMap { device -> Self? in
                guard device.isAvailable != false, UUID(uuidString: device.udid) != nil else { return nil }
                return Self(platform: .ios, serial: device.udid, name: device.name, system: "iOS " + parts.joined(separator: "."),
                            state: device.state == "Booted" ? .running : device.state == "Booting" ? .starting : .off, lastUsed: device.lastUsedAt ?? "")
            }
        }
    }

    /// The serial numbers of emulators, without phones on a cable.
    static func android(_ output: String) -> [String] {
        output.split(whereSeparator: \.isNewline).compactMap { line in
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count >= 2, fields[0].wholeMatch(of: #/emulator-[0-9]+/#) != nil, fields[1] == "device" else { return nil }
            return String(fields[0])
        }
    }

    static func plain(avd: String) -> String { avd.replacingOccurrences(of: "_", with: " ") }

    /// Running first, then the last used, then the newest system, phones before tablets.
    static func sorted(_ devices: [Self]) -> [Self] {
        devices.sorted { a, b in
            if (a.state == .off) != (b.state == .off) { return a.state != .off }
            if a.lastUsed != b.lastUsed { return a.lastUsed > b.lastUsed }
            if a.system != b.system { return a.system.localizedStandardCompare(b.system) == .orderedDescending }
            if a.tablet != b.tablet { return b.tablet }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }
}

/// The command-line programs of Xcode and the Android SDK.
struct SimulatorTools: Sendable {
    struct Failure: LocalizedError { let text: String; var errorDescription: String? { text } }

    var xcrun = "/usr/bin/xcrun", xcodebuild = "/usr/bin/xcodebuild", open = "/usr/bin/open"
    /// Without Xcode, `xcrun` would open an installation window, so it is not called then.
    var xcode: String?
    var adb: String?, emulator: String?

    static func find() -> Self {
        var tools = Self()
        let files = FileManager.default, environment = ProcessInfo.processInfo.environment
        let chosen = (try? tools.run("/usr/bin/xcode-select", ["-p"])).map { String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
        tools.xcode = [chosen, "/Applications/Xcode.app/Contents/Developer"].compactMap { $0 }
            .first { $0.contains(".app/") && files.fileExists(atPath: $0) }
        let folders = [environment["ANDROID_HOME"], environment["ANDROID_SDK_ROOT"], NSHomeDirectory() + "/Library/Android/sdk",
                       "/opt/homebrew/share/android-commandlinetools"].compactMap { $0 }
        func tool(_ path: String) -> String? { folders.map { $0 + path }.first(where: files.isExecutableFile) }
        tools.adb = tool("/platform-tools/adb")
        tools.emulator = tool("/emulator/emulator")
        return tools
    }

    func process(_ program: String, _ arguments: [String]) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: program)
        process.arguments = arguments
        if let xcode { process.environment = ProcessInfo.processInfo.environment.merging(["DEVELOPER_DIR": xcode]) { $1 } }
        return process
    }

    @discardableResult
    func run(_ program: String, _ arguments: [String], timeout: Double = 30) throws -> Data {
        let process = process(program, arguments), output = Pipe(), errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let stop = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: stop)
        defer { stop.cancel() }
        final class Box: @unchecked Sendable { var data = Data() }
        let said = Box(), group = DispatchGroup()
        DispatchQueue.global().async(group: group) { said.data = errors.fileHandleForReading.readDataToEndOfFile() }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        group.wait()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let text = String(decoding: said.data + data.prefix(4000), as: UTF8.self).split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            throw Failure(text: text.first { !$0.isEmpty } ?? String(localized: "程序没有回应"))
        }
        return data
    }

    private func simctl(_ arguments: [String], timeout: Double = 30) throws -> Data { try run(xcrun, ["simctl"] + arguments, timeout: timeout) }
    private func adb(_ device: SimulatorDevice, _ arguments: [String], timeout: Double = 30) throws -> Data {
        guard let adb else { throw CocoaError(.fileNoSuchFile) }
        return try run(adb, ["-s", device.serial] + arguments, timeout: timeout)
    }

    func devices() throws -> [SimulatorDevice] {
        var devices = xcode == nil ? [] : try SimulatorDevice.ios(simctl(["list", "devices", "-j"]))
        var awake: Set<String> = []
        if let adb, let list = try? run(adb, ["devices"]) {
            for serial in SimulatorDevice.android(String(decoding: list, as: UTF8.self)) {
                let answer = (try? run(adb, ["-s", serial, "emu", "avd", "name"], timeout: 5)).map { String(decoding: $0, as: UTF8.self) }
                let avd = answer?.split(whereSeparator: \.isNewline).first.map(String.init) ?? serial
                awake.insert(avd)
                devices.append(.init(platform: .android, serial: serial, name: SimulatorDevice.plain(avd: avd), system: "Android", state: .running))
            }
        }
        if let emulator, let list = try? run(emulator, ["-list-avds"]) {
            for avd in String(decoding: list, as: UTF8.self).split(whereSeparator: \.isNewline).map(String.init)
                where avd.wholeMatch(of: #/[a-zA-Z0-9_][a-zA-Z0-9_.-]*/#) != nil && !awake.contains(avd) {
                devices.append(.init(platform: .avd, serial: avd, name: SimulatorDevice.plain(avd: avd), system: "Android"))
            }
        }
        return SimulatorDevice.sorted(devices)
    }

    func start(_ device: SimulatorDevice) throws {
        switch device.platform {
        case .ios:
            do { try run(xcrun, ["simctl", "boot", device.serial], timeout: 120) }
            catch let failure as Failure where failure.text.contains("current state: Boot") {}
            try show(device)
        case .avd:
            guard let emulator else { throw CocoaError(.fileNoSuchFile) }
            // It stays open as long as the device runs. A problem shows in the first seconds.
            let process = process(emulator, ["-avd", device.serial])
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            Thread.sleep(forTimeInterval: 2)
            if !process.isRunning, process.terminationStatus != 0 { throw Failure(text: String(localized: "Android 模拟器自己退出了")) }
        case .android: break
        }
    }

    /// Xcode 27 shows simulators in Device Hub. Older versions have the Simulator app.
    func show(_ device: SimulatorDevice) throws {
        guard device.platform == .ios, let xcode else { return }
        let simulator = xcode + "/Applications/Simulator.app"
        if FileManager.default.fileExists(atPath: simulator) {
            try run(open, ["-a", simulator, "--args", "-CurrentDeviceUDID", device.serial])
        } else {
            try run(open, ["devices://device/open?id=" + device.serial])
        }
    }

    func stop(_ device: SimulatorDevice) throws {
        if device.platform == .ios { _ = try simctl(["shutdown", device.serial]) } else { _ = try adb(device, ["emu", "kill"]) }
    }

    func picture(_ device: SimulatorDevice, small: Bool = false) throws -> Data {
        device.platform == .ios ? try simctl(["io", device.serial, "screenshot", "--type=" + (small ? "jpeg" : "png"), "-"])
            : try adb(device, ["exec-out", "screencap", "-p"])
    }

    func preview(_ device: SimulatorDevice) throws -> CGImage {
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 900] as CFDictionary
        guard let source = CGImageSourceCreateWithData(try picture(device, small: true) as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { throw CocoaError(.fileReadCorruptFile) }
        return image
    }

    enum AndroidInput: Sendable {
        case back, home, recent
        case touch(from: CGPoint, to: CGPoint, preview: CGSize)

        func arguments(width: Int, height: Int) throws -> [String] {
            switch self {
            case .back: return ["keyevent", "KEYCODE_BACK"]
            case .home: return ["keyevent", "KEYCODE_HOME"]
            case .recent: return ["keyevent", "KEYCODE_APP_SWITCH"]
            case let .touch(start, end, size):
                guard (1...32768).contains(width), (1...32768).contains(height),
                      size.width > 0, size.height > 0,
                      abs(size.width / size.height - CGFloat(width) / CGFloat(height)) < 0.02,
                      [start, end].allSatisfy({ (0...size.width).contains($0.x) && (0...size.height).contains($0.y) })
                else { throw Failure(text: String(localized: "画面已变化或操作超出屏幕，请重试。")) }
                func point(_ p: CGPoint) -> [String] {
                    [String(min(width - 1, Int(p.x / size.width * CGFloat(width)))),
                     String(min(height - 1, Int(p.y / size.height * CGFloat(height))))]
                }
                if hypot(end.x - start.x, end.y - start.y) < 4 { return ["tap"] + point(start) }
                return ["swipe"] + point(start) + point(end) + ["300"]
            }
        }
    }

    func input(_ input: AndroidInput, on device: SimulatorDevice) throws {
        guard device.platform == .android, device.state == .running,
              device.serial.wholeMatch(of: #/emulator-[0-9]+/#) != nil else { throw CocoaError(.featureUnsupported) }
        var width = 0, height = 0
        if case .touch = input {
            // The thumbnail is downsampled and Android can rotate between frames.
            guard let source = CGImageSourceCreateWithData(try picture(device) as CFData, nil),
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let w = properties[kCGImagePropertyPixelWidth] as? Int,
                  let h = properties[kCGImagePropertyPixelHeight] as? Int else { throw CocoaError(.fileReadCorruptFile) }
            width = w
            height = h
        }
        let args = try input.arguments(width: width, height: height)
        _ = try adb(device, ["shell", "input"] + args, timeout: 5)
    }

    func switchAppearance(_ device: SimulatorDevice) throws {
        if device.platform == .ios {
            let now = String(decoding: try simctl(["ui", device.serial, "appearance"]), as: UTF8.self)
            _ = try simctl(["ui", device.serial, "appearance", now.contains("dark") ? "light" : "dark"])
        } else {
            let now = String(decoding: try adb(device, ["shell", "cmd uimode night"]), as: UTF8.self)
            _ = try adb(device, ["shell", "cmd uimode night " + (now.contains("yes") ? "no" : "yes")])
        }
    }

    /// An address as people type it. A bare name gets https, this Mac gets http.
    static func address(_ text: String) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(where: \.isWhitespace), !text.hasPrefix("-") else { return nil }
        let local = text.hasPrefix("localhost") || text.hasPrefix("127.0.0.1")
        let full = !local && text.firstMatch(of: #/^[A-Za-z][A-Za-z0-9+.-]*:(?![0-9]+(/|$))/#) != nil ? text : (local ? "http://" : "https://") + text
        return URL(string: full) == nil ? nil : full
    }

    func visit(_ address: String, on device: SimulatorDevice) throws {
        if device.platform == .ios { _ = try simctl(["openurl", device.serial, address]); return }
        // The emulator reaches this Mac under its own number, and its shell reads the line once more.
        let inside = address.replacing(#/^(https?://)(localhost|127\.0\.0\.1)(?=[:/]|$)/#) { $0.1 + "10.0.2.2" }
        _ = try adb(device, ["shell", "am start -a android.intent.action.VIEW -d '" + inside.replacingOccurrences(of: "'", with: "'\\''") + "'"])
    }

    /// Which file a device takes.
    static func fits(_ file: URL, _ device: SimulatorDevice) -> Bool {
        file.pathExtension.lowercased() == (device.platform == .ios ? "app" : "apk")
    }

    func install(_ file: URL, on device: SimulatorDevice) throws {
        guard device.platform == .ios else { _ = try adb(device, ["install", "-r", file.path], timeout: 180); return }
        _ = try simctl(["install", device.serial, file.path], timeout: 180)
        if let id = Bundle(url: file)?.bundleIdentifier { _ = try simctl(["launch", device.serial, id]) }
    }

    /// "… 12.3% (1.1 GB of 8.2 GB)" → 0.123
    static func progress(_ text: String) -> Double? {
        text.matches(of: #/([0-9]+(?:\.[0-9]+)?)%/#).last.flatMap { Double($0.1) }.map { min(1, $0 / 100) }
    }
}
