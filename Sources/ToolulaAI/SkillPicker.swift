import SwiftUI
import ToolulaCore

extension SkillStore {
    /// 输入 / 之后的候选: 按名字找, 名字对不上再看简介
    func find(_ query: String, details: Bool = true) -> [Skill] {
        let on = skills.filter { $0.enabled && !$0.name.isEmpty }
        let found = AgentCommands.search(query, in: on.map { ClaudeControl.Command(name: $0.name, detail: details ? $0.description : "") })
        return found.compactMap { command in on.first { $0.name == command.name } }
    }
}

/// Offers the user's skills after a "/" in a text editor.
@MainActor
final class SkillPicker: ObservableObject {
    @Published private(set) var choices: [Skill] = []
    @Published var index = 0
    weak var keys: ComposerKeys?
    private var typed = ""
    /// Where the list was closed with Esc.
    private var closed: Int?

    private func token() -> (range: NSRange, query: String)? {
        guard let editor = keys?.editor, !editor.hasMarkedText(), editor.selectedRange().length == 0 else { return nil }
        return AgentMention.token(in: editor.string, caret: editor.selectedRange().location, mark: "/")
    }

    func follow(_ text: String, focused: Bool) {
        guard focused, keys?.editor?.string == text, let token = token() else { closed = nil; return choices = [] }
        if token.range.location != closed { closed = nil }
        typed = token.query
        // In the middle of a text it may be a path, so only names count there.
        choices = closed == nil ? Array(SkillStore.shared.find(typed, details: token.range.location == 0).prefix(7)) : []
        index = 0
    }

    func choose(_ place: Int) {
        guard choices.indices.contains(place), let editor = keys?.editor, let token = token() else { return choices = [] }
        let name = choices[place].name
        choices = []
        // Through the field itself, so that the caret stays behind it and undo works.
        editor.insertText("/" + name + " ", replacementRange: token.range)
    }

    /// Nil when the key is not for the list. Otherwise whether the field must not get it: an input method sees Return first.
    func press(_ event: NSEvent) -> Bool? {
        guard !choices.isEmpty, let keys, !keys.composing(event),
              event.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty else { return nil }
        switch event.keyCode {
        case 125: index = (index + 1) % choices.count
        case 126: index = (index + choices.count - 1) % choices.count
        case 48: choose(index)
        case 36, 76:
            // A name that is typed out is sent, not chosen again.
            guard choices[index].name != typed else { return nil }
            return keys.take(event) { [weak self] in self.map { $0.choose($0.index) } }
        case 53:
            closed = token()?.range.location
            choices = []
        default: return nil
        }
        return true
    }
}

struct SkillRow: View {
    let skill: Skill
    let selected: Bool

    var body: some View {
        Image(systemName: "sparkles").foregroundStyle(PelorusTheme.accentText)
        Text(verbatim: "/" + skill.name).fontWeight(.semibold).foregroundStyle(selected ? PelorusTheme.accentText : PelorusTheme.ink).layoutPriority(1)
        Text(verbatim: skill.description).foregroundStyle(PelorusTheme.subtle).help(Text(verbatim: skill.description))
    }
}

struct SkillChoices: View {
    @ObservedObject var picker: SkillPicker
    /// Above the field and over the page, which then does not move.
    var floating = false

    var body: some View {
        if !picker.choices.isEmpty {
            VStack(alignment: .leading, spacing: 1) {
                ForEach(Array(picker.choices.enumerated()), id: \.element.id) { i, skill in
                    Button { picker.choose(i) } label: {
                        HStack(spacing: 8) {
                            SkillRow(skill: skill, selected: i == picker.index)
                            Spacer(minLength: 0)
                            if i == picker.index { Image(systemName: "return").font(.caption).foregroundStyle(PelorusTheme.accentText) }
                        }
                        .lineLimit(1).padding(.horizontal, 10).padding(.vertical, 5)
                        .background(i == picker.index ? PelorusTheme.navSelected : .clear, in: RoundedRectangle(cornerRadius: 7))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).accessibilityAddTraits(i == picker.index ? .isSelected : [])
                }
                Text("继续输入可以查找    ↑↓ 选择    ↩ 使用    esc 关闭")
                    .font(.caption).foregroundStyle(PelorusTheme.subtle).padding(.horizontal, 10).padding(.top, 5)
            }
            .font(.callout).padding(6)
            .background(floating ? PelorusTheme.surfaceRaised : PelorusTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: 10))
            .overlay { if floating { RoundedRectangle(cornerRadius: 10).stroke(PelorusTheme.border) } }
            .shadow(color: .black.opacity(floating ? 0.14 : 0), radius: 12, y: 4)
            .accessibilityElement(children: .contain).accessibilityLabel(Text("技能"))
        }
    }
}

private struct OffersSkills: ViewModifier {
    @Binding var text: String
    let focused: Bool
    @StateObject private var keys = ComposerKeys()
    @StateObject private var picker = SkillPicker()

    func body(content: Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            content.background { ComposerKeyView(keys: keys) }
            SkillChoices(picker: picker)
        }
        .onAppear {
            picker.keys = keys
            keys.press = { [weak picker] event in (picker?.press(event) ?? nil) ?? false }
        }
        .onChange(of: text) { _, now in picker.follow(now, focused: focused) }
        .onChange(of: focused) { _, now in picker.follow(text, focused: now) }
    }
}

extension View {
    /// For a text editor: "/" lists the user's skills below it.
    @ViewBuilder func offersSkills(_ on: Bool, text: Binding<String>, focused: Bool) -> some View {
        if on { modifier(OffersSkills(text: text, focused: focused)) } else { self }
    }
}
