import SwiftUI

/// The line above an empty message field: one of several, with the person's name in it.
enum Greeting {
    static let key = "greetingName"
    @MainActor private static var last: Int?

    /// The name of the macOS account, for example the one on the login screen.
    static var detected: String {
        [NSFullUserName(), NSUserName()].map(tidy).first { !$0.isEmpty } ?? "Orkyn"
    }

    static func name(_ chosen: String, detected: String = detected) -> String {
        let chosen = tidy(chosen)
        return chosen.isEmpty ? detected : chosen
    }

    private static func tidy(_ name: String) -> String {
        String(name.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(40))
    }

    static func lines(_ name: String) -> [String] {
        [String(localized: "\(name)，接下来做什么？"),
         String(localized: "\(name)，今天想做点什么？"),
         String(localized: "嗨，\(name)，从哪里开始？"),
         String(localized: "\(name)，有什么新想法？"),
         String(localized: "\(name)，我能帮你做什么？"),
         String(localized: "\(name)，把任务交给我吧"),
         String(localized: "很高兴见到你，\(name)"),
         String(localized: "准备好了，\(name)，开始吧")]
    }

    /// Never the same line twice in a row.
    @MainActor static func pick() -> Int {
        let next = lines("").indices.filter { $0 != last }.randomElement() ?? 0
        last = next
        return next
    }
}

struct GreetingLine: View {
    @AppStorage(Greeting.key) private var chosen = ""
    @State private var line: Int?

    var body: some View {
        Text(verbatim: Greeting.lines(Greeting.name(chosen))[line ?? 0])
            .font(TypeScale.greeting).foregroundStyle(PelorusTheme.ink)
            .lineLimit(1).minimumScaleFactor(0.6)
            .opacity(line == nil ? 0 : 1)
            .help(Text("可以在“设置 › 通用”里更改称呼"))
            .onAppear { if line == nil { line = Greeting.pick() } }
    }
}

struct GreetingSettings: View {
    @AppStorage(Greeting.key) private var chosen = ""

    var body: some View {
        PreferenceGroup("称呼", "person") {
            HStack(spacing: 12) {
                Text("怎么称呼你").font(.body.weight(.medium))
                Spacer()
                TextField("怎么称呼你", text: $chosen, prompt: Text(verbatim: Greeting.detected))
                    .labelsHidden().textFieldStyle(.roundedBorder).frame(width: 220)
            }
            Text("显示在新对话的问候语里，不会发给 AI。留空时使用这台 Mac 的用户名。")
                .font(.callout).foregroundStyle(PelorusTheme.subtle).fixedSize(horizontal: false, vertical: true)
        }
    }
}
