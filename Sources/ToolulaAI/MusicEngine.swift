import AppKit
import CryptoKit
import SwiftUI

// MARK: - ACE Music: 在本机写歌的服务 (官方命令行程序 acemusic, 代码 Apache-2.0; 模型权重用它自己的社区许可)
//
// Orkyn 不附带也不转发程序和模型: 用户同意条款后, 都从官方发布页直接下载。
// 服务只监听本机, 空闲 15 分钟或退出 Orkyn 时, 由 Orkyn 启动的服务会自动关掉。

@MainActor
final class MusicEngine: ObservableObject {
    static let shared = MusicEngine()

    // 许可要求: 用户写歌、听歌的页面上要一直看得到这个链接
    nonisolated static let homepage = URL(string: "https://acemusic.ai")!
    nonisolated static let license = URL(string: "https://huggingface.co/ACE-Music/ACE-Music-V1-Flash/blob/main/LICENSE")!
    nonisolated static let release = "https://github.com/ACE-Music/ACE-Music-V1-Flash/releases/latest/download/acemusic-darwin-arm64.tar.gz"
    /// Date of the acceptable-use policy the summary was written from. A newer one asks again.
    nonisolated static let termsVersion = "2026-12-08"
    static let needGB = 14.0

    @Published var accepted = UserDefaults.standard.string(forKey: "musicTerms") == MusicEngine.termsVersion
    @Published private(set) var program: String?
    @Published private(set) var modelsReady = false
    @Published private(set) var host: URL?          // 服务在运行时的地址
    @Published private(set) var installing = false
    @Published private(set) var starting = false
    @Published private(set) var step = ""
    @Published private(set) var progress: Double?
    @Published var error: String?

    var ready: Bool { accepted && program != nil && modelsReady }
    /// The service was started by Orkyn, so Orkyn may stop it.
    private(set) var owned: Bool {
        get { UserDefaults.standard.bool(forKey: "musicServiceOwned") }
        set { UserDefaults.standard.set(newValue, forKey: "musicServiceOwned") }
    }
    private var installTask: Task<Void, Never>?
    private var idleTask: Task<Void, Never>?

    func accept() {
        UserDefaults.standard.set(Self.termsVersion, forKey: "musicTerms")
        accepted = true
    }

    // MARK: 检测

    nonisolated static var ownProgram: URL { AppPaths.engines.appendingPathComponent("acemusic/acemusic") }

    nonisolated static func findProgram(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> String? {
        [ownProgram.path, home.appendingPathComponent(".local/bin/acemusic").path, "/opt/homebrew/bin/acemusic", "/usr/local/bin/acemusic",
         "/Applications/ACE Music.app/Contents/MacOS/acemusic"].first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    nonisolated static func modelsFolder(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        let settings = home.appendingPathComponent(".config/acemusic/settings.json")
        if let data = try? Data(contentsOf: settings), let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let path = json["models"] as? String, !path.isEmpty { return URL(fileURLWithPath: path, isDirectory: true) }
        return home.appendingPathComponent(".local/share/acemusic/models", isDirectory: true)
    }

    /// 语言模型、DiT、解码器都在才算下好
    nonisolated static func hasModels(_ folder: URL) -> Bool {
        let fm = FileManager.default
        func weights(_ name: String) -> Bool {
            let files = (try? fm.contentsOfDirectory(atPath: folder.appendingPathComponent(name).path)) ?? []
            return files.contains { $0.hasSuffix(".safetensors") } && !files.contains { $0.hasSuffix(".part") }
        }
        let language = ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0 == "lm" || $0.hasPrefix("lm-") }
        return weights("dit") && weights("decoder") && language.contains(where: weights)
    }

    func scan() {
        program = Self.findProgram()
        modelsReady = Self.hasModels(Self.modelsFolder())
    }

    /// Looks for a running service without starting one.
    func refresh() async {
        scan()
        guard let program, !starting else { return }
        let result = await Self.run(program, ["ps", "--json"])
        let state = Self.status(result.out)
        host = state.host
        if state.host == nil { owned = false }
    }

    nonisolated static func status(_ json: String) -> (host: URL?, ready: Bool) {
        guard let obj = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any], obj["running"] as? Bool == true,
              let url = (obj["host"] as? String).flatMap(URL.init(string:)), isLocal(url) else { return (nil, false) }
        return (url, obj["readiness"] as? String == "ready")
    }

