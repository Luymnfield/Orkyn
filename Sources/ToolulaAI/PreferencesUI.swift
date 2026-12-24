import SwiftUI

struct PreferenceList<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(24)
        }
        .toggleStyle(.switch)
        .buttonStyle(QuietButton())
    }
}

struct QuietButton: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.callout.weight(.medium))
            .foregroundStyle(configuration.role == .destructive ? PelorusTheme.danger : PelorusTheme.ink)
            .padding(.horizontal, 11).padding(.vertical, 7)
            .background(PelorusTheme.ink.opacity(configuration.isPressed ? 0.12 : 0.045), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(PelorusTheme.border, lineWidth: 0.65))
            .contentShape(Rectangle()).opacity(enabled ? 1 : 0.46)
    }
}

struct PreferenceGroup<Content: View>: View {
    let title: LocalizedStringKey
    let icon: String
    @ViewBuilder var content: Content

    init(_ title: LocalizedStringKey, _ icon: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.icon = icon
        self.content = content()
    }

    var body: some View {
        SettingsPanel {
            HStack(spacing: 9) {
                Image(systemName: icon).foregroundStyle(PelorusTheme.accentText).frame(width: 18)
                Text(title).font(TypeScale.section)
            }.accessibilityAddTraits(.isHeader)
            content
        }
    }
}

/// The same light line between two panes, in the direction the stack needs.
struct PaneLine: View {
    var body: some View { Divider().hidden().overlay(PelorusTheme.border) }
}

struct FineRule: View {
    var body: some View { PelorusTheme.border.frame(height: 1).accessibilityHidden(true) }
}

struct PreferenceSwitch: View {
    let title: LocalizedStringKey
    let detail: LocalizedStringKey?
    @Binding var value: Bool
    init(_ title: LocalizedStringKey, detail: LocalizedStringKey? = nil, isOn: Binding<Bool>) {
        self.title = title
        self.detail = detail
        _value = isOn
    }

    var body: some View {
        Toggle(isOn: $value) {
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.body.weight(.medium))
                if let detail {
                    Text(detail).font(.callout).foregroundStyle(PelorusTheme.subtle).lineSpacing(2)
                }
            }.fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
        }.toggleStyle(.switch)
    }
}

struct KeyCaps: View {
    let value: String
    var parts: [String] {
        let modifiers = value.prefix { "⌃⇧⌥⌘".contains($0) }
        let rest = String(value.dropFirst(modifiers.count))
        return value.contains("…") ? [value] : modifiers.map(String.init) + (rest.isEmpty ? [] : [rest])
    }
    var body: some View {
        HStack(spacing: 4) {
            ForEach(Array(parts.enumerated()), id: \.offset) { _, part in
                Text(verbatim: part).font(.system(size: 12, weight: .medium, design: .rounded))
                    .padding(.horizontal, 5).frame(minWidth: 24, minHeight: 23)
                    .background(PelorusTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(PelorusTheme.border))
                    .shadow(color: PelorusTheme.ink.opacity(0.13), radius: 0, y: 1)
            }
        }.fixedSize().accessibilityElement(children: .ignore).accessibilityLabel(Text(verbatim: value))
    }
}

