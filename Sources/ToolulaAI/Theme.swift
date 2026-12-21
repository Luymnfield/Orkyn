import AppKit
import SwiftUI

/// Salt & Ink. Warm paper surfaces, near-black ink, and one indigo reserved for focus and actions.
enum PelorusTheme {
    static func adaptive(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let rgb = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(rgb >> 16) / 255,
                           green: CGFloat((rgb >> 8) & 0xFF) / 255,
                           blue: CGFloat(rgb & 0xFF) / 255,
                           alpha: 1)
        })
    }

    // Dark surfaces step up in lightness so cards separate from the canvas without heavy borders.
    static var canvas: Color { PluginThemes.shared.adaptive("--background", 0xF7F5F0, 0x171614) }
    static var sidebar: Color { PluginThemes.shared.adaptive("--sidebar", 0xEEEAE2, 0x11100E) }
    static var surface: Color { PluginThemes.shared.adaptive("--card", 0xFFFDF9, 0x22201D) }
    static var surfaceMuted: Color { PluginThemes.shared.adaptive("--muted", 0xF0ECE4, 0x1C1A18) }
    static var surfaceRaised: Color { PluginThemes.shared.adaptive("--popover", 0xFFFDF9, 0x2A2723) }
    static var navSelected: Color { PluginThemes.shared.adaptive("--accent", 0xE2E5EE, 0x262C3A) }
    static var userBubble: Color { PluginThemes.shared.adaptive("--secondary", 0xECE8DF, 0x2A2723) }

    static var ink: Color { PluginThemes.shared.adaptive("--foreground", 0x1F1D19, 0xEDE8DE) }
    static var subtle: Color { PluginThemes.shared.adaptive("--muted-foreground", 0x6A6459, 0xA49D90) }
    /// Hints, timestamps and examples. Still readable, clearly below body text.
    static var tertiary: Color { PluginThemes.shared.adaptive("--muted-foreground", 0x756E62, 0x8A8377) }
    static var graphite: Color { ink }
    static var border: Color { ink.opacity(0.11) }
    static var borderStrong: Color { ink.opacity(0.21) }

    /// Reserved for primary actions, the current selection and keyboard focus. Information uses ink or subtle.
    static var accent: Color { PluginThemes.shared.adaptive("--primary", 0x2D4A80, 0x9FB5E6) }
    static var accentText: Color { PluginThemes.shared.adaptive("--primary", 0x2D4A80, 0x9FB5E6) }
    static var onAccent: Color { PluginThemes.shared.adaptive("--primary-foreground", 0xFFFDF9, 0x141312) }
    static let disabledFill = adaptive(0xE8E4DB, 0x2C2925)
    static let disabledText = adaptive(0xA39C90, 0x6A645B)

    // Status language: live = running or succeeded, amber = waiting or needs you, danger = failed or destructive.
    static let live = adaptive(0x3D7A4E, 0x8CC79A)
    static let amber = adaptive(0x8C5A10, 0xE0B46C)
    static let danger = adaptive(0xB23A32, 0xEE8A80)
    static let removedLine = danger
    static var sendFill: Color { ink }
    static var sendForeground: Color { canvas }

    /// Headings snap to the type scale. Page titles use the serif display face; smaller headings stay sans.
    static func editorialFont(size: CGFloat, weight: Font.Weight = .medium) -> Font {
        if size >= 24 { return TypeScale.display }
        return .system(size: size >= 18 ? 20 : 15, weight: weight == .regular ? .medium : weight)
    }

    /// Resolves the Orkyn squircle icon reliably both inside `.app` bundles and raw `swift run` builds.
    static let appIcon: NSImage = {
        let candidates = [
            Bundle.main.url(forResource: "pelorus_icon", withExtension: "png"),
            Bundle.main.url(forResource: "toolula_ai_icon", withExtension: "png"),
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Resources/pelorus_icon.png"),
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Resources/toolula_ai_icon.png")
        ].compactMap { $0 }
        for url in candidates {
            if let img = NSImage(contentsOf: url) { return img }
        }
        return NSApp.applicationIconImage
    }()
}

extension Color {
    static var toolula: Color { PelorusTheme.accent }
}

/// One spacing scale. Values outside it should be rare and deliberate.
enum Space {
    static let xxs: CGFloat = 2, xs: CGFloat = 4, s: CGFloat = 8, m: CGFloat = 12
    static let l: CGFloat = 16, xl: CGFloat = 24, xxl: CGFloat = 32
}

enum Radius {
    static let control: CGFloat = 6, card: CGFloat = 10, panel: CGFloat = 14
}

/// System sans for UI. Serif (New York, Songti for CJK) only for greetings and page titles, like ink on paper.
enum TypeScale {
    static let greeting = Font.system(size: 30, weight: .regular, design: .serif)
    static let display = Font.system(size: 26, weight: .medium, design: .serif)
    static let title = Font.system(size: 20, weight: .semibold)
    static let section = Font.system(size: 15, weight: .semibold)
    static let body = Font.system(size: 13)
    static let caption = Font.system(size: 11)
}

