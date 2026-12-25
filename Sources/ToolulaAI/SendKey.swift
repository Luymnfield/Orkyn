import SwiftUI

/// Which key sends a message, in the assistant and in coding conversations.
enum SendKey: String, CaseIterable, Identifiable {
    case enter, shift, command
    enum Action { case send, newline, steer }

    static let key = "sendKey"
    static var current: Self { UserDefaults.standard.string(forKey: key).flatMap(Self.init) ?? .enter }

    var id: String { rawValue }
    var symbol: String { self == .enter ? "↩" : self == .shift ? "⇧↩" : "⌘↩" }
    var title: LocalizedStringKey { self == .enter ? "回车" : self == .shift ? "Shift + 回车" : "Command + 回车" }
    var newline: String { self == .enter ? "⇧↩" : "↩" }
    /// Tells a running agent at once.
    var steer: String { self == .command ? "⇧⌘↩" : "⌘↩" }

    func action(_ flags: NSEvent.ModifierFlags) -> Action? {
        let flags = flags.intersection([.command, .shift, .option, .control])
        switch flags {
        case []: return self == .enter ? .send : .newline
        case .shift: return self == .shift ? .send : .newline
        case .option: return .newline
        case .command: return self == .command ? .send : .steer
        case [.command, .shift]: return self == .command ? .steer : nil
        default: return nil
        }
    }

    static func isReturn(_ event: NSEvent) -> Bool { event.keyCode == 36 || event.keyCode == 76 }
}

struct SendKeySettings: View {
    @AppStorage(SendKey.key) private var key = SendKey.enter

    var body: some View {
        PreferenceGroup("发送消息", "paperplane") {
            Picker("发送消息", selection: $key) {
                ForEach(SendKey.allCases) { Text($0.title).tag($0) }
            }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: 420)
            HStack(spacing: 8) {
                Text("换行"); KeyCaps(value: key.newline)
                Spacer().frame(width: 12)
                Text("立即插话"); KeyCaps(value: key.steer)
            }.font(.callout).foregroundStyle(PelorusTheme.subtle)
            Text("用于助手和编程会话。用输入法选字时，回车只确认文字，不会发送。").font(.callout).foregroundStyle(PelorusTheme.subtle)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
