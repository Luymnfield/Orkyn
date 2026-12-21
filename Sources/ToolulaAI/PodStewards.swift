import AppKit
import SwiftUI
import ToolulaCore

/// Members that work on this Mac only: nothing leaves it.
struct LocalBadge: View {
    var body: some View {
        Label("全程本地", systemImage: "lock.laptopcomputer")
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 6).padding(.vertical, 2)
            .foregroundStyle(PelorusTheme.live)
            .background(PelorusTheme.live.opacity(0.12), in: Capsule())
            .help(Text("不调用云端模型，文件不会离开这台 Mac"))
    }
}

/// A member's logbook: one line per thing it decided, newest first.
struct PodLogbook: View {
    let entries: [PodLogEntry]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("航海日志").font(.caption.weight(.semibold)).foregroundStyle(PelorusTheme.subtle)
            if entries.isEmpty {
                Text("还没有记录。").font(.caption).foregroundStyle(PelorusTheme.tertiary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(entries) { entry in
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                Text(entry.at, format: .dateTime.month(.defaultDigits).day().hour().minute())
                                    .font(.caption.monospacedDigit()).foregroundStyle(PelorusTheme.tertiary)
                                    .frame(width: 92, alignment: .leading)
                                Text(verbatim: entry.text).font(.caption).foregroundStyle(PelorusTheme.ink)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                // Sheets collapse a flexible ScrollView, so size it to its lines.
                .frame(height: min(140, CGFloat(entries.count) * 20))
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(PelorusTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: Radius.card))
    }
}

private struct PodSheetHeader: View {
    let bot: BotRecord
    let title: LocalizedStringKey

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            PodSeal(species: bot.species ?? .octopus, size: 44)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(verbatim: bot.name).font(.caption.weight(.medium)).foregroundStyle(PelorusTheme.subtle)
                    LocalBadge()
                }
                Text(title).font(TypeScale.display)
            }
            Spacer()
            SheetCloseButton()
        }
    }
}

// MARK: - Octopus

struct QuotaKeeperSheet: View {
    let bot: BotRecord
    @ObservedObject var bots: BotOrchestrator
    @ObservedObject private var usage = ModelUsageBridge.shared
    @State private var policy = QuotaPolicy.standard
    @State private var log: [PodLogEntry] = []
    @State private var logins: [CodexAccount] = []
    @State private var claude: [ClaudeAccount] = []
    @State private var claudeManaged = false

