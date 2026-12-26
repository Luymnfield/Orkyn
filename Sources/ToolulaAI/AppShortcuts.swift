import AppKit
import SwiftUI

/// A key with its modifiers, written the way macOS shows it: "⇧⌘K".
struct KeyChord: Equatable {
    let key: Character
    let modifiers: EventModifiers

    private static let signs: [(String, EventModifiers, NSEvent.ModifierFlags)] = [
        ("⌃", .control, .control), ("⌥", .option, .option), ("⇧", .shift, .shift), ("⌘", .command, .command)
    ]
    private static let named: [Character: KeyEquivalent] = [
        "←": .leftArrow, "→": .rightArrow, "↑": .upArrow, "↓": .downArrow, "↩": .return, "⌫": .delete, "⇥": .tab, "␣": .space
    ]

    init?(_ text: String) {
        var rest = Substring(text), modifiers: EventModifiers = []
        for (sign, modifier, _) in Self.signs where rest.hasPrefix(sign) {
            rest = rest.dropFirst()
            modifiers.insert(modifier)
        }
        guard rest.count == 1, let key = rest.lowercased().first else { return nil }
        self.key = key
        self.modifiers = modifiers
    }

    init?(_ event: NSEvent) {
        let special: [UInt16: Character] = [123: "←", 124: "→", 125: "↓", 126: "↑", 36: "↩", 51: "⌫", 48: "⇥", 49: "␣"]
        // The key itself, without what Shift or Option would make of it.
        guard let key = special[event.keyCode] ?? event.characters(byApplyingModifiers: [])?.lowercased().first,
              special[event.keyCode] != nil || key.isLetter || key.isNumber || key.isPunctuation || key.isSymbol else { return nil }
        self.key = key
        modifiers = Self.signs.reduce(into: []) { if event.modifierFlags.contains($1.2) { $0.insert($1.1) } }
    }

    var text: String { Self.signs.filter { modifiers.contains($0.1) }.map(\.0).joined() + String(key).uppercased() }
    /// Without ⌘ or ⌃ the key would no longer type its own character.
    var usable: Bool { modifiers.contains(.command) || modifiers.contains(.control) }
    var shortcut: KeyboardShortcut { KeyboardShortcut(Self.named[key] ?? KeyEquivalent(key), modifiers: modifiers) }
}

/// Everything in the menus whose keys the user can change.
enum MenuAction: String, CaseIterable, Identifiable {
    case newChat, palette, taskSearch, openFile, searchText, sidebar, inspector
    case fleet, bots, changes, files, terminal, browser, usage
    case reopenChat, approvals, remote, market, resources, guide
    case addPhoto, aiEdit, copyLook, pasteLook, export

    static let groups: [(title: LocalizedStringKey, items: [MenuAction])] = [
        ("常用", [.newChat, .palette, .taskSearch, .openFile, .searchText, .sidebar, .inspector]),
        ("工作台", [.fleet, .bots, .changes, .files, .terminal, .browser, .usage]),
        ("窗口", [.reopenChat, .approvals, .remote, .market, .resources, .guide]),
        ("修图", [.addPhoto, .aiEdit, .copyLook, .pasteLook, .export])
    ]

    var id: String { rawValue }
    var title: String {
        switch self {
        case .newChat: return String(localized: "新对话")
        case .palette: return String(localized: "命令面板")
        case .taskSearch: return String(localized: "搜索任务…")
        case .openFile: return String(localized: "快速打开文件")
        case .searchText: return String(localized: "搜索文件内容")
        case .sidebar: return String(localized: "显示或隐藏左侧边栏")
        case .inspector: return String(localized: "显示或隐藏右侧检查器")
        case .fleet: return String(localized: "多 Agent 分配台")
        case .bots: return String(localized: "岗位与 Bots")
        case .changes: return String(localized: "更改")
        case .files: return String(localized: "文件")
        case .terminal: return String(localized: "终端")
        case .browser: return String(localized: "浏览器")
        case .usage: return String(localized: "模型与内存")
        case .addPhoto: return String(localized: "添加照片…")
        case .aiEdit: return String(localized: "AI 修图")
        case .copyLook: return String(localized: "复制设置")
        case .pasteLook: return String(localized: "粘贴设置")
        case .export: return String(localized: "导出 JPEG…")
        case .reopenChat, .approvals, .remote, .market, .resources, .guide: return WorkspaceCommand(rawValue: rawValue)?.title ?? rawValue
        }
    }