    /// Lyrics and prompts only ever go to this Mac.
    nonisolated static func isLocal(_ url: URL) -> Bool { ["127.0.0.1", "localhost", "::1", "[::1]"].contains(url.host ?? "") }

    // MARK: 安装

    func install() {
        guard accepted, !installing else { return }
        installing = true; error = nil; progress = nil
        installTask = Task {
            defer { installing = false; progress = nil; step = ""; scan() }
            do {
                scan()
                if program == nil {
                    step = String(localized: "下载 ACE Music 程序…")
                    try await Self.installProgram()
                    scan()
                }
                guard let program else { throw Failure(String(localized: "没有找到 ACE Music 程序")) }
                step = String(localized: "准备运行环境（第一次要几分钟）…")
                try await Self.check(program, ["setup", "--quiet"])
                if !modelsReady {
                    step = String(localized: "下载音乐模型（约 11 GB，可以中断后继续）…")
                    let plan = await Self.run(program, ["download", "--dry-run", "--json"])
                    let sizes = try? JSONSerialization.jsonObject(with: Data(plan.out.utf8)) as? [String: Any]
                    let total = (sizes?["bytes"] as? NSNumber)?.doubleValue ?? 0
                    let missing = (sizes?["remaining_bytes"] as? NSNumber)?.doubleValue ?? total
                    let folder = Self.modelsFolder()
                    let before = Double(await Task.detached { StorageUsage.size(folder) }.value)
                    let meter = Task {
                        while !Task.isCancelled, total > 0 {
                            let now = Double(await Task.detached { StorageUsage.size(folder) }.value)
                            progress = min(1, max(0, (total - missing + now - before) / total))
                            try? await Task.sleep(for: .seconds(2))
                        }
                    }
                    defer { meter.cancel() }
                    try await Self.check(program, ["download", "--quiet"])
                }
            } catch is CancellationError {
            } catch { self.error = error.localizedDescription }
        }
    }

    func cancelInstall() { installTask?.cancel() }