/// A scalable landscape for the three appearance previews and the studio tool covers.
struct Coastline: View {
    var hue: Color
    var night = false
    var body: some View {
        Canvas { context, size in
            let w = size.width, h = size.height
            let rect = CGRect(origin: .zero, size: size)
            let sky = night ? [Color(red: 0.07, green: 0.11, blue: 0.22), hue, .indigo] :
                [hue.opacity(0.54), Color.white.opacity(0.82), Color.orange.opacity(0.4)]
            context.fill(Path(rect), with: .linearGradient(Gradient(colors: sky), startPoint: .zero, endPoint: CGPoint(x: w * 0.32, y: h)))
            let r = h * 0.14
            context.fill(Path(ellipseIn: CGRect(x: w * 0.77 - r, y: 0.16*h, width: 2*r, height: 2*r)), with: .color(.white.opacity(0.9)))
            if night {
                for i in 0..<18 {
                    let x = w * CGFloat((i * 37 + 3) % 97) / 100
                    let y = h * CGFloat((i * 17 + 3) % 44) / 100
                    context.fill(Path(ellipseIn: CGRect(x: x, y: y, width: 1.5, height: 1.5)), with: .color(.white.opacity(0.7)))
                }
            }
            for i in 0..<4 {
                var hill = Path()
                let base = CGFloat(i) * 0.13
                hill.move(to: CGPoint(x: 0, y: h * (0.32 + base)))
                hill.addCurve(to: CGPoint(x: w, y: h * (0.39 + base)),
                              control1: CGPoint(x: w * 0.43, y: h * (i.isMultiple(of: 2) ? 0.92 : 0.2) + h * base),
                              control2: CGPoint(x: w * 0.62, y: h * (i.isMultiple(of: 2) ? 0.18 : 0.86) + h * base))
                hill.addLine(to: CGPoint(x: w, y: h))
                hill.addLine(to: CGPoint(x: 0, y: h))
                hill.closeSubpath()
                context.fill(hill, with: .color(hue.opacity(0.45 + CGFloat(i) * 0.12)))
                context.fill(hill, with: .color(.black.opacity((night ? 0.28 : 0) + CGFloat(i) * 0.105)))
            }
        }.background(Color.white).accessibilityHidden(true)
    }
}

struct AppearanceTile: View {
    let mode: AppAppearance
    let selected: Bool
    var body: some View {
        VStack(spacing: 10) {
            ZStack {
                if mode != .dark { miniature(false) }
                if mode != .light {
                    miniature(true).mask(alignment: .trailing) {
                        GeometryReader { geo in
                            Rectangle().frame(width: mode == .system ? geo.size.width / 2 : geo.size.width)
                                .frame(maxWidth: .infinity, alignment: .trailing)
                        }
                    }
                }
            }
            .frame(height: 112).clipShape(RoundedRectangle(cornerRadius: 11))
            .padding(3)
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(selected ? PelorusTheme.accent : .clear, lineWidth: 2))
            HStack(spacing: 6) {
                Image(systemName: selected ? "checkmark.circle.fill" : mode.icon)
                Text(verbatim: mode.title).font(.body.weight(selected ? .semibold : .medium))
            }.foregroundStyle(selected ? PelorusTheme.accentText : PelorusTheme.subtle)
        }.contentShape(Rectangle())
    }

    private func miniature(_ night: Bool) -> some View {
        ZStack {
            Coastline(hue: night ? .indigo : OrkynAccent.current.preview, night: night)
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 2) {
                        ForEach(0..<3) { _ in Circle().frame(width: 3, height: 3) }
                    }.padding(.bottom, 4)
                    ForEach(0..<3) { i in Capsule().frame(width: i == 1 ? 13 : 20, height: 3) }
                }.padding(7).frame(maxHeight: .infinity, alignment: .top)
                VStack(alignment: .leading, spacing: 6) {
                    Capsule().frame(width: 27, height: 4)
                    Capsule().frame(height: 3).opacity(0.5)
                    Capsule().frame(width: 30, height: 3).opacity(0.5)
                    Spacer()
                    Capsule().fill(OrkynAccent.current.preview).frame(width: 20, height: 6)
                }.padding(10).background(night ? Color(white: 0.18) : .white)
            }
            .foregroundStyle(night ? .white.opacity(0.55) : .black.opacity(0.3))
            .frame(maxWidth: 123).frame(height: 69)
            .background(night ? Color(white: 0.1) : Color(white: 0.94), in: RoundedRectangle(cornerRadius: 7))
            .clipShape(RoundedRectangle(cornerRadius: 7))
            .shadow(color: .black.opacity(0.23), radius: 7, y: 4)
            .padding(.horizontal, 15).offset(y: 8)
        }
    }
}
