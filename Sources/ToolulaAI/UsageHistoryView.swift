import Charts
import SwiftUI
import ToolulaCore

@MainActor
final class UsageHistoryStore: ObservableObject {
    static let shared = UsageHistoryStore()
    @Published private(set) var cells: [UsageCell]?
    @Published private(set) var loading = false

    func load() {
        guard !loading else { return }
        loading = true
        Task {
            cells = await Task.detached(priority: .userInitiated) { UsageHistory.load(days: 30) }.value
            loading = false
        }
    }
}

/// Agents of one maker share a colour. Three stay apart for every kind of colour vision.
private enum UsageMaker: String, CaseIterable, Plottable {
    case codex = "Codex", claude = "Claude Code", google = "Antigravity / Gemini"

    init(_ agent: UsageAgentKind) {
        switch agent {
        case .codex: self = .codex
        case .claude: self = .claude
        case .antigravity, .gemini: self = .google
        }
    }
    var color: Color {
        switch self {
        case .codex: PelorusTheme.adaptive(0x257DE0, 0x338CED)
        case .claude: PelorusTheme.adaptive(0xF47230, 0xE76624)
        case .google: PelorusTheme.adaptive(0x00B894, 0x00A888)
        }
    }
}

/// What the agents on this Mac used in the last days, from their own logs.
struct UsageHistoryPage: View {
    enum Split: CaseIterable { case model, project }
    private struct Row: Identifiable { let id: String, name: String, help: String, maker: UsageMaker?, tokens: Int }

    @ObservedObject private var store = UsageHistoryStore.shared
    @ObservedObject private var usage = ModelUsageBridge.shared
    @State private var days = 7
    @State private var split = Split.model
    @State private var all = false
    @State private var pointed: Date?

    var body: some View {
        PreferenceList {
            limits
            if let cells = store.cells {
                let shown = cells.filter { $0.day >= first }
                if cells.isEmpty { empty } else { history(shown); parts(shown) }
            } else {
                HStack(spacing: 10) { ProgressView().controlSize(.small); Text("正在读取本机记录…").foregroundStyle(PelorusTheme.subtle) }
                    .frame(maxWidth: .infinity, minHeight: 160)
            }
            Text("只统计 Claude Code、Codex、Antigravity 和 Gemini CLI 在这台 Mac 上的记录，不会上传。Claude Code 默认只保留最近 30 天。")
                .font(.caption).foregroundStyle(PelorusTheme.subtle).fixedSize(horizontal: false, vertical: true)
        }
        .onAppear { store.load(); if usage.snapshot == nil { usage.refresh() } }
    }

    // MARK: Limits

