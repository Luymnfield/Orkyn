import AVFoundation
import CryptoKit
import SwiftUI
import XCTest
@testable import ToolulaAI
import ToolulaCore

final class ToolPagesTests: XCTestCase {
    private func folder() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("orkyn-tools-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    // MARK: Cloud images

    func testCloudImageModelsComeFromServicesWithTheEndpoint() {
        let openai = Provider(name: "OpenAI", baseURL: "https://api.openai.com/v1", models: ["gpt-image-2", "gpt-5.5", "dall-e-3"])
        let router = Provider(name: "OpenRouter", baseURL: "https://openrouter.ai/api/v1", models: ["black-forest-labs/flux-2"])
        let claude = Provider(name: "Anthropic", baseURL: "https://api.anthropic.com/v1", models: ["x-image"], kind: "anthropic")
        XCTAssertEqual(CloudImages.models([openai, router, claude]).compactMap(\.remoteName), ["gpt-image-2", "dall-e-3"])
        XCTAssertFalse(CloudImages.isImageModel("text-embedding-3-large"))
        XCTAssertFalse(CloudImages.isImageModel("qwen-image-edit"))
    }

    func testCloudImageRequestFitsEachService() {
        let gpt = CloudImages.body(model: "gpt-image-2", host: "api.openai.com", prompt: "cat", aspect: .wide, quality: .high)
        XCTAssertEqual(gpt["size"] as? String, "1536x1024")
        XCTAssertEqual(gpt["quality"] as? String, "high")
        XCTAssertNil(gpt["response_format"])
        let together = CloudImages.body(model: "FLUX.2", host: "api.together.xyz", prompt: "cat", aspect: .square, quality: .standard)
        XCTAssertEqual(together["width"] as? Int, 1024)
        XCTAssertNil(together["size"])
        XCTAssertNotNil(CloudImages.body(model: "flux", host: "api.siliconflow.cn", prompt: "cat", aspect: .square, quality: .standard)["image_size"])
    }

    func testCloudPictureTakesDataOrSecureLinksOnly() {
        XCTAssertEqual(CloudImages.picture(Data(#"{"data":[{"b64_json":"aGk="}]}"#.utf8)), .data(Data("hi".utf8)))
        XCTAssertEqual(CloudImages.picture(Data(#"{"images":[{"url":"https://a.example/x.png"}]}"#.utf8)), .url(URL(string: "https://a.example/x.png")!))
        XCTAssertNil(CloudImages.picture(Data(#"{"data":[{"url":"file:///etc/passwd"}]}"#.utf8)))
        XCTAssertNil(CloudImages.picture(Data("{}".utf8)))
    }

    @MainActor func testMissingToolModelFallsBackToChatModel() {
        let old = UserDefaults.standard.dictionary(forKey: "toolModels")
        defer { UserDefaults.standard.set(old, forKey: "toolModels") }
        let tools = ToolModels()
        tools.set("cloud:\(UUID().uuidString)/gone", for: .music)
        XCTAssertEqual(tools.id(.music), ModelManager.shared.chatModel)
    }

    func testTaskWithoutInstructionsDoesNotRun() {
        var task = AutomationTask(model: "m")
        task.prompt = " \n"
        XCTAssertTrue(task.missingPrompt)
        task.prompt = "Sort the photos"
        XCTAssertFalse(task.missingPrompt)
    }

    // MARK: Music

    func testMusicOnlyTalksToThisMac() {
        XCTAssertEqual(MusicEngine.status(#"{"running":true,"host":"http://127.0.0.1:23765","readiness":"ready"}"#).host?.port, 23765)
        XCTAssertNil(MusicEngine.status(#"{"running":true,"host":"http://192.168.1.9:23765","readiness":"ready"}"#).host)
        XCTAssertNil(MusicEngine.status(#"{"running":true,"host":"http://127.0.0.1.evil.example:80"}"#).host)
        XCTAssertNil(MusicEngine.status(#"{"running":false,"host":"http://127.0.0.1:23765"}"#).host)
        XCTAssertNil(MusicEngine.status("not json").host)
    }

    func testMusicDownloadMustMatchItsChecksum() {
        let data = Data("program".utf8)
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        XCTAssertTrue(MusicEngine.verify(data, checksum: hash + "  acemusic-darwin-arm64.tar.gz\n"))
        XCTAssertFalse(MusicEngine.verify(Data("changed".utf8), checksum: hash))
        XCTAssertFalse(MusicEngine.verify(data, checksum: ""))
        XCTAssertFalse(MusicEngine.verify(data, checksum: "Not Found"))
    }

    func testMusicModelsMustAllBePresent() throws {
        let dir = try folder(), fm = FileManager.default
        for name in ["lm-mlx-4bit", "dit", "decoder"] {
            XCTAssertFalse(MusicEngine.hasModels(dir))
            try fm.createDirectory(at: dir.appendingPathComponent(name), withIntermediateDirectories: true)
            try Data([1]).write(to: dir.appendingPathComponent(name + "/weights.safetensors"))
        }
        XCTAssertTrue(MusicEngine.hasModels(dir))
        try Data([1]).write(to: dir.appendingPathComponent("dit/weights-2.safetensors.part"))
        XCTAssertFalse(MusicEngine.hasModels(dir))
    }

    func testMusicModelsFolderFollowsItsSettings() throws {
        let home = try folder()
        XCTAssertEqual(MusicEngine.modelsFolder(home: home).path, home.path + "/.local/share/acemusic/models")
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".config/acemusic"), withIntermediateDirectories: true)
        try Data(#"{"models":"/Volumes/Big/models"}"#.utf8).write(to: home.appendingPathComponent(".config/acemusic/settings.json"))
        XCTAssertEqual(MusicEngine.modelsFolder(home: home).path, "/Volumes/Big/models")
    }

    func testMusicFeed() throws {
        let json = #"""
        {"status":"running","events":[
          {"event":"metadata","metadata":{"bpm":96,"keyscale":"G major"}},
          {"event":"lm_progress","stage":"plan","tokens":900},
          {"event":"lm_progress","stage":"music","tokens":250},
          {"event":"audio","start":0,"end":480000}]}
        """#
        let feed = try XCTUnwrap(MusicFeed.parse(Data(json.utf8)))
        XCTAssertEqual(feed.count, 4)
        XCTAssertEqual(feed.bpm, 96)
        XCTAssertEqual(feed.key, "G major")
        XCTAssertEqual(feed.tokens, 250)
        XCTAssertEqual(feed.audioSeconds, 10)
        XCTAssertEqual(MusicFeed.fraction(tokens: 250, audio: 10, target: 20), 0.5)
        XCTAssertEqual(MusicFeed.fraction(tokens: 9999, audio: 99, target: 20), 1)
        XCTAssertNil(MusicFeed.parse(Data("{}".utf8)))
        XCTAssertEqual(MusicFeed.parse(Data(#"{"status":"failed","events":[{"event":"error","message":"no memory"}]}"#.utf8))?.error, "no memory")
    }

    @MainActor func testMusicFileNamesAreSafe() {
        XCTAssertEqual(MusicStore.title("warm folk/pop, soft voice"), "warm folk pop")
        XCTAssertFalse(MusicStore.title("../../x").contains("/"))
        XCTAssertFalse(MusicStore.title("，").isEmpty)
    }

    func testWaveformPeaks() throws {
        let url = try folder().appendingPathComponent("tone.wav")
        try Self.tone(url, seconds: 2)
        let peaks = MusicPlayer.peaks(url, count: 20)
        XCTAssertEqual(peaks.count, 20)
        XCTAssertEqual(try XCTUnwrap(peaks.max()), 1, accuracy: 0.001)
        XCTAssertLessThan(peaks[0], peaks[10])
        XCTAssertEqual(MusicPlayer.time(125.4), "2:05")
    }

    static func tone(_ url: URL, seconds: Double) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let n = AVAudioFrameCount(seconds * 48_000), buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: n)!
        buffer.frameLength = n
        for i in 0..<Int(n) {
            let t = Double(i) / Double(n)
            let v = Float(sin(Double(i) * 0.05) * sin(t * .pi) * (0.55 + 0.45 * sin(t * 60)))
            buffer.floatChannelData![0][i] = v; buffer.floatChannelData![1][i] = v
        }
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
    }

    /// One real song through the app's own code: ORKYN_MUSIC_TEST=1 with an isolated TOOLULA_TEST_HOME.
    @MainActor func testRealSong() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["ORKYN_MUSIC_TEST"] != nil, let home = env["TOOLULA_TEST_HOME"], !home.isEmpty else { return }
        _ = NSApplication.shared
        let engine = MusicEngine.shared, store = MusicStore.shared
        engine.accept()
        await engine.refresh()
        XCTAssertTrue(engine.ready)
        let alreadyRunning = engine.host != nil
        store.prompt = "calm lo-fi piano, brushed drums, instrumental, 80 BPM"
        store.instrumental = true; store.seconds = 20; store.format = .mp3; store.randomSeed = false; store.seed = 7
        store.generate()
        var stages: [String] = []
        while store.running {
            if stages.last != store.stage { stages.append(store.stage) }
            try await Task.sleep(for: .milliseconds(200))
        }
        print("STAGES", stages)
        XCTAssertNil(store.error)
        let song = try XCTUnwrap(store.current)
        XCTAssertTrue(song.path.hasPrefix(home))
        XCTAssertGreaterThan(song.seconds, 10)
        print("SONG", song)
        // Stopping a second song leaves nothing behind.
        store.generate()
        while store.fraction == nil, store.running { try await Task.sleep(for: .milliseconds(200)) }
        store.cancel()
        while store.running { try await Task.sleep(for: .milliseconds(200)) }
        XCTAssertNil(store.error)
        XCTAssertEqual(store.items.count, 1)
        if !alreadyRunning {
            await engine.stop()
            XCTAssertNil(engine.host)
        }
    }

    /// Official download, checksum and unpacking: ORKYN_MUSIC_INSTALL_TEST=1 with an isolated TOOLULA_TEST_HOME.
    @MainActor func testOfficialProgramInstall() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["ORKYN_MUSIC_INSTALL_TEST"] != nil, let home = env["TOOLULA_TEST_HOME"], !home.isEmpty else { return }
        try await MusicEngine.installProgram()
        XCTAssertTrue(MusicEngine.ownProgram.path.hasPrefix(home))
        XCTAssertEqual(MusicEngine.findProgram(), MusicEngine.ownProgram.path)
        let version = await MusicEngine.run(MusicEngine.ownProgram.path, ["--version"])
        XCTAssertEqual(version.code, 0)
        print("VERSION", version.out)
    }

    // MARK: Pictures of every tool page

    @MainActor func testAgentSettingsPreviews() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let dir = env["ORKYN_PREVIEW_DIR"], !(env["TOOLULA_TEST_HOME"] ?? "").isEmpty else { return }
        _ = NSApplication.shared
        let tree = WorktreeRecord(projectId: "p", name: "demo", path: "/tmp")
        let views: [(String, AnyView)] = [
            ("general", AnyView(GeneralSettings().environmentObject(AutomationStore()))),
            ("computer", AnyView(PreferenceList { SettingsPanel { ComputerControlPanel(inSettings: true) } })),
            ("canvas", AnyView(ConversationLauncherFallback(worktree: tree, leafId: UUID(), workbench: WorkbenchState.shared).environmentObject(ChatStore()))),
        ]
        for (name, view) in views {
            let host = NSHostingView(rootView: view.frame(width: 760, height: 620).background(PelorusTheme.canvas).environment(\.locale, Locale(identifier: "zh-Hans")))
            let window = NSWindow(contentRect: CGRect(x: -5200, y: -5200, width: 760, height: 620), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            try await Task.sleep(for: .milliseconds(700))
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: dir).appendingPathComponent("agent-\(name).png"))
            window.close()
        }
    }

    @MainActor func testToolPagePreviews() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let dir = env["ORKYN_PREVIEW_DIR"], let home = env["TOOLULA_TEST_HOME"], !home.isEmpty else { return }
        _ = NSApplication.shared
        let only = env["ORKYN_PREVIEW_PAGES"]?.split(separator: ",").map(String.init)
        let app = AppState(), store = Store(), chat = ChatStore(), auto = AutomationStore()
        WorkbenchState.shared.showSidebar = true
        let tone = AppPaths.music.appendingPathComponent("tone.wav")
        try Self.tone(tone, seconds: 8)
        let song = MusicItem(title: "温暖的独立民谣", prompt: "温暖的独立民谣，指弹吉他", lyrics: "[Verse]\n清晨的风吹过窗台\n你把昨天轻轻放开\n\n[Chorus]\n我们慢慢走\n走到灯火都温柔",
                             path: tone.path, seconds: 143, seed: 212, bpm: 96, key: "G major", elapsed: 61)
        for dark in [false, true] {
            for page in ["home", "photo", "image", "video", "automation", "skills", "memory", "models", "models-cloud", "automation-task", "music", "music-setup"] where only?.contains(page) != false {
                let section = AppSection.allCases.first { "\($0)" == page.split(separator: "-")[0] }!
                app.section = section
                UserDefaults.standard.set(page == "models-cloud" ? 2 : 0, forKey: "modelsTab")
                if page == "automation-task", auto.tasks.isEmpty {
                    var task = AutomationTask(model: ModelManager.shared.chatModel)
                    task.enabled = false
                    auto.tasks = [task]
                    auto.selected = task.id
                }
                MusicEngine.shared.accepted = page == "music"
                MusicStore.shared.items = page == "music" ? [song] : []
                MusicStore.shared.selected = song.id
                let size = CGSize(width: dark ? 1440 : 1100, height: dark ? 820 : 700)
                let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                defer { window.close() }
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                let host = NSHostingView(rootView: RootView().environmentObject(store).environmentObject(chat).environmentObject(app).environmentObject(auto)
                    .environment(\.colorScheme, dark ? .dark : .light).environment(\.locale, Locale(identifier: "zh-Hans")))
                window.contentView = host
                window.setContentSize(size)
                window.setFrameOrigin(NSPoint(x: -5200, y: -5200))
                window.orderBack(nil)
                try await Task.sleep(for: .milliseconds(900))
                host.layoutSubtreeIfNeeded()
                let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: rep)
                try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                    .write(to: URL(fileURLWithPath: dir).appendingPathComponent(page + (dark ? "-dark.png" : "-light.png")))
            }
        }
    }
}