    /// Empty: no keys until the user chooses some.
    var standard: String {
        switch self {
        case .newChat: return "⌘N"
        case .palette: return "⌘K"
        case .taskSearch: return "⇧⌘K"
        case .openFile: return "⌘P"
        case .searchText: return "⌥⌘F"
        case .sidebar: return "⌃⌘S"
        case .inspector: return ""
        case .fleet: return "⇧⌘G"
        case .bots: return "⇧⌘O"
        case .changes: return "⇧⌘D"
        case .files: return "⇧⌘F"
        case .terminal: return "⌘J"
        case .browser: return "⇧⌘B"
        case .usage: return "⇧⌘M"
        case .reopenChat: return "⇧⌘T"
        case .approvals: return "⌥⌘J"
        case .remote: return "⌥⌘R"
        case .market: return "⌥⌘P"
        case .resources: return "⌥⌘G"
        case .guide: return "⌥⌘/"
        case .addPhoto: return "⌘O"
        case .aiEdit: return "⌘E"
        case .copyLook: return "⇧⌘C"
        case .pasteLook: return "⇧⌘V"
        case .export: return "⇧⌘S"
        }
    }
}

/// Keeps only what differs from the standard keys.
@MainActor
final class ShortcutStore: ObservableObject {
    static let shared = ShortcutStore()
    private static let key = "appShortcuts"
    /// macOS or a text field needs these.
    static let fixed: Set<String> = Set(["⌘Q", "⌘W", "⌘H", "⌥⌘H", "⌘M", "⌘C", "⌘V", "⌘X", "⌘Z", "⇧⌘Z", "⌘A", "⌘F", "⌘S", "⌘,", "⌘[", "⌘↩", "⌘⌫", "⌘⇥", "⇧⌘⇥", "⌘␣", "⌥⌘␣", "⌃␣", "⌃⌘Q", "⌃⌘F",
                                             "⇧⌘3", "⇧⌘4", "⇧⌘5", "⌃C", "⌃D", "⌃Z", "⌃↑", "⌃↓", "⌃←", "⌃→"] + (0...9).map { "⌘\($0)" })

    enum Refusal: Equatable { case needsModifier, fixed, used(MenuAction) }

    @Published private(set) var own: [String: String]
    private let defaults: UserDefaults

    init(_ defaults: UserDefaults = .standard) {
        self.defaults = defaults
        own = defaults.dictionary(forKey: Self.key) as? [String: String] ?? [:]
    }

    /// Empty without keys.
    func keys(_ item: MenuAction) -> String { own[item.rawValue] ?? item.standard }
    func shortcut(_ item: MenuAction) -> KeyboardShortcut? { KeyChord(keys(item))?.shortcut }

    func refusal(_ chord: KeyChord, for item: MenuAction) -> Refusal? {
        if !chord.usable { return .needsModifier }
        if Self.fixed.contains(chord.text) { return .fixed }
        return MenuAction.allCases.first { $0 != item && keys($0) == chord.text }.map(Refusal.used)
    }

    /// The same keys never do two things: whoever had them goes without.
    func set(_ item: MenuAction, _ keys: String) {
        var next = own
        func put(_ item: MenuAction, _ keys: String) { next[item.rawValue] = keys == item.standard ? nil : keys }
        if !keys.isEmpty { for other in MenuAction.allCases where other != item && self.keys(other) == keys { put(other, "") } }
        put(item, keys)
        own = next
        defaults.set(own.isEmpty ? nil : own, forKey: Self.key)
        Self.refreshMenus()
    }

    func reset() {
        own = [:]
        defaults.removeObject(forKey: Self.key)
        Self.refreshMenus()
    }