    @ViewBuilder private var limits: some View {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let readings = (usage.snapshot?.quotaReadings ?? []).filter { ($0.resetsAt ?? .max) > now }
        if !readings.isEmpty {
            PreferenceGroup("订阅额度", "drop") {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 250), spacing: 12)], spacing: 12) {
                    ForEach(readings) { reading in
                        let level = min(1, max(0, reading.usedPercent / 100))
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(alignment: .firstTextBaseline) {
                                Text(verbatim: reading.label.replacingOccurrences(of: "Weekly", with: String(localized: "每周"))
                                    .replacingOccurrences(of: "5h", with: String(localized: "5 小时"))).font(.callout)
                                Spacer(minLength: 6)
                                Text("已用 \("\(Int(reading.usedPercent.rounded()))%")").font(.title3.monospacedDigit().weight(.semibold))
                            }
                            Spacer(minLength: 0)
                            if let resets = reading.resetsAt {
                                Text("恢复时间：\(Self.moment(resets))").font(.caption).foregroundStyle(PelorusTheme.subtle)
                            }
                        }
                        .lineLimit(1).padding(12).frame(maxWidth: .infinity, minHeight: 84, alignment: .topLeading)
                        .background { Water(level: level, wave: 24, height: 5).fill(WaterLevel.color(level).opacity(0.28)) }
                        .background(PelorusTheme.surfaceMuted)
                        .clipShape(RoundedRectangle(cornerRadius: 10)).overlay(RoundedRectangle(cornerRadius: 10).stroke(PelorusTheme.border))
                        .accessibilityElement(children: .combine)
                    }
                }
            }
        }
    }

    // MARK: Days

    private var today: Date { Calendar.current.startOfDay(for: Date()) }
    private var first: Date { Calendar.current.date(byAdding: .day, value: 1 - days, to: today) ?? today }
    private func count(_ cell: UsageCell) -> Int { cell.tokens.total(includingCache: usage.includeCacheInTotal) }
    /// 3012万, 30.1 Mio. or 30.1M, as the language of the app writes it.
    private func short(_ value: Int) -> String { value.formatted(.number.notation(.compactName).precision(.significantDigits(1...3))) }

    private struct Bar: Identifiable { let day: Date, maker: UsageMaker, tokens: Int; var id: String { "\(day.timeIntervalSince1970)\(maker.rawValue)" } }

    private func bars(_ cells: [UsageCell]) -> [Bar] {
        var sums: [Date: [UsageMaker: Int]] = [:]
        for cell in cells { sums[cell.day, default: [:]][UsageMaker(cell.agent), default: 0] += count(cell) }
        return sums.keys.sorted().flatMap { day in UsageMaker.allCases.compactMap { maker in sums[day]?[maker].map { Bar(day: day, maker: maker, tokens: $0) } } }
    }

    private func history(_ cells: [UsageCell]) -> some View {
        let bars = bars(cells), makers = UsageMaker.allCases.filter { maker in bars.contains { $0.maker == maker } }
        let named = pointed.map { day in bars.filter { $0.day == day } } ?? bars
        return SettingsPanel {
            HStack(spacing: 12) {
                Picker("时间范围", selection: $days) { Text("7 天").tag(7); Text("30 天").tag(30) }.pickerStyle(.segmented).labelsHidden().fixedSize()
                Spacer(minLength: 0)
                Toggle("算上缓存", isOn: Binding(get: { usage.includeCacheInTotal }, set: { usage.setIncludeCache($0) })).controlSize(.mini)
                    .help(Text("缓存是每次回答都会重复读取的内容，通常占大部分。"))
                Button { store.load(); usage.refresh(force: true) } label: { Image(systemName: "arrow.clockwise") }
                    .disabled(store.loading).help(Text("刷新用量")).accessibilityLabel(Text("刷新用量"))
            }
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: short(named.map(\.tokens).reduce(0, +))).font(.system(size: 28, weight: .semibold)).monospacedDigit()
                Text(verbatim: "Token").foregroundStyle(PelorusTheme.subtle)
                Image(systemName: "questionmark.circle").foregroundStyle(PelorusTheme.tertiary)
                    .help(Text("Token 是模型计算文字量的单位。一个汉字大约是一个 Token，一个英文单词通常是一到两个。"))
                Spacer(minLength: 12)
                if let pointed { Text(pointed, format: .dateTime.weekday(.wide).month().day()).foregroundStyle(PelorusTheme.subtle) }
                else { Text("\(String(cells.map(\.answers).reduce(0, +))) 次回答").foregroundStyle(PelorusTheme.subtle) }
            }
            // The legend carries the numbers of the day under the pointer, or of all days.
            HStack(spacing: 18) {
                ForEach(makers, id: \.self) { maker in
                    HStack(spacing: 6) {
                        RoundedRectangle(cornerRadius: 3).fill(maker.color).frame(width: 10, height: 10)
                        Text(verbatim: maker.rawValue)
                        Text(verbatim: short(named.filter { $0.maker == maker }.map(\.tokens).reduce(0, +))).monospacedDigit().foregroundStyle(PelorusTheme.subtle)
                    }.accessibilityElement(children: .combine)
                }
            }.font(.callout).lineLimit(1)
            chart(bars)
        }
    }

    private func chart(_ bars: [Bar]) -> some View {
        Chart(bars) { bar in
            BarMark(x: .value("", bar.day, unit: .day), y: .value("Token", bar.tokens), width: days == 7 ? .fixed(24) : .ratio(0.6))
                .foregroundStyle(bar.maker.color.opacity(pointed == nil || pointed == bar.day ? 1 : 0.35))
                .accessibilityLabel(Text(bar.day, format: .dateTime.month().day()) + Text(verbatim: " " + bar.maker.rawValue))
                .accessibilityValue(Text(verbatim: short(bar.tokens)))
        }
        .chartXScale(domain: first...(Calendar.current.date(byAdding: .day, value: 1, to: today) ?? today))
        .chartXAxis {
            AxisMarks(values: .stride(by: .day, count: days == 7 ? 1 : 5)) { _ in
                AxisValueLabel(format: days == 7 ? .dateTime.weekday(.abbreviated) : .dateTime.month(.defaultDigits).day(), centered: true)
                    .foregroundStyle(PelorusTheme.subtle)
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { value in
                AxisGridLine().foregroundStyle(PelorusTheme.border)
                AxisValueLabel { if let number = value.as(Int.self) { Text(verbatim: short(number)).foregroundStyle(PelorusTheme.subtle) } }
            }
        }
        .chartOverlay { proxy in
            GeometryReader { space in
                Color.clear.contentShape(Rectangle()).onContinuousHover { phase in
                    guard case .active(let place) = phase, let frame = proxy.plotFrame,
                          let date: Date = proxy.value(atX: place.x - space[frame].minX) else { return pointed = nil }
                    let day = Calendar.current.startOfDay(for: date)
                    pointed = day >= first && day <= today ? day : nil
                }
            }
        }
        .frame(height: 190)
    }

    // MARK: Models and projects

    private func rows(_ cells: [UsageCell]) -> [Row] {
        Dictionary(grouping: cells) { split == .model ? $0.agent.rawValue + $0.model : $0.project ?? "" }.map { key, cells in
            let one = cells[0], path = one.project ?? ""
            return split == .model
                ? Row(id: key, name: one.model, help: one.agent.displayName, maker: UsageMaker(one.agent), tokens: cells.map(count).reduce(0, +))
                : Row(id: key, name: path.isEmpty ? String(localized: "没有记录项目") : (path as NSString).lastPathComponent, help: path, maker: nil,
                      tokens: cells.map(count).reduce(0, +))
        }
        .filter { $0.tokens > 0 }.sorted { ($0.tokens, $1.id) > ($1.tokens, $0.id) }
    }

    private func parts(_ cells: [UsageCell]) -> some View {
        let rows = rows(cells), sum = max(1, rows.map(\.tokens).reduce(0, +)), top = max(1, rows.first?.tokens ?? 1)
        return SettingsPanel {
            HStack {
                Text("用在哪里").font(TypeScale.section).accessibilityAddTraits(.isHeader)
                Spacer()
                Picker("分类", selection: $split) { Text("按模型").tag(Split.model); Text("按项目").tag(Split.project) }.pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            if rows.isEmpty { Text("这段时间没有用量。").foregroundStyle(PelorusTheme.subtle) }
            ForEach(all ? rows[...] : rows.prefix(6)) { row in
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        if let maker = row.maker { RoundedRectangle(cornerRadius: 3).fill(maker.color).frame(width: 10, height: 10) }
                        else { Image(systemName: "folder").foregroundStyle(PelorusTheme.subtle) }
                        Text(verbatim: row.name).truncationMode(.middle)
                        Spacer(minLength: 12)
                        Text(verbatim: short(row.tokens)).monospacedDigit()
                        Text(verbatim: Self.percent(row.tokens, of: sum)).monospacedDigit().foregroundStyle(PelorusTheme.subtle).frame(width: 48, alignment: .trailing)
                    }.lineLimit(1)
                    GeometryReader { space in
                        RoundedRectangle(cornerRadius: 2).fill(PelorusTheme.ink.opacity(0.3)).frame(width: max(2, space.size.width * Double(row.tokens) / Double(top)))
                    }.frame(height: 4).accessibilityHidden(true)
                }
                .help(Text(verbatim: row.help)).accessibilityElement(children: .combine)
            }
            if rows.count > 6 { Button(all ? "收起" : "显示全部 \(String(rows.count)) 项") { all.toggle() } }
        }
        .onChange(of: split) { _, _ in all = false }
        .onReceive(NotificationCenter.default.publisher(for: Self.testStep)) { note in
            if note.object as? String == "month" { days = 30; split = .project }
        }
    }

    private var empty: some View {
        SettingsPanel {
            Text("还没有用量").font(TypeScale.section)
            Text("用 Claude Code、Codex 或 Gemini 完成一次对话后，这里会显示每天用了多少。").foregroundStyle(PelorusTheme.subtle)
        }
    }

    static let testStep = Notification.Name("usageHistoryTestStep")

    static func percent(_ part: Int, of sum: Int) -> String {
        let value = Double(part) / Double(sum) * 100
        return value > 0 && value < 1 ? "<1%" : "\(Int(value.rounded()))%"
    }
    /// The hour within a day, with the day otherwise.
    static func moment(_ epoch: Int64) -> String {
        let date = Date(timeIntervalSince1970: Double(epoch) / 1000)
        return date.timeIntervalSinceNow < 86_400 ? date.formatted(date: .omitted, time: .shortened) : date.formatted(.dateTime.weekday().month().day().hour().minute())
    }
}