    /// 只从官方发布页下载, SHA-256 对上才安装; 只取出压缩包里名为 acemusic 的那一个文件
    static func installProgram() async throws {
        guard Recommender.appleSilicon else { throw Failure(String(localized: "音乐模型需要 Apple 芯片的 Mac。")) }
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("orkyn-music-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        func get(_ link: String) async throws -> Data {
            let (data, response) = try await URLSession.shared.data(from: URL(string: link)!)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw Failure(String(localized: "下载失败，请检查网络后重试。")) }
            return data
        }
        let data = try await get(release)
        let sums = String(decoding: try await get(release + ".sha256"), as: UTF8.self)
        guard verify(data, checksum: sums) else { throw Failure(String(localized: "下载的文件校验不通过，没有安装。")) }
        let archive = dir.appendingPathComponent("acemusic.tar.gz")
        try data.write(to: archive)
        let folder = ownProgram.deletingLastPathComponent()
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try await check("/usr/bin/tar", ["-xzf", archive.path, "-C", dir.path, "acemusic"])
        let binary = dir.appendingPathComponent("acemusic")
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        try await check(binary.path, ["--version"])
        if fm.fileExists(atPath: ownProgram.path) { try fm.removeItem(at: ownProgram) }
        try fm.moveItem(at: binary, to: ownProgram)
    }

    nonisolated static func verify(_ data: Data, checksum: String) -> Bool {
        guard let expected = checksum.split(whereSeparator: \.isWhitespace).first, expected.count == 64 else { return false }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() == expected.lowercased()
    }

    // MARK: 服务

    /// 确保服务在运行, 返回地址
    func start() async throws -> URL {
        idleTask?.cancel()
        await refresh()
        guard ready, let program else { throw Failure(String(localized: "音乐模型还没有准备好")) }
        if let host, await Self.isReady(host) { return host }
        starting = true
        defer { starting = false }
        let fresh = host == nil
        if fresh { await MemoryBroker.shared.makeRoom(Self.needGB, for: .music) }
        let result = await Self.run(program, ["service", "start", "--json", "--quiet"])
        try Task.checkCancellation()
        guard result.code == 0, let url = Self.status(result.out).host else {
            throw Failure(result.err.isEmpty ? String(localized: "音乐服务没有启动") : String(result.err.suffix(400)))
        }
        if fresh { owned = true }
        host = url
        return url
    }

    private static func isReady(_ host: URL) async -> Bool {
        var req = URLRequest(url: host.appendingPathComponent("api/info")); req.timeoutInterval = 3
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return json["readiness"] as? String == "ready"
    }

    /// 关掉由 Orkyn 启动的服务, 释放内存。用户自己开着的 ACE Music 不动。
    func stop() async {
        idleTask?.cancel()
        guard owned, let program else { return }
        _ = await Self.run(program, ["service", "stop", "--quiet"])
        await refresh()
    }

    func stopWhenIdle() {
        idleTask?.cancel()
        idleTask = Task {
            try? await Task.sleep(for: .seconds(900))
            guard !Task.isCancelled, !MusicStore.shared.running else { return }
            idleTask = nil
            await stop()
        }
    }

    /// App 退出时: 不等结果
    func stopOwned() {
        guard owned, let program else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: program)
        p.arguments = ["service", "stop", "--quiet"]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        try? p.run()
        owned = false
    }

    // MARK: 命令

    struct Failure: LocalizedError {
        let text: String
        init(_ text: String) { self.text = text }
        var errorDescription: String? { text }
    }

    struct Output { var code: Int32; var out: String; var err: String }

    private static func check(_ exe: String, _ args: [String]) async throws {
        let r = await run(exe, args)
        try Task.checkCancellation()
        guard r.code == 0 else { throw Failure(String((r.err.isEmpty ? r.out : r.err).suffix(400))) }
    }

    /// Cancelling the task ends the process.
    nonisolated static func run(_ exe: String, _ args: [String]) async -> Output {
        let p = Process(), out = Pipe(), err = Pipe()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        p.standardInput = FileHandle.nullDevice; p.standardOutput = out; p.standardError = err
        do { try p.run() } catch { return Output(code: -1, out: "", err: error.localizedDescription) }
        return await withTaskCancellationHandler {
            async let o = Task.detached { out.fileHandleForReading.readDataToEndOfFile() }.value
            async let e = Task.detached { err.fileHandleForReading.readDataToEndOfFile() }.value
            let texts = (String(decoding: await o, as: UTF8.self), String(decoding: await e, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
            await Task.detached { p.waitUntilExit() }.value
            return Output(code: p.terminationStatus, out: texts.0, err: texts.1)
        } onCancel: { if p.isRunning { p.terminate() } }
    }
}

// MARK: - 作品和生成

struct MusicItem: Codable, Identifiable, Equatable {
    var id = UUID()
    var title: String
    var prompt: String
    var lyrics: String
    var path: String
    var seconds: Double
    var seed: Int
    var bpm: Int?
    var key: String?
    var elapsed: Double
    var created = Date()
}

enum MusicFormat: String, CaseIterable, Identifiable {
    case flac = "FLAC", mp3 = "MP3", wav = "WAV"
    var id: String { rawValue }
    var ext: String { rawValue.lowercased() }
}

/// What one poll of the service's event feed says.
struct MusicFeed: Equatable {
    var status = ""
    var count = 0
    var stage: String?
    var tokens = 0
    var audioSeconds = 0.0
    var bpm: Int?
    var key: String?
    var error: String?

    static func parse(_ data: Data) -> MusicFeed? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let status = json["status"] as? String else { return nil }
        var feed = MusicFeed(status: status)
        let events = json["events"] as? [[String: Any]] ?? []
        feed.count = events.count
        for e in events {
            switch e["event"] as? String {
            case "metadata":
                let m = e["metadata"] as? [String: Any]
                feed.bpm = (m?["bpm"] as? NSNumber)?.intValue
                feed.key = m?["keyscale"] as? String
            case "audio": feed.audioSeconds = max(feed.audioSeconds, ((e["end"] as? NSNumber)?.doubleValue ?? 0) / 48_000)
            case "lm_progress":
                feed.stage = e["stage"] as? String
                if feed.stage == "music" { feed.tokens = (e["tokens"] as? NSNumber)?.intValue ?? feed.tokens }
            case "error": feed.error = e["message"] as? String
            default: break
            }
        }
        return feed
    }

    /// The language model writes 25 tokens per second of music; rendering follows it.
    static func fraction(tokens: Int, audio: Double, target: Double) -> Double {
        guard target > 0 else { return 0 }
        return min(1, 0.5 * min(1, Double(tokens) / (target * 25)) + 0.5 * min(1, audio / target))
    }
}

