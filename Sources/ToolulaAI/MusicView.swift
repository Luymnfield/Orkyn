import AVFoundation
import SwiftUI

struct MusicView: View {
    @ObservedObject var store = MusicStore.shared
    @ObservedObject var engine = MusicEngine.shared

    static let styles = ["民谣", "流行", "电子", "爵士", "古典", "Lo-fi", "摇滚", "国风"]
    static let examples = ["温暖的独立民谣，指弹吉他，轻柔女声，96 BPM", "雨夜咖啡馆的 Lo-fi，柔和钢琴和鼓刷，纯音乐", "明亮的城市流行，合成器贝斯，男女对唱，112 BPM"]

    var body: some View {
        StudioWorkspace(hasHistory: !store.items.isEmpty, historyWidth: 190) {
            history
        } preview: {
            VStack(spacing: 0) {
                StudioCanvas { canvas }
                FineRule()
                MusicCredit()
            }
        } settings: {
            settings
        }
        .task { await engine.refresh() }
    }

    // MARK: 左边: 写过的歌

    private var history: some View {
        VStack(spacing: 0) {
            HStack {
                Text("\(store.items.count) 首").font(.caption).foregroundStyle(PelorusTheme.subtle)
                Spacer()
                Button { NSWorkspace.shared.open(AppPaths.music) } label: { Image(systemName: "folder") }
                    .buttonStyle(.borderless).help(Text("在访达中打开音乐文件夹")).accessibilityLabel(Text("在访达中打开音乐文件夹"))
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(store.items) { item in
                        ToolListRow(title: item.title, detail: MusicPlayer.time(item.seconds), active: store.selected == item.id) {
                            MusicCover(seed: item.seed).frame(width: 26, height: 26).clipShape(RoundedRectangle(cornerRadius: 6))
                        } action: { store.selected = item.id }
                        .contextMenu {
                            Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)]) }
                            Button("用这个描述和歌词") { reuse(item) }
                            Divider()
                            Button("删除歌曲", role: .destructive) { store.delete(item) }
                        }
                    }
                }
                .padding(.horizontal, 8).padding(.bottom, 12)
            }
        }
        .background(PelorusTheme.sidebar)
    }

    private func reuse(_ item: MusicItem) {
        store.prompt = item.prompt
        store.lyrics = item.lyrics
        store.instrumental = item.lyrics.isEmpty
    }

    // MARK: 中间

    @ViewBuilder private var canvas: some View {
        if store.running {
            CanvasProgress(value: store.fraction, stage: store.stage,
                           detail: store.startedAt.map { Text(timerInterval: $0...Date.distantFuture, countsDown: false) }) { store.cancel() }
        } else if !engine.ready {
            ScrollView { MusicSetupCard().padding(24).frame(maxWidth: .infinity) }
        } else if let item = store.current {
            MusicPlayerCard(item: item) { reuse(item) }.id(item.id)
        } else {
            CanvasEmpty(icon: "music.note", title: "写下想要的音乐", subtitle: "描述风格、乐器、情绪和人声，也可以加上歌词。歌曲在这台 Mac 上生成。") {
                VStack(spacing: 8) {
                    ForEach(Self.examples, id: \.self) { example in
                        ExampleChip(text: Text(example.locKey)) { store.prompt = example.loc }
                    }
                }
            }
        }
    }

    // MARK: 右边

    private var settings: some View {
        SettingsColumn {
            StepCard(number: 1, title: "想要什么音乐", icon: "text.quote") { EmptyView() } content: {
                PromptEditor(text: $store.prompt, height: 96)
                FlowLayout(spacing: 6) {
                    ForEach(Self.styles, id: \.self) { style in
                        Button(style.locKey) { store.prompt += (store.prompt.isEmpty ? "" : ", ") + style.loc }.buttonStyle(.studioSoft).controlSize(.small)
                    }
                }
                AssistRow(tool: .music, busy: store.improving, disabled: store.prompt.isEmpty || store.running,
                          help: "让对话模型把你的想法扩写成详细的音乐描述") { store.improvePrompt() }
            }
            StepCard(number: 2, title: "歌词", icon: "text.alignleft") { EmptyView() } content: {
                SoftTabs(items: [(false, "有歌词"), (true, "纯音乐")], selection: $store.instrumental)
                if !store.instrumental {
                    PromptEditor(text: $store.lyrics, height: 150)
                    HStack {
                        Text("用 [Verse]、[Chorus] 分段").font(.caption).foregroundStyle(PelorusTheme.subtle)
                        Spacer(minLength: 4)
                        Button { store.writeLyrics() } label: {
                            HStack(spacing: 5) {
                                if store.writing { ProgressView().controlSize(.mini) } else { Image(systemName: "pencil.and.scribble") }
                                Text("AI 写词")
                            }.fixedSize()
                        }
                        .disabled(store.writing || store.running || (store.prompt.isEmpty && store.lyrics.isEmpty))
                        .help(Text("用上面选的模型，按描述写一份原创歌词"))
                    }
                }
            }
            StepCard(number: 3, title: "设置", icon: "slider.horizontal.3") { EmptyView() } content: {
                HStack {
                    Text("时长")
                    Slider(value: $store.seconds, in: 15...600)
                    Text(verbatim: MusicPlayer.time(store.seconds)).monospacedDigit().frame(width: 40, alignment: .trailing)
                }
                StudioSelect(title: "保存格式", selection: $store.format, options: MusicFormat.allCases.map { ($0, LocalizedStringKey($0.rawValue)) })
                Toggle("随机种子", isOn: $store.randomSeed)
                if !store.randomSeed { TextField("", value: $store.seed, format: .number).studioField() }
            }
        } footer: {
            if let error = store.error {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(PelorusTheme.amber).font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button { store.generate() } label: { Label("生成音乐", systemImage: "music.note").frame(maxWidth: .infinity) }
                .buttonStyle(.pelorusPrimary).controlSize(.large)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(store.running || !engine.ready || store.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Text("不要模仿真实歌手的声音或名字，也不要使用别人的歌词。作品由你负责。")
                .font(.caption).foregroundStyle(PelorusTheme.subtle).fixedSize(horizontal: false, vertical: true)
            if engine.host != nil {
                HStack(spacing: 6) {
                    StatusDot(color: PelorusTheme.live)
                    Text("音乐模型已在内存里").font(.caption).foregroundStyle(PelorusTheme.subtle)
                    Spacer()
                    if engine.owned { Button("释放内存") { Task { await engine.stop() } }.buttonStyle(.studioSoft).controlSize(.small).disabled(store.running) }
                }
            }
        }
    }
}

/// 许可要求的署名: 在写歌、听歌的页面上一直可见, 能点开
struct MusicCredit: View {
    var body: some View {
        HStack(spacing: 5) {
            Text("音乐由本机模型生成").foregroundStyle(PelorusTheme.subtle)
            Text(verbatim: "·").foregroundStyle(PelorusTheme.subtle)
            Link(destination: MusicEngine.homepage) { Text(verbatim: "ACE Music").underline() }.foregroundStyle(PelorusTheme.accentText)
            Text(verbatim: "·").foregroundStyle(PelorusTheme.subtle)
            Link(destination: MusicEngine.license) { Text("模型许可") }.foregroundStyle(PelorusTheme.accentText)
        }
        .font(.callout).lineLimit(1)
        .padding(.vertical, 9).frame(maxWidth: .infinity)
        .background(PelorusTheme.canvas)
    }
}

/// 第一次使用: 说明条件, 同意后下载
struct MusicSetupCard: View {
    @ObservedObject var engine = MusicEngine.shared
    @State private var agreed = false

    var body: some View {
        SettingsPanel {
            HStack(spacing: 14) {
                Image(systemName: "music.note").font(.system(size: 22)).foregroundStyle(PelorusTheme.accentText)
                    .frame(width: 52, height: 52).background(PelorusTheme.navSelected, in: RoundedRectangle(cornerRadius: 15))
                VStack(alignment: .leading, spacing: 3) {
                    Text("在这台 Mac 上写歌").font(TypeScale.title)
                    Text(verbatim: "ACE Music V1 Flash").font(.callout).foregroundStyle(PelorusTheme.subtle)
                }
            }
            if !engine.accepted {
                VStack(alignment: .leading, spacing: 9) {
                    term("checkmark.seal", "程序是 Apache 2.0 开源的；模型权重可以免费使用，但有自己的社区许可，不是完全开源。")
                    term("briefcase", "可以商用。你和关联公司 12 个月总收入超过 50 万美元时，要在 30 天内通知 TimeDomain，并另外取得授权。")
                    term("person.wave.2", "没有本人事先同意，不能模仿真实歌手的声音、名字或形象；不能侵犯别人的词曲和录音。")
                    term("nosign", "不能用这个模型或它生成的音乐训练其他 AI 模型。")
                    term("person.crop.circle.badge.checkmark", "生成的作品由你负责。公开发布时，建议注明是 AI 生成。")
                }
                HStack(spacing: 14) {
                    Link(destination: MusicEngine.license) { Text("阅读完整许可和使用政策") }
                    Link(destination: MusicEngine.homepage) { Text(verbatim: "ACE Music") }
                }
                .font(.callout).foregroundStyle(PelorusTheme.accentText)
                FineRule()
                Toggle(isOn: $agreed) { Text("我已阅读并同意上述许可和使用政策") }.toggleStyle(.checkbox)
            }
            if engine.program == nil || !engine.modelsReady {
                Text("程序和模型从官方发布页直接下载，约 11 GB。建议内存 16 GB 以上。").font(.callout).foregroundStyle(PelorusTheme.subtle)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let error = engine.error {
                Label(error, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(PelorusTheme.amber)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            if engine.installing {
                VStack(alignment: .leading, spacing: 8) {
                    if let p = engine.progress { ProgressView(value: p) } else { ProgressView().controlSize(.small) }
                    HStack {
                        Text(engine.step).font(.callout).foregroundStyle(PelorusTheme.subtle)
                        Spacer()
                        if let p = engine.progress { Text(verbatim: "\(Int(p * 100))%").font(.callout.monospacedDigit()) }
                        Button("停止") { engine.cancelInstall() }.buttonStyle(.studioSoft).controlSize(.small)
                    }
                }
            } else {
                let installed = engine.program != nil && engine.modelsReady
                Button {
                    engine.accept()
                    if !installed { engine.install() }
                } label: {
                    Text(installed ? "同意并开始" : engine.accepted ? "继续下载" : "同意并下载").padding(.horizontal, 10)
                }
                .buttonStyle(.pelorusPrimary).controlSize(.large)
                .disabled(!engine.accepted && !agreed || !Recommender.appleSilicon)
            }
        }
        .frame(maxWidth: 560)
    }

    private func term(_ icon: String, _ text: LocalizedStringKey) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: icon).foregroundStyle(PelorusTheme.accentText).frame(width: 18)
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
        .font(.callout)
    }
}

/// 由种子决定颜色的封面
struct MusicCover: View {
    let seed: Int
    var body: some View {
        let hue = Double(abs(seed) % 360) / 360
        ZStack {
            LinearGradient(colors: [Color(hue: hue, saturation: 0.6, brightness: 0.85),
                                    Color(hue: (hue + 0.18).truncatingRemainder(dividingBy: 1), saturation: 0.7, brightness: 0.6)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            GeometryReader { g in
                ForEach(1..<4) { i in
                    Circle().stroke(.white.opacity(0.28), lineWidth: max(0.5, g.size.width * 0.012))
                        .frame(width: g.size.width * 0.27 * Double(i)).position(x: g.size.width / 2, y: g.size.height / 2)
                }
            }
        }
        .accessibilityHidden(true)
    }
}

@MainActor
final class MusicPlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published private(set) var playing = false
    @Published private(set) var position = 0.0
    @Published private(set) var peaks: [Float] = []
    @Published private(set) var failed = false
    private(set) var duration = 0.0
    private var player: AVAudioPlayer?
    private var timer: Timer?

    nonisolated static func time(_ seconds: Double) -> String {
        let s = max(0, Int(seconds.rounded()))
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    func load(_ url: URL) async {
        player = try? AVAudioPlayer(contentsOf: url)
        failed = player == nil
        player?.delegate = self
        duration = player?.duration ?? 0
        peaks = await Task.detached { Self.peaks(url, count: 96) }.value
    }

    func toggle() {
        guard let player else { return }
        if playing { player.pause(); stopTimer() } else if player.play() {
            playing = true
            timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                Task { @MainActor in if let self, let p = self.player, self.playing { self.position = p.currentTime } }
            }
        }
    }

    func seek(_ fraction: Double) {
        guard let player else { return }
        player.currentTime = min(max(0, fraction), 0.999) * duration
        position = player.currentTime
    }

    func close() { player?.stop(); player = nil; stopTimer() }

    private func stopTimer() { playing = false; timer?.invalidate(); timer = nil }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in self.stopTimer(); self.position = 0 }
    }

    /// Loudest sample in each slice, scaled to 0...1.
    nonisolated static func peaks(_ url: URL, count: Int) -> [Float] {
        guard let file = try? AVAudioFile(forReading: url), file.length > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 65_536) else { return [] }
        var out = [Float](repeating: 0, count: count)
        var at: AVAudioFramePosition = 0
        while at < file.length, (try? file.read(into: buffer)) != nil, buffer.frameLength > 0, let data = buffer.floatChannelData?[0] {
            for i in stride(from: 0, to: Int(buffer.frameLength), by: 16) {
                let slot = min(count - 1, Int((at + Int64(i)) * Int64(count) / file.length))
                out[slot] = max(out[slot], abs(data[i]))
            }
            at += Int64(buffer.frameLength)
        }
        let top = out.max() ?? 0
        return top > 0 ? out.map { $0 / top } : out
    }
}

