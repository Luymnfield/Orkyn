import AppKit
import SwiftUI

/// Salt & Ink. Neutral surfaces, near-black ink, and deep teal reserved for focus and actions.
enum PelorusTheme {
    private nonisolated(unsafe) static var made: [UInt64: Color] = [:]
    private static let lock = NSLock()

    /// The same object for the same pair. Two dynamic colours are never equal, so a new one on each
    /// access made SwiftUI lay out and draw every text again whenever anything changed.
    static func adaptive(_ light: UInt32, _ dark: UInt32) -> Color {
        let pair = UInt64(light) << 32 | UInt64(dark)
        return lock.withLock {
            if let known = made[pair] { return known }
            let color = make(light, dark)
            made[pair] = color
            return color
        }
    }

    private static func make(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let rgb = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(rgb >> 16) / 255,
                           green: CGFloat((rgb >> 8) & 0xFF) / 255,
                           blue: CGFloat(rgb & 0xFF) / 255,
                           alpha: 1)
        })
    }

    // Dark surfaces step up in lightness so cards separate from the canvas without heavy borders.
    static var canvas: Color { PluginThemes.shared.adaptive("--background", 0xFBFCFD, 0x191C20) }
    static var sidebar: Color { PluginThemes.shared.adaptive("--sidebar", 0xF3F5F6, 0x14171A) }
    static var surface: Color { PluginThemes.shared.adaptive("--card", 0xFFFFFF, 0x24272B) }
    static var surfaceMuted: Color { PluginThemes.shared.adaptive("--muted", 0xF4F5F6, 0x202327) }
    static var surfaceRaised: Color { PluginThemes.shared.adaptive("--popover", 0xFFFFFF, 0x303439) }
    static var navSelected: Color { PluginThemes.shared.adaptive("--accent", OrkynAccent.current.selection, OrkynAccent.current.darkSelection) }
    static var userBubble: Color { PluginThemes.shared.adaptive("--secondary", 0xEFF3F5, 0x303439) }

    static var ink: Color { PluginThemes.shared.adaptive("--foreground", 0x202327, 0xF3F4F5) }
    static var subtle: Color { PluginThemes.shared.adaptive("--muted-foreground", 0x62686F, 0xADB4BA) }
    /// Hints, timestamps and examples. Still readable, clearly below body text.
    static var tertiary: Color { PluginThemes.shared.adaptive("--muted-foreground", 0x696F76, 0x969EA6) }
    static var graphite: Color { ink }
    static var border: Color { ink.opacity(0.11) }
    static var borderStrong: Color { ink.opacity(0.21) }

    /// Reserved for primary actions, the current selection and keyboard focus. Information uses ink or subtle.
    static var accent: Color { PluginThemes.shared.adaptive("--primary", OrkynAccent.current.light, OrkynAccent.current.dark) }
    static var accentText: Color { accent }
    static var onAccent: Color { PluginThemes.shared.adaptive("--primary-foreground", 0xFFFFFF, 0x141312) }
    static let disabledFill = adaptive(0xE9ECEF, 0x2C3034)
    static let disabledText = adaptive(0x8B929A, 0x747C84)

    // Status language: live = running or succeeded, amber = waiting or needs you, danger = failed or destructive.
    static let live = adaptive(0x3D7A4E, 0x8CC79A)
    static let amber = adaptive(0x8C5A10, 0xE0B46C)
    static let danger = adaptive(0xB23A32, 0xEE8A80)
    static let removedLine = danger
    /// Merged pull requests, as on GitHub.
    static let merged = adaptive(0x7647B8, 0xB99AF0)
    static var sendFill: Color { accent }
    static var sendForeground: Color { onAccent }

    /// Headings snap to the type scale. Use system type across all languages.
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

/// System sans for UI.
enum TypeScale {
    static let greeting = Font.system(size: 29, weight: .semibold)
    static let display = Font.system(size: 25, weight: .semibold)
    static let title = Font.system(size: 20, weight: .semibold)
    static let section = Font.system(size: 16, weight: .semibold)
    static let body = Font.base
    static let caption = Font.small
}

/// Text sizes of the whole app. The system's own styles go down to 10 points on the Mac, which is hard to read, above all in Chinese.
extension Font {
    /// Badges and side notes. Nothing that has to be read is smaller.
    static let tiny = Font.system(size: 11)
    /// Dates, hints and details below a title.
    static let small = Font.system(size: 12)
    /// Lists, buttons and explanations.
    static let note = Font.system(size: 13)
    /// Ordinary text.
    static let base = Font.system(size: 14)
    static let heading = Font.system(size: 14, weight: .semibold)
}