@MainActor
final class MusicStore: ObservableObject {
    static let shared = MusicStore()

    @Published var items: [MusicItem] = []
    @Published var selected: UUID?
    @Published var prompt = UserDefaults.standard.string(forKey: "musicPrompt") ?? "" { didSet { UserDefaults.standard.set(prompt, forKey: "musicPrompt") } }
    @Published var lyrics = UserDefaults.standard.string(forKey: "musicLyrics") ?? "" { didSet { UserDefaults.standard.set(lyrics, forKey: "musicLyrics") } }
    @Published var instrumental = false
    @Published var seconds = 120.0
    @Published var format = MusicFormat.flac
    @Published var randomSeed = true
    @Published var seed = 42
    @Published private(set) var running = false
    @Published private(set) var stage = ""
    @Published private(set) var fraction: Double?
    @Published private(set) var startedAt: Date?
    @Published var error: String?
    @Published private(set) var improving = false
    @Published private(set) var writing = false
    private var job: Task<Void, Never>?
    private let file: URL

    init(file: URL = AppPaths.dataFile("music.json")) {
        self.file = file
        items = (SafeJSON.load([MusicItem].self, from: file) ?? []).filter { FileManager.default.fileExists(atPath: $0.path) }
        selected = items.first?.id
    }

    var current: MusicItem? { items.first { $0.id == selected } }
    private func save() { SafeJSON.save(items, to: file) }

    static func title(_ prompt: String) -> String {
        let first = prompt.split(whereSeparator: { ",，。.;；\n".contains($0) }).first.map(String.init) ?? prompt
        let clean = first.trimmingCharacters(in: .whitespaces).components(separatedBy: CharacterSet(charactersIn: "/\\:?*\"<>|")).joined(separator: " ")
        return clean.isEmpty ? String(localized: "新歌曲") : String(clean.prefix(32))
    }

    func generate() {
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !running, !text.isEmpty else { return }
        launch(text, lyrics: instrumental ? "" : lyrics.trimmingCharacters(in: .whitespacesAndNewlines), seconds: seconds)
    }