struct MusicPlayerCard: View {
    let item: MusicItem
    let reuse: () -> Void
    @StateObject private var player = MusicPlayer()

    var body: some View {
        VStack(spacing: 18) {
            MusicCover(seed: item.seed).frame(width: 148, height: 148)
                .clipShape(RoundedRectangle(cornerRadius: 20)).shadow(color: .black.opacity(0.16), radius: 14, y: 6)
            VStack(spacing: 5) {
                Text(verbatim: item.title).font(TypeScale.title).lineLimit(1)
                Text(verbatim: details).font(.callout).foregroundStyle(PelorusTheme.subtle)
            }
            waveform.frame(height: 56)
            HStack(spacing: 16) {
                Text(verbatim: MusicPlayer.time(player.position)).frame(width: 44, alignment: .leading)
                Spacer()
                Button { player.toggle() } label: {
                    Image(systemName: player.playing ? "pause.fill" : "play.fill").font(.system(size: 17))
                        .foregroundStyle(PelorusTheme.onAccent).frame(width: 46, height: 46).background(PelorusTheme.accent, in: Circle())
                }
                .buttonStyle(.plain).disabled(player.failed)
                .accessibilityLabel(player.playing ? Text("暂停") : Text("播放"))
                Spacer()
                Text(verbatim: MusicPlayer.time(player.duration)).frame(width: 44, alignment: .trailing)
            }
            .font(.callout.monospacedDigit()).foregroundStyle(PelorusTheme.subtle)
            if player.failed { Text("打不开这个音乐文件").font(.callout).foregroundStyle(PelorusTheme.amber) }
            if !item.lyrics.isEmpty {
                ScrollView {
                    Text(verbatim: item.lyrics).font(.callout).lineSpacing(5).multilineTextAlignment(.center)
                        .foregroundStyle(PelorusTheme.subtle).textSelection(.enabled).frame(maxWidth: .infinity)
                }
                .frame(maxHeight: 170)
            }
            FloatingBar {
                Button(action: reuse) { Label("用这个描述和歌词", systemImage: "text.quote") }
                Button { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)]) } label: { Label("在访达中显示", systemImage: "folder") }
            }
        }
        .frame(maxWidth: 460).padding(24)
        .task { await player.load(URL(fileURLWithPath: item.path)) }
        .onDisappear { player.close() }
    }

    private var details: String {
        [String(localized: "AI 生成"), item.bpm.map { "\($0) BPM" }, item.key, URL(fileURLWithPath: item.path).pathExtension.uppercased()]
            .compactMap { $0 }.joined(separator: " · ")
    }

    private var waveform: some View {
        GeometryReader { g in
            HStack(alignment: .center, spacing: 2) {
                ForEach(Array(player.peaks.enumerated()), id: \.offset) { i, peak in
                    Capsule()
                        .fill(player.duration > 0 && Double(i) / Double(player.peaks.count) < player.position / player.duration ? PelorusTheme.accent : PelorusTheme.ink.opacity(0.18))
                        .frame(maxWidth: .infinity).frame(height: max(3, g.size.height * CGFloat(peak)))
                }
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { player.seek($0.location.x / g.size.width) })
        }
        .accessibilityElement()
        .accessibilityLabel(Text("播放位置"))
        .accessibilityValue(Text(verbatim: MusicPlayer.time(player.position)))
        .accessibilityAdjustableAction { direction in
            guard player.duration > 0 else { return }
            player.seek((player.position + (direction == .increment ? 10 : -10)) / player.duration)
        }
    }
}