/// Prominent action with a disabled state that never looks clickable.
struct PelorusPrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @Environment(\.controlSize) private var size

    func makeBody(configuration: Configuration) -> some View {
        let compact = size == .small || size == .mini
        let large = size == .large || size == .extraLarge
        configuration.label
            .font(compact ? .note.weight(.medium) : .base.weight(.medium))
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

/// Shared identity for session rows, usage, model selection and account settings.
struct ProviderMark: View {
    private static let cliMarks: [String: (String, Color)] = [
        "opencode": ("curlybraces", PelorusTheme.ink), "github copilot": ("airplane", .purple), "grok": ("bolt.fill", PelorusTheme.ink),
        "muse code": ("infinity", .blue)
    ]
    private static let apiMarks: [String: (String, Color)] = [
        "qwen": ("hexagon.fill", .indigo), "kimi": ("moon.stars.fill", .blue),
        "zhipu glm": ("square.stack.3d.up.fill", .blue), "z.ai glm": ("square.stack.3d.up.fill", .indigo),
        "minimax": ("waveform", .pink), "meta muse": ("infinity", .blue), "siliconflow": ("point.3.connected.trianglepath.dotted", .purple),
        "together ai": ("circle.grid.2x2.fill", .teal), "fireworks ai": ("sparkles", .orange)
    ]
    let name: String
    var size: CGFloat = 18

    var body: some View {
        let key = name.lowercased()
        Group {
            if key.contains("claude") || key.contains("anthropic") {
                Canvas { context, bounds in
                    context.translateBy(x: bounds.width / 2, y: bounds.height / 2)
                    for i in 0..<13 {
                        context.rotate(by: .degrees(360 / 13.0))
                        let length = size * (i % 3 == 0 ? 0.41 : 0.49)
                        let ray = CGRect(x: -size * 0.044, y: -length, width: size * 0.088, height: length)
                        context.fill(Path(roundedRect: ray, cornerRadius: size * 0.032), with: .color(PelorusTheme.adaptive(0xD6653F, 0xFF986E)))
                    }
                }
            } else if key.contains("codex") || key.contains("openai") {
                ZStack {
                    RoundedRectangle(cornerRadius: size * 0.31).fill(PelorusTheme.ink)
                    Image(systemName: "chevron.right").font(.system(size: size * 0.51, weight: .bold))
                        .offset(x: -size * 0.11)
                    Capsule().frame(width: size * 0.24, height: size * 0.08)
                        .offset(x: size * 0.17, y: size * 0.18)
                }.foregroundStyle(PelorusTheme.canvas)
            } else if key.contains("gemini") || key.contains("google") {
                Image(systemName: "sparkle").resizable().scaledToFit()
                    .foregroundStyle(LinearGradient(colors: [.pink, .indigo, .cyan], startPoint: .topTrailing, endPoint: .bottomLeading))
            } else if let mark = Self.apiMarks[key.components(separatedBy: " · ")[0]] {
                Image(systemName: mark.0).resizable().scaledToFit().foregroundStyle(mark.1)
            } else if let symbol = ["deepseek": "water.waves", "openrouter": "arrow.triangle.branch",
                                    "groq": "bolt.horizontal.circle", "mistral": "square.grid.3x3.fill",
                                    "ollama": "desktopcomputer"][key] {
                Image(systemName: symbol).resizable().scaledToFit()
                    .foregroundStyle(key == "mistral" ? Color.orange : key == "deepseek" ? Color.blue : PelorusTheme.ink)
            } else if let mark = Self.cliMarks[key] {
                Image(systemName: mark.0).resizable().scaledToFit().padding(size * 0.05).foregroundStyle(mark.1)
            } else if key.contains("antigravity") {
                Image(systemName: "mountain.2.fill").resizable().scaledToFit().foregroundStyle(.indigo)
            } else {
                Image(systemName: "cloud").resizable().scaledToFit().foregroundStyle(PelorusTheme.accent)
            }
        }
        .frame(width: size, height: size).accessibilityHidden(true)
    }
}

struct SettingsPanel<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 14) { content }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(18)
            .background(PelorusTheme.surface, in: RoundedRectangle(cornerRadius: 15))
            .overlay(RoundedRectangle(cornerRadius: 15).stroke(PelorusTheme.border))
            .shadow(color: .black.opacity(0.025), radius: 3, y: 1)
    }
}

extension View {
    func orkComposer() -> some View {
        background(PelorusTheme.surfaceRaised, in: RoundedRectangle(cornerRadius: 19))
            .overlay(RoundedRectangle(cornerRadius: 19).stroke(PelorusTheme.ink.opacity(0.15)))
            .shadow(color: .black.opacity(0.045), radius: 10, y: 4)
            .shadow(color: PelorusTheme.accent.opacity(0.045), radius: 18, y: 5)
            .shadow(color: .black.opacity(0.025), radius: 2, y: 1)
    }
}

enum OrkynAccent: String, CaseIterable {
    case lagoon, ocean, iris, rose, clay, graphite
    static var current: Self { PluginThemes.shared.accent }

    var palette: (UInt32, UInt32, UInt32, UInt32) {
        switch self {
        case .lagoon: return (0x006F65, 0x72D8C6, 0xDCEFEB, 0x203D3A)
        case .ocean: return (0x205FBC, 0x88BCFF, 0xE0EDFF, 0x213753)
        case .iris: return (0x6844BF, 0xBFA3FF, 0xEDE6FF, 0x392859)
        case .rose: return (0xAC376A, 0xFF9DC5, 0xFCE4EF, 0x4D2436)
        case .clay: return (0xA5461D, 0xFFAE82, 0xFCE9DC, 0x492F22)
        case .graphite: return (0x434A57, 0xCFD6E4, 0xE3E7ED, 0x323944)
        }
    }
    var light: UInt32 { palette.0 }
    var dark: UInt32 { palette.1 }
    var selection: UInt32 { palette.2 }
    var darkSelection: UInt32 { palette.3 }
    var preview: Color { Color(nsColor: PluginThemes.color(light)) }
    var title: LocalizedStringKey {
        switch self {
        case .lagoon: "湖绿"
        case .ocean: "海蓝"
        case .iris: "鸢尾紫"
        case .rose: "玫瑰红"
        case .clay: "陶土橙"
        case .graphite: "石墨灰"
        }
    }
}
