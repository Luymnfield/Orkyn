import SwiftUI

// 修图 / 绘图 / 视频 / 音乐页共用的界面零件: 画布、空状态、浮动操作条、折叠的模型选择、固定在底部的主按钮区

extension PelorusTheme {
    /// Neutral backdrop for judging photos and clips. It carries no hue in either appearance.
    static let stage = adaptive(0xEEEFF1, 0x161718)
}

/// 看图、看片的画布: 跟随浅色 / 深色外观的中性灰
struct StudioCanvas<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        ZStack {
            PelorusTheme.stage
            content
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// 画布上的空状态
struct CanvasEmpty<Extra: View>: View {
    let icon: String
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey
    @ViewBuilder var extra: Extra

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: icon).font(.system(size: 26, weight: .regular)).foregroundStyle(PelorusTheme.accentText)
                .frame(width: 64, height: 64)
                .background(PelorusTheme.navSelected, in: RoundedRectangle(cornerRadius: 18))
            Text(title).font(TypeScale.title).foregroundStyle(PelorusTheme.ink)
            Text(subtitle).font(.callout).foregroundStyle(PelorusTheme.subtle).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            extra.padding(.top, 6)
        }
        .padding(32)
        .frame(maxWidth: 480)
    }
}

/// 空状态下面的示例提示词
struct ExampleChip: View {
    let text: Text
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            text.font(.callout).lineLimit(1).foregroundStyle(hover ? PelorusTheme.accentText : PelorusTheme.subtle)
                .padding(.horizontal, 14).padding(.vertical, 7)
                .background(PelorusTheme.surface, in: Capsule())
                .overlay(Capsule(style: .circular).strokeBorder(hover ? PelorusTheme.accent.opacity(0.4) : PelorusTheme.border))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain).onHover { hover = $0 }
    }
}

/// 浮在作品下面的一条操作按钮
struct FloatingBar<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        HStack(spacing: 2) { content }
            .buttonStyle(FloatingBarButton())
            .floatingCapsule()
    }
}

extension View {
    func floatingCapsule() -> some View {
        padding(4)
            .background(PelorusTheme.surfaceRaised, in: Capsule())
            .overlay(Capsule(style: .circular).strokeBorder(PelorusTheme.border))
            .shadow(color: .black.opacity(0.08), radius: 10, y: 3)
    }

    /// Filled box for text fields, matching the composer.
    func studioField() -> some View {
        textFieldStyle(.plain)
            .padding(.horizontal, 11).padding(.vertical, 8)
            .background(PelorusTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(PelorusTheme.border))
    }
}

struct FloatingBarButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.caption)
            .labelStyle(.titleAndIcon)
            .padding(.horizontal, 12).padding(.vertical, 5)
            .foregroundStyle(configuration.isPressed ? PelorusTheme.accentText : PelorusTheme.ink)
            .background(configuration.isPressed ? PelorusTheme.navSelected : .clear, in: Capsule())
            .contentShape(Capsule())
    }
}

/// Secondary action: a soft filled pill instead of the system bezel.
struct StudioSoftButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @Environment(\.controlSize) private var size

    func makeBody(configuration: Configuration) -> some View {
        let small = size == .small || size == .mini
        let large = size == .large || size == .extraLarge
        configuration.label
            .font(small ? .caption.weight(.medium) : .callout.weight(.medium))
            .lineLimit(1)
            .padding(.horizontal, small ? 9 : large ? 14 : 12)
            .padding(.vertical, small ? 4 : large ? 9 : 6)
            .foregroundStyle(!enabled ? PelorusTheme.disabledText : configuration.role == .destructive ? PelorusTheme.danger : PelorusTheme.ink)
            .background(PelorusTheme.ink.opacity(configuration.isPressed ? 0.12 : enabled ? 0.06 : 0.035), in: RoundedRectangle(cornerRadius: 8))
            .contentShape(RoundedRectangle(cornerRadius: 8))
    }
}

extension ButtonStyle where Self == StudioSoftButtonStyle {
    static var studioSoft: StudioSoftButtonStyle { StudioSoftButtonStyle() }
}

/// A calm one-line input instead of the system bezel. The border shows where the keyboard is.
private struct SoftField: ViewModifier {
    @FocusState private var focused: Bool
    @Environment(\.isEnabled) private var enabled

