import SwiftUI
import ToolulaCore

extension BotRecord {
    /// Works on its own, even after Orkyn is closed.
    var inBackground: Bool { runner.executableName != nil && projectId != nil }
}

/// The seal of a pod member, or the first letter of the name.
struct BotFace: View {
    let bot: BotRecord?
    var size: CGFloat = 36

    var body: some View {
        if let species = bot?.species {
            PodSeal(species: species, size: size, muted: bot?.enabled == false)
        } else {
            let on = bot?.enabled != false
            Text(verbatim: String((bot?.name ?? "B").prefix(1)).uppercased()).font(.system(size: size * 0.44, weight: .semibold))
                .foregroundStyle(on ? PelorusTheme.accentText : PelorusTheme.tertiary)
                .frame(width: size, height: size)
                .background(on ? PelorusTheme.navSelected : PelorusTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: size * 0.28))
                .accessibilityHidden(true)
        }
    }
}

/// Marks the run the user came for.
struct Focused: ViewModifier {
    let on: Bool
    let id: String
    func body(content: Content) -> some View {
        content.overlay(RoundedRectangle(cornerRadius: Radius.card).stroke(on ? PelorusTheme.accent : .clear, lineWidth: 1.5)).id(id)
    }
}

/// What was asked or reported. A click shows all of it.
struct RunText: View {
    let text: String
    var lines = 2
    @State private var open = false

    var body: some View {
        if !text.isEmpty {
            Text(verbatim: text).font(.callout).foregroundStyle(PelorusTheme.subtle).lineSpacing(2).multilineTextAlignment(.leading)
                .lineLimit(open ? nil : lines).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                .onTapGesture { open.toggle() }
                .accessibilityAddTraits(.isButton).accessibilityHint(Text(open ? "收起" : "显示全部"))
        }
    }
}

/// One Bot: what it does, how it is and one button to start it.
struct BotCard: View {
    enum Action { case start, watch, check, toggle, edit, team, memory, tool, delete, pin, folder }

    let bot: BotRecord
    let run: BotRunRecord?
    let requestCount: Int
    let pinned: Bool
    let folder: String?
    private var asks: Bool { requestCount > 0 }
    let queue: LocalizedStringKey?
    let project: String?
    let localNote: String?
    let act: (Action) -> Void

    private var member: PodMember? { PodMember.member(bot.species) }
    private var local: Bool { member?.local == true }
    private var inbound: [BotConnectorBinding] { bot.connectors.filter { $0.enabled && !$0.isOutbound } }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                BotFace(bot: bot, size: 40)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        if pinned { Image(systemName: "pin.fill").font(.caption).foregroundStyle(PelorusTheme.accentText) }
                        Text(verbatim: bot.name).font(TypeScale.section).lineLimit(1).layoutPriority(1)
                        if let folder { Text(verbatim: folder).lineLimit(1).font(.caption).foregroundStyle(PelorusTheme.subtle) }
                    }
                    HStack(spacing: 6) {
                        StatusDot(color: color, size: 7, pulsing: run?.status == .running)
                        state.font(.callout).foregroundStyle(asks ? PelorusTheme.amber : PelorusTheme.subtle).lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                Toggle("", isOn: Binding(get: { bot.enabled }, set: { _ in act(.toggle) }))
                    .toggleStyle(.switch).tint(PelorusTheme.accent).controlSize(.small).labelsHidden()
                    .accessibilityLabel(Text("启用或暂停 Bot")).help(Text(bot.enabled ? "让它休息" : "让它继续工作"))
            }
            Group {
                if let member, local || member.preamble == bot.preamble { Text(member.duty) } else { Text(verbatim: bot.preamble) }
            }
            .font(.callout).lineSpacing(2).foregroundStyle(PelorusTheme.ink.opacity(0.82)).lineLimit(2)
            .frame(maxWidth: .infinity, minHeight: 38, alignment: .topLeading)
            details.font(.caption).foregroundStyle(PelorusTheme.subtle).lineLimit(1).frame(height: 20)
            HStack(spacing: 8) {
                if local {
                    Button(bot.species == .octopus ? "额度与日志" : "整理相册") { act(.tool) }.buttonStyle(.studioSoft)
                } else {
                    Button { act(.start) } label: { Label("现在开始", systemImage: "play.fill") }.buttonStyle(.studioSoft)
                        .disabled(!bot.enabled || run != nil)
                    Button("设置") { act(.edit) }.buttonStyle(.studioSoft)
                }
                Spacer()
                Menu {
                    Button(pinned ? "取消置顶" : "置顶") { act(.pin) }
                    Button("移到分组…") { act(.folder) }
                    Divider()
                    if !local {
                        if bot.inBackground { Button("开始，并看着它做") { act(.watch) }.disabled(!bot.enabled) }
                        Button("快速检查一次") { act(.check) }.disabled(!bot.enabled)
                        Divider()
                        Button("它记住了什么") { act(.memory) }
                        Button("可以把事交给谁") { act(.team) }
                        Divider()
                    }
                    Button("删除…", role: .destructive) { act(.delete) }
                } label: { Image(systemName: "ellipsis.circle").foregroundStyle(PelorusTheme.subtle) }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).tint(PelorusTheme.ink).fixedSize().accessibilityLabel(Text("更多 Bot 操作"))
            }
        }
        .padding(18).pelorusCard()
    }

    private var color: Color {
        if asks { return PelorusTheme.amber }
        if run?.status == .running { return PelorusTheme.live }
        return bot.enabled ? PelorusTheme.accent.opacity(0.55) : PelorusTheme.tertiary.opacity(0.5)
    }

    private var state: Text {
        if asks { return Text("\(requestCount) 件事在等你") }
        if run?.status == .running { return Text("正在干活") }
        if let queue { return Text(queue) }
        guard bot.enabled else { return Text("正在休息") }
        if let localNote { return Text(verbatim: localNote) }
        if bot.scheduleKind != .manual, let next = bot.nextRunAt, next > Date() { return Text("下次：\(PlainTime.day(next))") }
        if !inbound.isEmpty { return Text("有人找它时开始") }
        return Text(bot.scheduleKind == .manual ? "等你叫它" : "待命")
    }

    /// When, where and with what, in one quiet line.
    private var details: some View {
        HStack(spacing: 12) {
            if local {
                LocalBadge()
                if let member { Label { Text(member.rhythm) } icon: { Image(systemName: "clock") } }
            } else {
                if bot.scheduleKind != .manual { Label { Text(verbatim: PlainTime.schedule(bot)) } icon: { Image(systemName: "clock") } }
                if let project { Label { Text(verbatim: project) } icon: { Image(systemName: "folder") } }
                Label { Text(verbatim: bot.runner.displayName) } icon: { Image(systemName: "cpu") }
                if !bot.connectors.isEmpty {
                    Label { Text(verbatim: Set(bot.connectors.map { PlainTime.service($0.kind.rawValue) }).sorted().joined(separator: ", ")) } icon: { Image(systemName: "link") }
                        .help(Text(verbatim: bot.connectors.map { PlainTime.service($0.kind.rawValue) + " · " + ($0.isOutbound ? URL(string: $0.target)?.host ?? "" : $0.target) }.joined(separator: "\n")))
                }
            }
        }
    }
}