/// Prominent action with a disabled state that never looks clickable.
struct PelorusPrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @Environment(\.controlSize) private var size

    func makeBody(configuration: Configuration) -> some View {
        let compact = size == .small || size == .mini
        let large = size == .large || size == .extraLarge
        configuration.label
            .font(compact ? .callout.weight(.medium) : .body.weight(.medium))
            .padding(.horizontal, compact ? 10 : large ? 18 : 14)
            .padding(.vertical, compact ? 4 : large ? 9 : 6)
            .foregroundStyle(enabled ? PelorusTheme.onAccent : PelorusTheme.disabledText)
            .background(enabled ? PelorusTheme.accent : PelorusTheme.disabledFill,
                        in: RoundedRectangle(cornerRadius: Radius.control))
            .opacity(configuration.isPressed ? 0.82 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
            .contentShape(RoundedRectangle(cornerRadius: Radius.control))
    }
}

extension ButtonStyle where Self == PelorusPrimaryButtonStyle {
    static var pelorusPrimary: PelorusPrimaryButtonStyle { PelorusPrimaryButtonStyle() }
}

/// Clean rounded card styling used across Inspector, Home, and Studio views.
struct PelorusCardModifier: ViewModifier {
    var elevated: Bool = false
    var cornerRadius: CGFloat = Radius.card

    func body(content: Content) -> some View {
        content
            .background(elevated ? PelorusTheme.surface : PelorusTheme.surfaceMuted.opacity(0.65), in: RoundedRectangle(cornerRadius: cornerRadius))
            .overlay(RoundedRectangle(cornerRadius: cornerRadius).stroke(PelorusTheme.border))
    }
}

extension View {
    func pelorusCard(elevated: Bool = true, cornerRadius: CGFloat = Radius.card) -> some View {
        modifier(PelorusCardModifier(elevated: elevated, cornerRadius: cornerRadius))
    }
}

/// Crisp brand badge showing the Orkyn whale icon sized safely for both regular SwiftUI views and AppKit Menu labels.
struct PelorusMark: View {
    var size: CGFloat = 20

    var body: some View {
        Image(nsImage: Self.sizedIcon(size))
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fit)
            .frame(width: size, height: size)
    }

    private static func sizedIcon(_ pointSize: CGFloat) -> NSImage {
        let base = PelorusTheme.appIcon
        let copy = NSImage(size: NSSize(width: pointSize, height: pointSize))
        copy.lockFocus()
        NSGraphicsContext.current?.imageInterpolation = .high
        base.draw(in: NSRect(x: 0, y: 0, width: pointSize, height: pointSize),
                  from: NSRect(origin: .zero, size: base.size),
                  operation: .copy,
                  fraction: 1.0)
        copy.unlockFocus()
        return copy
    }
}


/// Sheets grow with their content and only scroll once they reach their height limit.
struct AdaptiveScroll<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        ViewThatFits(in: .vertical) {
            content
            ScrollView { content }
        }
    }
}

/// Light close control for sheet headers. Escape still closes and no focus ring is drawn.
struct SheetCloseButton: View {
    @Environment(\.dismiss) private var dismiss
    @State private var hovering = false

    var body: some View {
        Button { dismiss() } label: {
            Image(systemName: "xmark")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(PelorusTheme.subtle)
                .frame(width: 24, height: 24)
                .background(PelorusTheme.ink.opacity(hovering ? 0.08 : 0), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .keyboardShortcut(.cancelAction)
        .onHover { hovering = $0 }
        .help(Text("关闭"))
        .accessibilityLabel(Text("关闭"))
    }
}


/// Status dot. Running states breathe slowly; nothing blinks, and Reduce Motion stops the animation.
struct StatusDot: View {
    let color: Color
    var size: CGFloat = 7
    var pulsing = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dim = false

    var body: some View {
        Circle().fill(color).frame(width: size, height: size)
            .opacity(pulsing && !reduceMotion && dim ? 0.35 : 1)
            .onAppear { update() }
            .onChange(of: pulsing) { _, _ in update() }
    }

    private func update() {
        guard pulsing, !reduceMotion else { dim = false; return }
        withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) { dim = true }
    }
}

/// Placeholder rows shaped like the content that is loading.
struct SkeletonRows: View {
    var count = 4
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dim = false

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            ForEach(0..<count, id: \.self) { i in
                VStack(alignment: .leading, spacing: Space.xs) {
                    RoundedRectangle(cornerRadius: 3).frame(width: [220, 280, 180, 250][i % 4], height: 11)
                    RoundedRectangle(cornerRadius: 3).frame(maxWidth: .infinity).frame(height: 9)
                    RoundedRectangle(cornerRadius: 3).frame(width: [160, 120, 200, 140][i % 4], height: 9)
                }
            }
        }
        .foregroundStyle(PelorusTheme.ink.opacity(0.07))
        .opacity(dim ? 0.55 : 1)
        .padding(Space.l)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) { dim = true }
        }
        .accessibilityLabel(Text("正在加载"))
    }
}