    func body(content: Content) -> some View {
        content.textFieldStyle(.plain).focused($focused)
            .padding(.horizontal, 9).padding(.vertical, 5)
            .background(enabled ? PelorusTheme.surface : PelorusTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(focused ? PelorusTheme.accent : PelorusTheme.border))
    }
}

extension View {
    func softField() -> some View { modifier(SoftField()) }
}

/// Label on the left, small switch on the right.
struct StudioToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 8) {
            configuration.label
            Spacer(minLength: 8)
            Toggle(isOn: configuration.$isOn) { configuration.label }
                .labelsHidden().toggleStyle(.switch).controlSize(.mini)
        }
    }
}

extension ToggleStyle where Self == StudioToggleStyle {
    static var studio: StudioToggleStyle { StudioToggleStyle() }
}

/// Pill tabs, as in the sidebar's mode switch.
struct SoftTabs<Value: Hashable>: View {
    let items: [(value: Value, title: LocalizedStringKey)]
    @Binding var selection: Value
    var fill = true

    var body: some View {
        HStack(spacing: 2) {
            ForEach(items, id: \.value) { item in
                let on = item.value == selection
                Button { selection = item.value } label: {
                    Text(item.title)
                        .font(.callout.weight(on ? .semibold : .regular))
                        .lineLimit(1).minimumScaleFactor(0.7)
                        .foregroundStyle(on ? PelorusTheme.accentText : PelorusTheme.subtle)
                        .padding(.horizontal, fill ? 4 : 14).padding(.vertical, 5)
                        .frame(maxWidth: fill ? .infinity : nil)
                        .background(on ? PelorusTheme.surface : .clear, in: RoundedRectangle(cornerRadius: 7))
                        .shadow(color: .black.opacity(on ? 0.06 : 0), radius: 2, y: 1)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain).focusEffectDisabled()
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(3)
        .background(PelorusTheme.ink.opacity(0.055), in: RoundedRectangle(cornerRadius: 10))
    }
}

/// A setting with a menu: title on the left, the current value on the right.
struct StudioSelect<Value: Hashable>: View {
    let title: LocalizedStringKey
    @Binding var selection: Value
    let options: [(value: Value, title: LocalizedStringKey)]

    var body: some View {
        HStack(spacing: 8) {
            Text(title).lineLimit(1).layoutPriority(1)
            Spacer(minLength: 8)
            Menu {
                Picker(title, selection: $selection) {
                    ForEach(options, id: \.value) { Text($0.title).tag($0.value) }
                }
                .pickerStyle(.inline).labelsHidden()
            } label: {
                HStack(spacing: 6) {
                    if let current = options.first(where: { $0.value == selection }) { Text(current.title).lineLimit(1) }
                    Image(systemName: "chevron.up.chevron.down").font(.system(size: 9, weight: .medium)).foregroundStyle(PelorusTheme.subtle).accessibilityHidden(true)
                }
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(PelorusTheme.ink.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                .contentShape(RoundedRectangle(cornerRadius: 8))
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel(Text(title))
            .accessibilityValue(options.first { $0.value == selection }.map { Text($0.title) } ?? Text(verbatim: ""))
        }
    }
}

/// Scrolling page of cards, for tools that are lists of settings.
struct StudioPage<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) { content }
                .frame(maxWidth: 780)
                .frame(maxWidth: .infinity)
                .padding(24)
        }
        .buttonStyle(.studioSoft)
        .background(PelorusTheme.canvas)
    }
}

/// 生成中的进度 (画布上)
struct CanvasProgress: View {
    let value: Double?
    let stage: String
    let detail: Text?
    let stop: () -> Void
    var body: some View {
        VStack(spacing: 16) {
            ProgressView(value: value).frame(width: 320).tint(Color.toolula)
            Text(stage).font(TypeScale.section).foregroundStyle(PelorusTheme.ink)
            if let detail { detail.font(.callout).foregroundStyle(PelorusTheme.subtle).monospacedDigit() }
            Button("停止", action: stop).buttonStyle(.studioSoft)
        }
    }
}