    /// SwiftUI brings a menu up to date only when it opens. Until then the old keys would still work, and the new ones not.
    private static func refreshMenus() {
        DispatchQueue.main.async {
            for menu in NSApp?.mainMenu?.items.compactMap(\.submenu) ?? [] { menu.delegate?.menuNeedsUpdate?(menu) }
        }
    }
}

/// A menu item with the user's keys. `MainCommands` observes them.
struct ShortcutButton: View {
    let item: MenuAction
    var title: LocalizedStringKey?
    let action: () -> Void
    private let keys: KeyboardShortcut?

    @MainActor init(_ item: MenuAction, _ title: LocalizedStringKey? = nil, action: @escaping () -> Void) {
        self.item = item
        keys = ShortcutStore.shared.shortcut(item)
        self.title = title
        self.action = action
    }

    var body: some View {
        Button(action: action) { if let title { Text(title) } else { Text(verbatim: item.title) } }
            .keyboardShortcut(keys)
    }
}

/// The keys as small text beside a button. Nothing without keys.
struct ShortcutText: View {
    let item: MenuAction
    @ObservedObject private var store = ShortcutStore.shared
    init(_ item: MenuAction) { self.item = item }
    var body: some View { Text(verbatim: store.keys(item)).accessibilityHidden(true) }
}

/// One line per action. A click on the keys records new ones.
struct ShortcutRow: View {
    let item: MenuAction
    @Binding var recording: MenuAction?
    @ObservedObject private var store = ShortcutStore.shared
    @State private var monitor: Any?
    @State private var asked: KeyChord?
    @State private var refusal: ShortcutStore.Refusal?

    private var active: Bool { recording == item }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Text(verbatim: item.title)
                Spacer(minLength: 8)
                if store.own[item.rawValue] != nil, !active {
                    Button("恢复默认") { give(item.standard) }.buttonStyle(.plain).font(.callout).foregroundStyle(PelorusTheme.accentText)
                }
                Button { recording = active ? nil : item } label: {
                    Group {
                        if active { Text("按下新的组合…").font(.callout).foregroundStyle(PelorusTheme.accentText) }
                        else if store.keys(item).isEmpty { Text("设置快捷键").font(.callout).foregroundStyle(PelorusTheme.subtle) }
                        else { KeyCaps(value: store.keys(item)) }
                    }
                    .padding(.horizontal, 8).padding(.vertical, 4).contentShape(Rectangle())
                    .overlay { if active { RoundedRectangle(cornerRadius: 8).strokeBorder(PelorusTheme.accent) } }
                }
                .buttonStyle(.plain).help(Text("点一下更改"))
                .accessibilityLabel(Text(verbatim: item.title)).accessibilityValue(Text(verbatim: store.keys(item)))
            }
            if active { hint.font(.callout).foregroundStyle(PelorusTheme.subtle) }
        }
        .onChange(of: active) { _, on in on ? listen() : stop() }
        .onDisappear(perform: stop)
    }

    @ViewBuilder private var hint: some View {
        HStack(spacing: 10) {
            switch refusal {
            case .needsModifier?: Text("请同时按住 ⌘ 或 ⌃。")
            case .fixed?: Text("\(asked?.text ?? "") 是固定用途的组合，请换一个。")
            case .used(let other)?:
                Text("\(asked?.text ?? "") 已用于“\(other.title)”。")
                Button("改用到这里") { if let asked { give(asked.text) } }.buttonStyle(.studioSoft).controlSize(.small)
            case nil: Text("按 Esc 取消，按 ⌫ 去掉快捷键。")
            }
        }.fixedSize(horizontal: false, vertical: true)
    }

    private func listen() {
        stop()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let plain = event.modifierFlags.isDisjoint(with: [.command, .control, .option, .shift])
            if event.keyCode == 53 { recording = nil; return nil }
            if plain, event.keyCode == 51 { give(""); return nil }
            guard let chord = KeyChord(event) else { return nil }
            asked = chord
            refusal = store.refusal(chord, for: item)
            if refusal == nil { give(chord.text) }
            return nil
        }
    }

    private func give(_ keys: String) {
        store.set(item, keys)
        if active { recording = nil }
    }

    private func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        asked = nil
        refusal = nil
    }
}