    /// For agents. Leaves the user's own draft on the page alone.
    func make(_ text: String, lyrics: String, seconds: Double) async throws -> MusicItem {
        guard MusicEngine.shared.ready else { throw MusicEngine.Failure("Music is not set up. Ask the user to open the Music page in Orkyn, accept the ACE Music terms and install the model.") }
        guard !running else { throw MusicEngine.Failure("Another song is being generated. Try again later.") }
        launch(text, lyrics: lyrics, seconds: min(600, max(10, seconds)))
        let known = Set(items.map(\.id)), job = job
        await withTaskCancellationHandler { await job?.value } onCancel: { job?.cancel() }
        try Task.checkCancellation()
        guard let item = items.first, !known.contains(item.id) else { throw MusicEngine.Failure(error ?? "The song was stopped.") }
        return item
    }

    private func launch(_ text: String, lyrics words: String, seconds: Double) {
        let target = seconds.rounded(), chosen = randomSeed ? Int.random(in: 1...999_999_999) : seed, format = format
        let began = Date()
        Notifier.requestPermission()
        running = true; error = nil; fraction = nil; startedAt = began
        job = Task {
            defer { running = false; stage = ""; fraction = nil; startedAt = nil; job = nil; MusicEngine.shared.stopWhenIdle() }
            do {
                stage = String(localized: "启动音乐模型（第一次约一分钟）…")
                let host = try await MusicEngine.shared.start()
                let item = try await MemoryBroker.shared.using(.music) {
                    try await produce(host, prompt: text, lyrics: words, target: target, seed: chosen, format: format, began: began)
                }
                items.insert(item, at: 0)
                selected = item.id
                save()
                if !NSApp.isActive { Notifier.send(title: String(localized: "歌曲写好了"), body: item.title) }
            } catch is CancellationError {
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }

    func cancel() { stage = String(localized: "正在停止…"); job?.cancel() }

    private func produce(_ host: URL, prompt: String, lyrics: String, target: Double, seed: Int, format: MusicFormat, began: Date) async throws -> MusicItem {
        stage = String(localized: "提交任务…")
        let made = try await Self.post(host, "api/sessions", ["caption": prompt, "lyrics": lyrics, "duration": target, "seed": seed])
        guard let id = made["id"] as? String, id.allSatisfy({ $0.isHexDigit || $0 == "-" }) else { throw MusicEngine.Failure(String(localized: "音乐服务没有接受这个任务")) }
        var total = MusicFeed(), misses = 0
        do {
            while true {
                try Task.checkCancellation()
                var c = URLComponents(url: host.appendingPathComponent("api/sessions/\(id)/events"), resolvingAgainstBaseURL: false)!
                c.queryItems = [URLQueryItem(name: "since", value: String(total.count))]
                guard let (data, _) = try? await URLSession.shared.data(from: c.url!), let feed = MusicFeed.parse(data) else {
                    misses += 1
                    if misses > 15 { throw MusicEngine.Failure(String(localized: "音乐服务没有响应")) }
                    try await Task.sleep(for: .seconds(1))
                    continue
                }
                misses = 0
                total.count += feed.count
                total.tokens = max(total.tokens, feed.tokens)
                total.audioSeconds = max(total.audioSeconds, feed.audioSeconds)
                total.bpm = feed.bpm ?? total.bpm; total.key = feed.key ?? total.key; total.error = feed.error ?? total.error
                fraction = MusicFeed.fraction(tokens: total.tokens, audio: total.audioSeconds, target: target)
                switch feed.status {
                case "queued", "created": stage = String(localized: "前面还有别的歌在生成，排队中…")
                case "running": stage = total.audioSeconds > 0 ? String(localized: "已唱出 \(Int(total.audioSeconds)) 秒") : total.tokens > 0 ? String(localized: "正在写旋律…") : String(localized: "正在构思…")
                case "complete":
                    stage = String(localized: "保存歌曲…")
                    return try await download(host, id, prompt: prompt, lyrics: lyrics, seed: seed, format: format, feed: total, began: began)
                case "failed": throw MusicEngine.Failure(total.error ?? String(localized: "生成失败"))
                case "stopped", "paused": throw MusicEngine.Failure(String(localized: "这首歌在 ACE Music 里被停下了"))
                default: break
                }
                if feed.count < 256 { try await Task.sleep(for: .milliseconds(700)) }
            }
        } catch {
            // Runs outside this task, which may already be cancelled.
            await Task.detached { _ = try? await Self.post(host, "api/sessions/\(id)/stop", [:]) }.value
            throw error
        }
    }

    private func download(_ host: URL, _ id: String, prompt: String, lyrics: String, seed: Int, format: MusicFormat, feed: MusicFeed, began: Date) async throws -> MusicItem {
        let (temp, response) = try await URLSession.shared.download(from: host.appendingPathComponent("api/sessions/\(id)/\(format.ext)"))
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw MusicEngine.Failure(String(localized: "没有取到生成的歌曲")) }
        let title = Self.title(prompt)
        let dest = AppPaths.unique("\(title).\(format.ext)", in: AppPaths.music)
        try FileManager.default.moveItem(at: temp, to: dest)
        // Our own copy of the program has no other library window, so do not keep every song twice.
        if MusicEngine.shared.program == MusicEngine.ownProgram.path {
            _ = try? await Self.post(host, "api/library", ["action": "delete_song", "id": id])
        }
        return MusicItem(title: title, prompt: prompt, lyrics: lyrics, path: dest.path, seconds: feed.audioSeconds, seed: seed, bpm: feed.bpm, key: feed.key,
                         elapsed: Date().timeIntervalSince(began))
    }

    nonisolated private static func post(_ host: URL, _ path: String, _ body: [String: Any]) async throws -> [String: Any] {
        var req = URLRequest(url: host.appendingPathComponent(path))
        req.httpMethod = "POST"; req.timeoutInterval = 30
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: req)
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard (200..<300).contains((response as? HTTPURLResponse)?.statusCode ?? 0) else {
            throw MusicEngine.Failure(json?["error"] as? String ?? String(localized: "音乐服务没有接受这个任务"))
        }
        return json ?? [:]
    }