/// One run in a list: who, how it went, what it says and what can be done.
struct BotRunRow<Actions: View>: View {
    let name: String
    let source: String?
    let run: BotRunRecord
    let queue: LocalizedStringKey?
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            sign.frame(width: 20, height: 20)
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    title.lineLimit(1)
                    Spacer(minLength: 8)
                    Text(run.finishedAt ?? run.startedAt, format: .relative(presentation: .named)).font(.caption).foregroundStyle(PelorusTheme.subtle)
                }
                RunText(text: run.summary)
                HStack(spacing: 12) {
                    Text(verbatim: PlainTime.reason(run.triggerReason)).lineLimit(1)
                    if let source { Text("\(source) 交来的") }
                    if run.changedFileCount > 0 {
                        (Text("改了 \(run.changedFileCount) 个文件") + Text(verbatim: "  +\(run.additions)").foregroundStyle(PelorusTheme.live)
                            + Text(verbatim: " −\(run.deletions)").foregroundStyle(PelorusTheme.danger)).monospacedDigit()
                            .help(Text(verbatim: run.branch ?? ""))
                    }
                    Spacer(minLength: 8)
                    HStack(spacing: 8) { actions() }.buttonStyle(.studioSoft).controlSize(.small)
                }.font(.caption).foregroundStyle(PelorusTheme.subtle)
            }
        }.padding(16)
    }

    @ViewBuilder private var sign: some View {
        switch run.status {
        case .running: ProgressView().controlSize(.small)
        case .queued, .needsUser: Image(systemName: "clock").foregroundStyle(PelorusTheme.subtle)
        case .completed: Image(systemName: "checkmark.circle.fill").foregroundStyle(PelorusTheme.live)
        case .failed: Image(systemName: "exclamationmark.circle.fill").foregroundStyle(PelorusTheme.danger)
        case .cancelled: Image(systemName: "minus.circle").foregroundStyle(PelorusTheme.tertiary)
        }
    }

    private var title: Text {
        let who = Text(verbatim: name).fontWeight(.semibold) + Text(verbatim: "  ")
        let how: Text
        switch run.status {
        case .running: how = Text("正在干活")
        case .queued: how = queue.map { Text($0) } ?? Text("排队中")
        case .needsUser: how = Text("在等你决定")
        case .completed: how = Text("做完了")
        case .failed: how = Text("没有做成")
        case .cancelled: how = Text("已停止")
        }
        return who + how.foregroundStyle(run.status == .failed ? PelorusTheme.danger : PelorusTheme.subtle)
    }
}

/// A place work can come from.
struct SourceTile: View {
    let icon: String
    let name: LocalizedStringKey
    let detail: Text
    var live = false
    var problem = false
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 13) {
                Image(systemName: icon).font(.system(size: 15, weight: .medium)).foregroundStyle(PelorusTheme.accentText)
                    .frame(width: 36, height: 36).background(PelorusTheme.navSelected, in: RoundedRectangle(cornerRadius: 10)).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(name).fontWeight(.semibold)
                        if live { StatusDot(color: PelorusTheme.live, size: 7) }
                    }
                    detail.font(.callout).foregroundStyle(problem ? PelorusTheme.danger : PelorusTheme.subtle).multilineTextAlignment(.leading).lineLimit(2)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(PelorusTheme.tertiary).accessibilityHidden(true)
            }
            .padding(15).frame(maxWidth: .infinity, minHeight: 80)
            .background(hover ? PelorusTheme.surfaceRaised : PelorusTheme.surface, in: RoundedRectangle(cornerRadius: Radius.card))
            .overlay(RoundedRectangle(cornerRadius: Radius.card).stroke(hover ? PelorusTheme.borderStrong : PelorusTheme.border))
            .contentShape(Rectangle())
        }.buttonStyle(.plain).onHover { hover = $0 }
    }
}
