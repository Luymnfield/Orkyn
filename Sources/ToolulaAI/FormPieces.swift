import SwiftUI
import ToolulaCore

/// The parts that the job form and the Bot form share.
protocol FormPage: View {}

extension FormPage {
    func title(_ text: LocalizedStringKey, _ icon: String) -> some View {
        HStack(spacing: 9) {
            Image(systemName: icon).foregroundStyle(PelorusTheme.accentText).frame(width: 18)
            Text(text).font(TypeScale.section)
        }.accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
    }
    func hint(_ text: LocalizedStringKey) -> some View {
        Text(text).font(.callout).foregroundStyle(PelorusTheme.subtle).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
    }
    func row<Value: View>(_ name: LocalizedStringKey, @ViewBuilder _ value: () -> Value) -> some View {
        HStack(spacing: 12) { Text(name); Spacer(minLength: 12); value() }.accessibilityElement(children: .contain)
    }
    func field<Value: View>(_ name: LocalizedStringKey, @ViewBuilder _ value: () -> Value) -> some View {
        VStack(alignment: .leading, spacing: 6) { Text(name).font(.callout).foregroundStyle(PelorusTheme.subtle).accessibilityHidden(true); value() }
    }
    /// The heading of a card that opens and closes.
    func fold(_ text: LocalizedStringKey, _ icon: String, _ open: Binding<Bool>) -> some View {
        Button { withAnimation(.easeOut(duration: 0.15)) { open.wrappedValue.toggle() } } label: {
            HStack {
                title(text, icon)
                Spacer()
                Image(systemName: "chevron.right").rotationEffect(.degrees(open.wrappedValue ? 90 : 0)).foregroundStyle(PelorusTheme.tertiary)
            }.contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityValue(open.wrappedValue ? Text("已展开") : Text("已收起"))
    }
}

/// Several lines of instructions.
struct DutyField: View {
    let name: LocalizedStringKey
    @Binding var text: String
    var example: LocalizedStringKey?
    var skills = false
    @FocusState private var writing: Bool

    var body: some View {
        editor.offersSkills(skills, text: $text, focused: writing)
    }

    private var editor: some View {
        TextEditor(text: $text).font(.body).lineSpacing(3).scrollContentBackground(.hidden).focused($writing)
            .padding(.horizontal, 8).padding(.vertical, 10).frame(height: 150)
            .overlay(alignment: .topLeading) {
                if text.isEmpty, let example {
                    Text(example).foregroundStyle(PelorusTheme.tertiary).lineSpacing(3).padding(.horizontal, 13).padding(.vertical, 10)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .background(PelorusTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(writing ? PelorusTheme.accent : PelorusTheme.border))
            .accessibilityLabel(Text(name))
    }
}

/// One button per day of the week, 1 = Sunday.
struct DayPills: View {
    @Binding var days: Set<Int>

    var body: some View {
        HStack(spacing: 8) {
            ForEach(PlainTime.order, id: \.self) { day in
                let on = days.contains(day)
                Button { if on { days.remove(day) } else { days.insert(day) } } label: {
                    Text(verbatim: Calendar.current.shortStandaloneWeekdaySymbols[day - 1]).font(.callout.weight(on ? .semibold : .regular)).lineLimit(1)
                        .foregroundStyle(on ? PelorusTheme.accentText : PelorusTheme.subtle)
                        .frame(maxWidth: .infinity).frame(height: 34)
                        .background(on ? PelorusTheme.navSelected : PelorusTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: 9))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityAddTraits(on ? .isSelected : [])
            }
        }
    }
}

/// Days and times in words.
enum PlainTime {
    static var order: [Int] { (0..<7).map { (Calendar.current.firstWeekday - 1 + $0) % 7 + 1 } }

    static func days(_ days: Set<Int>) -> String {
        if days.count == 7 { return String(localized: "每天") }
        if days == [2, 3, 4, 5, 6] { return String(localized: "工作日") }
        return order.filter(days.contains).map { Calendar.current.shortStandaloneWeekdaySymbols[$0 - 1] }.formatted(.list(type: .and, width: .narrow))
    }

    static func date(_ minute: Int) -> Date {
        Calendar.current.date(bySettingHour: minute / 60, minute: minute % 60, second: 0, of: Date()) ?? Date()
    }
    static func clock(_ minute: Int) -> String { date(minute).formatted(date: .omitted, time: .shortened) }

    /// A time of day that is stored in minutes, for a DatePicker.
    static func picker(_ minute: Binding<Int>) -> Binding<Date> {
        Binding { date(minute.wrappedValue) } set: {
            let parts = Calendar.current.dateComponents([.hour, .minute], from: $0)
            minute.wrappedValue = (parts.hour ?? 9) * 60 + (parts.minute ?? 0)
        }
    }

    static func every(_ seconds: Int) -> String {
        let length = Duration.seconds(seconds).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide))
        return String(localized: "每隔 \(length)")
    }

    /// The name of a service as people know it.
    static func service(_ kind: String) -> String {
        if let platform = ChatPlatform(rawValue: kind) { return platform.name }
        return kind == "github" ? "GitHub" : kind == "webhook" ? "Webhook" : kind
    }

    /// Why a run started. Names of places and commands stay as they are.
    static func reason(_ trigger: String) -> String {
        switch BotScheduleKind(rawValue: trigger) {
        case .manual: return String(localized: "手动")
        case .interval, .cron, .heartbeat: return String(localized: "定时")
        case nil: break
        }
        if trigger == "retry" { return String(localized: "重试") }
        if trigger == "delegation" { return String(localized: "其他 Bot 交来") }
        let parts = trigger.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return trigger }
        return parts[0] == "connector" ? service(parts[1]) : service(parts[0]) + " · " + parts[1]
    }

    /// "Tomorrow, 2:30".
    static func day(_ date: Date) -> String {
        let format = DateFormatter()
        format.dateStyle = .medium
        format.timeStyle = .short
        format.doesRelativeDateFormatting = true
        return format.string(from: date)
    }

    /// When a Bot works. An unusual Cron expression is shown as it is.
    static func schedule(_ bot: BotRecord) -> String {
        switch bot.scheduleKind {
        case .manual: return String(localized: "手动")
        case .interval: return every(bot.intervalMinutes * 60)
        case .heartbeat: return every(bot.heartbeatSeconds)
        case .cron:
            guard let week = WeeklyTime(cron: bot.cronExpression) else { return bot.cronExpression }
            return days(week.days) + " " + clock(week.minute)
        }
    }
}