    func delete(_ item: MusicItem) {
        try? FileManager.default.trashItem(at: URL(fileURLWithPath: item.path), resultingItemURL: nil)
        items.removeAll { $0.id == item.id }
        if selected == item.id { selected = items.first?.id }
        save()
    }

    // MARK: 用对话模型帮忙

    private static let originality = """
        Never name or imitate a real artist, band or song. If the user names one, describe the general style in neutral words instead.
        """

    func improvePrompt() {
        let idea = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !idea.isEmpty, !improving else { return }
        improving = true
        Task {
            defer { improving = false }
            let system = """
            You write style descriptions for a text-to-music model. Turn the user's idea into ONE English paragraph of 30-70 words: \
            genre, main instruments, mood, \(instrumental ? "no vocals" : "voice (gender, tone)"), arrangement and tempo in BPM. \(Self.originality) Output only the description.
            """
            do { prompt = try await PromptAssist.run(.music, system: system, text: idea); error = nil }
            catch { self.error = String(localized: "优化提示词失败：\(error.localizedDescription)") }
        }
    }

    func writeLyrics() {
        let idea = [prompt, lyrics].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: "\n\n")
        guard !idea.isEmpty, !writing else { return }
        writing = true
        Task {
            defer { writing = false }
            let system = """
            Write original song lyrics for the style and notes the user gives. Use \(Lang.aiLanguage) unless the user asks for another language. \
            Put section tags such as [Verse], [Chorus] and [Bridge] on their own lines. The song lasts about \(Int(seconds)) seconds, \
            so write about \(max(4, Int(seconds / 7))) sung lines. Do not quote existing lyrics. \(Self.originality) Output only the lyrics.
            """
            do { lyrics = try await PromptAssist.run(.music, system: system, text: idea); error = nil }
            catch { self.error = String(localized: "写歌词失败：\(error.localizedDescription)") }
        }
    }
}
