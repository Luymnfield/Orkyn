import AppKit
import SwiftUI

/// What the simulator page knows. A download goes on when the window is closed.
@MainActor
final class Simulators: ObservableObject {
    static let shared = Simulators()

    enum Download: Equatable { case none, running(Double?), failed(String) }
    struct Notice: Equatable { let text: String; var problem = false }

    @Published private(set) var devices: [SimulatorDevice] = []
    @Published private(set) var loaded = false
    @Published private(set) var pictures: [String: CGImage] = [:]
    @Published private(set) var starting: [String: Date] = [:]
    @Published private(set) var busy: [String: LocalizedStringKey] = [:]
    @Published private(set) var download = Download.none
    @Published var notice: Notice?
    @Published private(set) var tools = SimulatorTools()
    private var process: Process?
    private let fixed: Bool

    init(tools: SimulatorTools? = nil) {
        fixed = tools != nil
        if let tools { self.tools = tools }
    }

    var awake: [SimulatorDevice] { devices.filter { $0.state == .running } }
    var asleep: [SimulatorDevice] { devices.filter { $0.state != .running } }
    var hasIOS: Bool { devices.contains { $0.platform == .ios } }
    var hasAndroid: Bool { devices.contains { $0.platform != .ios } }
    func isStarting(_ device: SimulatorDevice) -> Bool { device.state == .starting || starting[device.id] != nil }

    /// Runs while the page is on screen. Nobody has to press "refresh".
    func watch() async {
        var round = 0
        while !Task.isCancelled {
            if round % 4 == 0 || !starting.isEmpty { await refresh() }
            await look()
            round += 1
            try? await Task.sleep(for: .seconds(1.5))
            while !Task.isCancelled, !visible { try? await Task.sleep(for: .seconds(1)) }
        }
    }

    private var visible: Bool {
        guard let window = NSApp.windows.first(where: { $0.identifier?.rawValue.contains("remote") == true }) else { return true }
        return window.occlusionState.contains(.visible)
    }

    func refresh() async {
        let old = tools, fixed = fixed
        let (found, list) = await Task.detached { () -> (SimulatorTools, Result<[SimulatorDevice], Error>) in
            let tools = fixed ? old : SimulatorTools.find()
            return (tools, Result { try tools.devices() })
        }.value
        tools = found
        switch list {
        case .success(let list): if list != devices { devices = list }
        case .failure(let error): if !loaded { notice = .init(text: error.localizedDescription, problem: true) }
        }
        let on = Set(awake.map(\.id)), names = Set(awake.map(\.name))
        pictures = pictures.filter { on.contains($0.key) }
        for (id, since) in starting {
            // An Android device gets another number once it runs, but keeps its name.
            let up = on.contains(id) || id.hasPrefix("avd:") && names.contains(SimulatorDevice.plain(avd: String(id.dropFirst(4))))
            if up || Date().timeIntervalSince(since) > 180 { starting[id] = nil }
        }
        loaded = true
    }

    private func look() async {
        let tools = tools
        for device in awake {
            if let image = await Task.detached(operation: { try? tools.preview(device) }).value { pictures[device.id] = image }
        }
    }

    /// One thing at a time per device. The page stays usable meanwhile.
    private func work(_ device: SimulatorDevice, _ what: LocalizedStringKey, done: String? = nil,
                      _ action: @escaping @Sendable (SimulatorTools) throws -> Void) async {
        guard busy[device.id] == nil else { return }
        busy[device.id] = what
        notice = nil
        let tools = tools
        let result = await Task.detached { Result { try action(tools) } }.value
        busy[device.id] = nil
        switch result {
        case .success: if let done { notice = .init(text: done) }
        case .failure(let error): notice = .init(text: String(localized: "没有成功：\(error.localizedDescription)"), problem: true)
        }
    }

    func start(_ device: SimulatorDevice) async {
        starting[device.id] = Date()
        await work(device, "正在启动…") { try $0.start(device) }
        if notice?.problem == true { starting[device.id] = nil }
        await refresh()
    }

    func stop(_ device: SimulatorDevice) async {
        await work(device, "正在关机…") { try $0.stop(device) }
        await refresh()
    }

    func show(_ device: SimulatorDevice) async { await work(device, "正在打开…") { try $0.show(device) } }

    func input(_ input: SimulatorTools.AndroidInput, on device: SimulatorDevice) async {
        guard awake.contains(device), busy[device.id] == nil else { return }
        await work(device, "正在操作…") { try $0.input(input, on: device) }
        if notice?.problem != true {
            let tools = tools
            try? await Task.sleep(for: .milliseconds(200))
            if let image = await Task.detached(operation: { try? tools.preview(device) }).value,
               awake.contains(device) { pictures[device.id] = image }
        }
    }

    func switchAppearance(_ device: SimulatorDevice) async {
        await work(device, "正在切换…") { try $0.switchAppearance(device) }
        await look()
    }

    func visit(_ text: String, on device: SimulatorDevice) async {
        guard let address = SimulatorTools.address(text) else { return notice = .init(text: String(localized: "这不像是一个网址。"), problem: true) }
        await work(device, "正在打开…") { try $0.visit(address, on: device) }
        await look()
    }

    func install(_ file: URL, on device: SimulatorDevice) async {
        guard SimulatorTools.fits(file, device) else {
            return notice = .init(text: device.platform == .ios ? String(localized: "iPhone 模拟器需要 .app 文件，由 Xcode 为模拟器编译。") : String(localized: "Android 模拟器需要 .apk 文件。"), problem: true)
        }
        let name = file.deletingPathExtension().lastPathComponent
        await work(device, "正在安装…", done: String(localized: "\(name) 已装好")) { try $0.install(file, on: device) }
        await look()
    }

    /// The full picture, not the small one on the page.
    func picture(_ device: SimulatorDevice) async -> Data? {
        final class Box: @unchecked Sendable { var data: Data? }
        let box = Box()
        await work(device, "正在截图…") { box.data = try $0.picture(device) }
        return box.data
    }

    // MARK: Download

    func downloadIOS() {
        guard process == nil else { return }
        let process = tools.process(tools.xcodebuild, ["-downloadPlatform", "iOS"]), pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        notice = nil
        do { try process.run() } catch { return download = .failed(error.localizedDescription) }
        self.process = process
        download = .running(nil)
        Task {
            let said = await Task.detached { () -> String in
                var last = ""
                while case let data = pipe.fileHandleForReading.availableData, !data.isEmpty {
                    let text = String(decoding: data, as: UTF8.self)
                    if let line = text.split(whereSeparator: \.isNewline).last(where: { !$0.allSatisfy(\.isWhitespace) }) { last = String(line) }
                    if let level = SimulatorTools.progress(text) { await self.reached(level) }
                }
                process.waitUntilExit()
                return last
            }.value
            guard self.process === process else { return }
            self.process = nil
            download = process.terminationStatus == 0 ? .none : .failed(said)
            await refresh()
        }
    }

    private func reached(_ level: Double) { if process != nil { download = .running(level) } }

    func cancelDownload() {
        process?.interrupt()
        process = nil
        download = .none
    }
}