    /// Exactly what the scheduler judges by.
    private var readings: [QuotaReading] { QuotaPolicy.current(usage.snapshot?.quotaReadings ?? [], now: Date()) }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            PodSheetHeader(bot: bot, title: "额度上限")
            Text("定时、间隔和心跳触发的任务，在对应工具的额度超过上限时先等待；额度重置或回落后自动放行。你手动发起、GitHub 评论和聊天消息触发的任务照常运行。")
                .font(.callout).foregroundStyle(PelorusTheme.subtle).fixedSize(horizontal: false, vertical: true)

            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                limitRow("5 小时窗口", value: $policy.sessionLimit)
                limitRow("每周窗口", value: $policy.weeklyLimit)
            }

            VStack(alignment: .leading, spacing: 4) {
                Toggle("额度用完时改用其他账号，不再等待", isOn: $policy.switchAccounts)
                    .toggleStyle(.checkbox)
                    .disabled(logins.isEmpty && claude.isEmpty)
                Group {
                    Text(logins.isEmpty
                         ? "Codex：没有找到 Orca 里登录的其他账号。"
                         : "Codex：改用 Orca 里 \(logins.count) 个其他登录中最有余量的一个。只切换账号目录，不读取凭据；没有额度数据的账号不会被选用。")
                    if claudeManaged {
                        Text("Claude：已开启账号管理，后台任务本来就使用设置里的账号，默认登录的额度不再拦它们。")
                    } else {
                        Text(claude.isEmpty
                             ? "Claude：在“设置 → Claude”添加备用账号后可用。"
                             : "Claude：改用“设置 → Claude”里的 \(claude.count) 个账号，按你排的顺序；余额不足时换下一个。")
                    }
                    Text("换号对你手动发起的任务同样生效，每次都会记入航海日志。")
                }
                .font(.caption).foregroundStyle(PelorusTheme.tertiary).fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("当前额度").font(.caption.weight(.semibold)).foregroundStyle(PelorusTheme.subtle)
                    Spacer()
                    Button { usage.refresh(force: true) } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.plain).foregroundStyle(PelorusTheme.tertiary).accessibilityLabel(Text("刷新用量")).help(Text("刷新用量"))
                }
                if readings.isEmpty {
                    Text("暂无额度数据。Claude 和 Antigravity 需要 Orca 记录的用量文件，Codex 读取本机会话日志。")
                        .font(.caption).foregroundStyle(PelorusTheme.tertiary).fixedSize(horizontal: false, vertical: true)
                }
                ForEach(readings) { reading in
                    QuotaBar(reading: reading, limit: policy.limit(for: reading))
                }
                ForEach(logins) { login in
                    ForEach(QuotaPolicy.current(usage.snapshot?.quotaReadings ?? [], now: Date(), account: login.id)) { reading in
                        QuotaBar(reading: reading, limit: policy.limit(for: reading), waitingText: "不会被选用")
                    }
                }
            }

            if !bots.quotaHolds.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("正在等待").font(.caption.weight(.semibold)).foregroundStyle(PelorusTheme.subtle)
                    ForEach(bots.quotaHolds.values.sorted { $0.heldAt < $1.heldAt }, id: \.runId) { hold in
                        let name = bots.runs.first { $0.id == hold.runId }.flatMap { run in bots.bots.first { $0.id == run.botId }?.name } ?? "Bot"
                        HStack {
                            Text(verbatim: name).font(.callout.weight(.medium))
                            Text(verbatim: "\(hold.label) \(Int(hold.used.rounded()))%").font(.caption).foregroundStyle(PelorusTheme.amber)
                            Spacer()
                            if let resets = hold.resetsAt {
                                Text("\(resets, format: .dateTime.hour().minute()) 重置").font(.caption).foregroundStyle(PelorusTheme.tertiary)
                            }
                        }
                    }
                }
            }

            PodLogbook(entries: log)

            HStack {
                Text("关掉额度管家后，所有任务都不再等待。").font(.caption).foregroundStyle(PelorusTheme.tertiary)
                Spacer()
                Button("保存") {
                    bots.savePodSettings(policy, for: bot)
                    bots.logPod(bot, "上限改为 5 小时 \(Int(policy.sessionLimit))% · 每周 \(Int(policy.weeklyLimit))%"
                                + (policy.switchAccounts ? " · 允许换号" : ""))
                    ToastCenter.shared.show("已保存", icon: "checkmark.circle.fill")
                    log = bots.podLog(for: bot)
                }
                .buttonStyle(.pelorusPrimary)
                .disabled(policy == (bots.podSettings(QuotaPolicy.self, for: bot) ?? .standard))
            }
        }
        .padding(24).frame(width: 560)
        .background(PelorusTheme.canvas).tint(PelorusTheme.accent)
        .onAppear {
            policy = bots.podSettings(QuotaPolicy.self, for: bot) ?? .standard
            log = bots.podLog(for: bot)
            logins = CodexAccounts.automatic()()
            if let db = CoreBridge.shared.database {
                claude = (try? ClaudeAccounts(db).quotaFallback()) ?? []
                claudeManaged = (try? ClaudeAccounts(db).routing().managed) ?? false
            }
            if usage.snapshot == nil { usage.refresh() }
        }
    }

    private func limitRow(_ title: LocalizedStringKey, value: Binding<Double>) -> some View {
        GridRow {
            Text(title).foregroundStyle(PelorusTheme.subtle)
            Slider(value: value, in: 50...100, step: 5).frame(width: 240)
            Text(verbatim: "\(Int(value.wrappedValue))%").monospacedDigit().frame(width: 44, alignment: .trailing)
        }
    }
}

private struct QuotaBar: View {
    let reading: QuotaReading
    let limit: Double
    var waitingText: LocalizedStringKey = "定时任务等待中"

    var body: some View {
        let over = reading.usedPercent >= limit
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(verbatim: reading.label).font(.callout)
                if over { Text(waitingText).font(.caption2.weight(.medium)).foregroundStyle(PelorusTheme.amber) }
                Spacer()
                Text(verbatim: "\(Int(reading.usedPercent.rounded()))%").monospacedDigit()
                    .foregroundStyle(over ? PelorusTheme.amber : PelorusTheme.subtle)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(PelorusTheme.surfaceMuted)
                    Capsule().fill(over ? PelorusTheme.amber : PelorusTheme.accent)
                        .frame(width: geo.size.width * min(1, max(0, reading.usedPercent / 100)))
                    // The limit, drawn as a tick on the track.
                    Rectangle().fill(PelorusTheme.ink.opacity(0.5)).frame(width: 2, height: 10)
                        .offset(x: geo.size.width * limit / 100 - 1)
                }
            }
            .frame(height: 6)
        }
    }
}