/// 模型: 平时只显示当前用的是哪个, 点开再换
struct ModelDisclosure<Picker: View>: View {
    let name: String
    let ready: Bool
    @Binding var open: Bool
    @ViewBuilder var picker: Picker

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { withAnimation(.easeOut(duration: 0.15)) { open.toggle() } } label: {
                HStack(spacing: 6) {
                    Circle().fill(ready ? PelorusTheme.live : PelorusTheme.amber).frame(width: 7, height: 7)
                    Text(verbatim: name).font(.callout.weight(.medium)).lineLimit(1)
                    if !ready { Text("需要下载").font(.caption2).foregroundStyle(PelorusTheme.amber) }
                    Spacer()
                    Text(open ? "收起" : "更换").font(.caption).foregroundStyle(.secondary)
                    Image(systemName: open ? "chevron.up" : "chevron.down").font(.caption2).foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if open { picker }
        }
    }
}

/// 右边设置区: 上面可以滚动的卡片, 下面固定的主按钮区
struct SettingsColumn<Cards: View, Footer: View>: View {
    @ViewBuilder var cards: Cards
    @ViewBuilder var footer: Footer
    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) { cards }.padding(12)
            }
            FineRule()
            VStack(alignment: .leading, spacing: 8) { footer }
                .padding(14)
        }
        .toggleStyle(.studio)
        .buttonStyle(.studioSoft)
        .background(PelorusTheme.canvas)
    }
}

/// 提示词输入框
struct PromptEditor: View {
    @Binding var text: String
    var height: CGFloat = 110
    var skills = false
    @FocusState private var focused: Bool

    var body: some View {
        editor.offersSkills(skills, text: $text, focused: focused)
    }

    private var editor: some View {
        TextEditor(text: $text)
            .font(.body).lineSpacing(2).frame(height: height)
            .scrollContentBackground(.hidden).padding(.horizontal, 5).padding(.vertical, 8)
            .background(PelorusTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(focused ? PelorusTheme.accent.opacity(0.55) : PelorusTheme.border))
            .focused($focused)
    }
}

/// The same editor can occupy the whole studio, a workspace tab, or a narrow split pane.
struct StudioWorkspace<History: View, Preview: View, Settings: View>: View {
    let hasHistory: Bool
    let historyWidth: CGFloat
    var settingsWidth: CGFloat = 340
    @ViewBuilder var history: History
    @ViewBuilder var preview: Preview
    @ViewBuilder var settings: Settings
    @State private var historyOpen = false
    @State private var settingsOpen = false

    var body: some View {
        GeometryReader { proxy in
            let layout = WorkspaceLayout.studio(width: proxy.size.width, history: hasHistory,
                                                historyWidth: historyWidth, settingsWidth: settingsWidth)
            VStack(spacing: 0) {
                if layout.historyDrawer || layout.settingsDrawer {
                    HStack {
                        if layout.historyDrawer {
                            Button { historyOpen.toggle() } label: {
                                Label("素材记录", systemImage: "photo.stack")
                            }
                            .popover(isPresented: $historyOpen) {
                                history.frame(width: max(180, historyWidth), height: 390)
                            }
                        }
                        Spacer()
                        if layout.settingsDrawer {
                            Button { settingsOpen.toggle() } label: {
                                Label("参数设置", systemImage: "slider.horizontal.3")
                            }
                            .popover(isPresented: $settingsOpen) {
                                settings.frame(width: settingsWidth, height: 520)
                            }
                        }
                    }
                    .buttonStyle(.borderless)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    FineRule()
                }
                HStack(spacing: 0) {
                    if hasHistory && !layout.historyDrawer {
                        history.frame(width: historyWidth)
                        PelorusTheme.border.frame(width: 1)
                    }
                    preview.frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity).clipped()
                    if !layout.settingsDrawer {
                        PelorusTheme.border.frame(width: 1)
                        settings.frame(width: settingsWidth)
                    }
                }
            }
        }
    }
}


/// Titled group inside the photo inspector.
struct StudioGroup<Content: View, Header: View>: View {
    @ViewBuilder var content: Content
    @ViewBuilder var label: Header

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            label.font(.subheadline.weight(.semibold))
            content
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(PelorusTheme.surface, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(PelorusTheme.border))
    }
}
