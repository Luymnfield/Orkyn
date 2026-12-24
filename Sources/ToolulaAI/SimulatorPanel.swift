import SwiftUI

struct SimulatorDevice: Identifiable, Hashable, Sendable {
    enum Platform: String { case ios, android, avd }
    let platform: Platform
    let serial, name: String
    let running: Bool
    var id: String { platform.rawValue + ":" + serial }

    static func ios(_ data: Data) throws -> [Self] {
        struct List: Decodable {
            struct Device: Decodable { let udid, name, state: String }
            let devices: [String: [Device]]
        }
        let list = try JSONDecoder().decode(List.self, from: data)
        return list.devices.filter { $0.key.contains(".iOS-") }.flatMap { runtime, devices in
            devices.compactMap { dev -> Self? in
                guard UUID(uuidString: dev.udid) != nil else { return nil }
                let version = runtime.components(separatedBy: ".iOS-").last ?? ""
                return Self(platform: .ios, serial: dev.udid, name: dev.name + " · iOS " + version.replacingOccurrences(of: "-", with: "."),
                            running: dev.state == "Booted")
            }
        }.sorted { $0.name < $1.name }
    }

    static func android(_ output: String) -> [Self] {
        output.split(whereSeparator: \.isNewline).compactMap { line in
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count >= 2, fields[0].wholeMatch(of: #/emulator-[0-9]+/#) != nil,
                  fields[1] == "device" else { return nil }
            return Self(platform: .android, serial: String(fields[0]), name: "Android · " + fields[0], running: true)
        }
    }

    static let sdk = ProcessInfo.processInfo.environment["ANDROID_HOME"]
        ?? ProcessInfo.processInfo.environment["ANDROID_SDK_ROOT"]
        ?? NSHomeDirectory() + "/Library/Android/sdk"
    static let adb = sdk + "/platform-tools/adb"
    static let emulator = sdk + "/emulator/emulator"

    static func run(_ exe: String, _ args: [String], launch: Bool = false) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: exe)
        process.arguments = args
        let pipe = Pipe()
        process.standardOutput = launch ? FileHandle.nullDevice : pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        if launch { return Data() }
        let timeout = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 30, execute: timeout)
        defer { timeout.cancel() }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CocoaError(.executableRuntimeMismatch) }
        return data
    }

    static func discover() -> [Self] {
        var devices = (try? ios(run("/usr/bin/xcrun", ["simctl", "list", "devices", "available", "-j"]))) ?? []
        if let data = try? run(adb, ["devices"]) { devices += android(String(decoding: data, as: UTF8.self)) }
        if let data = try? run(emulator, ["-list-avds"]) {
            for avd in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
                where avd.wholeMatch(of: #/[a-zA-Z0-9_][a-zA-Z0-9_.-]*/#) != nil {
                devices.append(Self(platform: .avd, serial: String(avd), name: "AVD · " + avd, running: false))
            }
        }
        return devices
    }

    enum Action { case start, stop, capture }

    func perform(_ action: Action) throws -> Data {
        switch (platform, action) {
        case (.ios, .start):
            _ = try Self.run("/usr/bin/xcrun", ["simctl", "boot", serial])
            return try Self.run("/usr/bin/open", ["-a", "Simulator", "--args", "-CurrentDeviceUDID", serial])
        case (.ios, .stop): return try Self.run("/usr/bin/xcrun", ["simctl", "shutdown", serial])
        case (.ios, .capture): return try Self.run("/usr/bin/xcrun", ["simctl", "io", serial, "screenshot", "-"])
        case (.avd, .start): return try Self.run(Self.emulator, ["-avd", serial], launch: true)
        case (.android, .stop): return try Self.run(Self.adb, ["-s", serial, "emu", "kill"])
        case (.android, .capture): return try Self.run(Self.adb, ["-s", serial, "exec-out", "screencap", "-p"])
        default: throw CocoaError(.featureUnsupported)
        }
    }
}

struct SimulatorPanel: View {
    @State private var devices: [SimulatorDevice] = []
    @State private var image: NSImage?
    @State private var busy = false
    @State private var failed = false
    @State private var stopping: SimulatorDevice?

    var body: some View {
        VStack {
            HStack {
                Text("iOS Simulator  /  Android Emulator").font(.headline)
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button("刷新") { Task { await refresh() } }
            }
            if failed { Text("操作失败，请检查模拟器状态和开发工具。").foregroundStyle(PelorusTheme.danger) }
            if devices.isEmpty && !busy {
                ContentUnavailableView("没有可用模拟器", systemImage: "iphone",
                    description: Text("在 Xcode 中安装 iOS 运行时，或在 Android Studio 创建设备并安装 platform-tools。"))
            } else {
                List(devices) { device in
                    HStack {
                        Text(device.name)
                        Spacer()
                        if device.running {
                            Button("截屏") { perform(.capture, device) }
                            Button("关机") { stopping = device }
                        } else {
                            Button("启动") { perform(.start, device) }
                        }
                    }.buttonStyle(.studioSoft)
                }
                if let image { Image(nsImage: image).resizable().scaledToFit().frame(maxHeight: 245) }
            }
        }.disabled(busy).task { await refresh() }
        .alert("关闭模拟器？", isPresented: Binding(get: { stopping != nil }, set: { if !$0 { stopping = nil } }),
               presenting: stopping) { device in
            Button("取消", role: .cancel) {}
            Button("关机", role: .destructive) { perform(.stop, device) }
        } message: { Text($0.name) }
    }

    private func refresh() async {
        busy = true
        devices = await Task.detached { SimulatorDevice.discover() }.value
        busy = false
    }

    private func perform(_ action: SimulatorDevice.Action, _ device: SimulatorDevice) {
        busy = true
        image = nil
        failed = false
        Task {
            do {
                let data = try await Task.detached { try device.perform(action) }.value
                if action == .capture { image = NSImage(data: data); failed = image == nil }
            } catch { failed = true }
            await refresh()
        }
    }
}