// MARK: - Manta

@MainActor
final class AlbumModel: ObservableObject {
    @Published var settings: AlbumSettings
    @Published var report: AlbumReport?
    @Published var progress: (Int, Int)?
    @Published var excluded: Set<String> = []
    @Published var issue: String?

    init(settings: AlbumSettings) { self.settings = settings }

    var chosen: [AlbumGroup] { report?.groups.filter { !excluded.contains($0.id) } ?? [] }

    func scan(log: @escaping (String) -> Void) {
        guard progress == nil, !settings.folder.isEmpty else { return }
        progress = (0, 0)
        report = nil
        excluded = []
        let current = settings
        Task {
            // The model is main-actor bound, so the scan reports back through it.
            let result = await Task.detached(priority: .userInitiated) {
                AlbumSweep.scan(current) { done, total in Task { @MainActor in self.progress = (done, total) } }
            }.value
            report = result
            progress = nil
            log("扫描 \(result.scanned) 张 · \(result.groups.count) 组相似 · 可移出 \(result.removable) 张")
        }
    }
}

struct AlbumSheet: View {
    let bot: BotRecord
    @ObservedObject var bots: BotOrchestrator
    @StateObject private var model: AlbumModel
    @State private var log: [PodLogEntry] = []

    init(bot: BotRecord, bots: BotOrchestrator) {
        self.bot = bot
        self.bots = bots
        _model = StateObject(wrappedValue: AlbumModel(settings: bots.podSettings(AlbumSettings.self, for: bot) ?? AlbumSettings(folder: "")))
    }

    private var folderURL: URL { URL(fileURLWithPath: model.settings.folder, isDirectory: true) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            PodSheetHeader(bot: bot, title: "整理相册")
            HStack(spacing: 10) {
                Image(systemName: "folder").foregroundStyle(PelorusTheme.subtle)
                Text(verbatim: model.settings.folder.isEmpty ? String(localized: "还没有选择文件夹") : (model.settings.folder as NSString).abbreviatingWithTildeInPath)
                    .lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(model.settings.folder.isEmpty ? PelorusTheme.tertiary : PelorusTheme.ink)
                Spacer()
                Picker("相似度", selection: $model.settings.threshold) {
                    Text("严格").tag(Float(0.2))
                    Text("标准").tag(AlbumSweep.standard)
                    Text("宽松").tag(Float(0.4))
                }
                .labelsHidden().frame(width: 90).help(Text("越宽松，越多照片会被当成相似"))
                Button("选择…") { choose() }
            }
            .padding(12)
            .background(PelorusTheme.surface, in: RoundedRectangle(cornerRadius: Radius.card))
            .overlay(RoundedRectangle(cornerRadius: Radius.card).stroke(PelorusTheme.border))

            results

            if let issue = model.issue { Text(verbatim: issue).font(.caption).foregroundStyle(PelorusTheme.danger) }

            PodLogbook(entries: log)

            HStack(spacing: 10) {
                if let moves = model.settings.lastMoves, !moves.isEmpty {
                    Button("撤销上次整理（\(moves.count) 张）") { undo(moves) }
                }
                Spacer()
                if let report = model.report, !model.chosen.isEmpty {
                    let count = model.chosen.reduce(0) { $0 + $1.others.count }
                    Text("移到“\(AlbumSweep.holdingFolder)”，不会删除").font(.caption).foregroundStyle(PelorusTheme.tertiary)
                    Button("移出 \(count) 张") { tidy(report) }.buttonStyle(.pelorusPrimary)
                } else {
                    Button(model.report == nil ? "开始扫描" : "重新扫描") { model.scan(log: record) }
                        .buttonStyle(.pelorusPrimary)
                        .disabled(model.settings.folder.isEmpty || model.progress != nil)
                }
            }
        }
        .padding(24).frame(width: 720)
        .background(PelorusTheme.canvas).tint(PelorusTheme.accent)
        .onAppear { log = bots.podLog(for: bot) }
        .onChange(of: model.settings) { _, value in bots.savePodSettings(value, for: bot) }
        #if TOOLULA_SELFTEST
        .task {
            if SelfTest.isActive, CommandLine.arguments.contains("--album-scan"), model.report == nil { model.scan(log: record) }
        }
        #endif
    }

    @ViewBuilder
    private var results: some View {
        if let (done, total) = model.progress {
            VStack(alignment: .leading, spacing: 6) {
                ProgressView(value: total == 0 ? 0 : Double(done), total: Double(max(total, 1)))
                Text("正在本机分析 \(done) / \(total) 张").font(.caption).foregroundStyle(PelorusTheme.subtle)
            }
        } else if let report = model.report {
            if report.groups.isEmpty {
                Text("扫描了 \(report.scanned) 张，没有发现相似照片。").foregroundStyle(PelorusTheme.subtle)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Text("\(report.scanned) 张里有 \(report.groups.count) 组相似，星标是建议保留的一张。取消勾选的组不会动。")
                        .font(.caption).foregroundStyle(PelorusTheme.subtle)
                    ScrollView {
                        VStack(spacing: 8) {
                            ForEach(report.groups) { group in AlbumGroupRow(group: group, included: binding(group)) }
                        }
                    }
                    .frame(height: min(320, CGFloat(report.groups.count) * 88))
                }
            }
        } else {
            Text("按拍摄时间找出连拍和重复文件，用 Apple Vision 在本机比对画面，再按清晰度挑出最好的一张。")
                .font(.callout).foregroundStyle(PelorusTheme.subtle).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func binding(_ group: AlbumGroup) -> Binding<Bool> {
        Binding(get: { !model.excluded.contains(group.id) },
                set: { on in if on { model.excluded.remove(group.id) } else { model.excluded.insert(group.id) } })
    }

    private func record(_ text: String) {
        bots.logPod(bot, text)
        log = bots.podLog(for: bot)
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "选择")
        if panel.runModal() == .OK, let url = panel.url {
            model.settings.folder = url.path
            model.report = nil
        }
    }

    private func tidy(_ report: AlbumReport) {
        do {
            let moves = try AlbumSweep.tidy(model.chosen, folder: folderURL)
            model.settings.lastMoves = moves
            model.report = nil
            record("移出 \(moves.count) 张到“\(AlbumSweep.holdingFolder)”")
            ToastCenter.shared.show("已移出 \(moves.count) 张", icon: "checkmark.circle.fill")
        } catch {
            model.issue = error.localizedDescription
        }
    }

    private func undo(_ moves: [AlbumMove]) {
        let restored = AlbumSweep.undo(moves)
        model.settings.lastMoves = nil
        model.report = nil
        record("撤销整理，放回 \(restored) 张")
    }
}

private struct AlbumGroupRow: View {
    let group: AlbumGroup
    @Binding var included: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Toggle("", isOn: $included).toggleStyle(.checkbox).labelsHidden()
            AlbumThumb(url: group.keep.url, keep: true)
            ForEach(group.others.prefix(5)) { AlbumThumb(url: $0.url, keep: false) }
            if group.others.count > 5 {
                Text(verbatim: "+\(group.others.count - 5)").font(.caption).foregroundStyle(PelorusTheme.subtle)
            }
            Spacer(minLength: 0)
            VStack(alignment: .trailing, spacing: 2) {
                Text(group.identical ? "完全相同" : "连拍").font(.caption.weight(.medium))
                Text(group.keep.taken, format: .dateTime.month().day().hour().minute())
                    .font(.caption2).foregroundStyle(PelorusTheme.tertiary)
            }
        }
        .padding(8)
        .opacity(included ? 1 : 0.5)
        .background(PelorusTheme.surface, in: RoundedRectangle(cornerRadius: Radius.card))
    }
}

private struct AlbumThumb: View {
    let url: URL
    let keep: Bool
    @State private var image: NSImage?

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Group {
                if let image { Image(nsImage: image).resizable().scaledToFill() } else { PelorusTheme.surfaceMuted }
            }
            .frame(width: 64, height: 64)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(keep ? PelorusTheme.live : PelorusTheme.border, lineWidth: keep ? 2 : 1))
            .opacity(keep ? 1 : 0.7)
            if keep {
                Image(systemName: "star.fill").font(.system(size: 9)).foregroundStyle(.white)
                    .padding(3).background(PelorusTheme.live, in: Circle()).offset(x: 4, y: -4)
            }
        }
        .help(Text(verbatim: url.lastPathComponent))
        .task(id: url) {
            image = await Task.detached(priority: .utility) {
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                      let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                          kCGImageSourceCreateThumbnailFromImageAlways: true,
                          kCGImageSourceCreateThumbnailWithTransform: true,
                          kCGImageSourceThumbnailMaxPixelSize: 160
                      ] as CFDictionary) else { return nil as NSImage? }
                return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            }.value
        }
    }
}
