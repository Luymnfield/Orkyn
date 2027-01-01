import SwiftUI

/// Asks once whether assistants outside the chat may know what Orkyn remembers. Nothing is shared before the answer.
struct MemorySharingNotice: View {
    @ObservedObject var memory = MemoryStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            Label("让 Claude、Codex 等也知道你的偏好？", systemImage: "brain").font(.callout.weight(.semibold))
            Text("Orkyn 记住了 \(String(memory.items.count)) 条关于你的事。允许后，它们会随消息发给这些助手的服务商。以后可以在“记忆”页更改。")
                .font(.callout).foregroundStyle(PelorusTheme.subtle).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("不用") { memory.decideSharing(false) }.buttonStyle(.studioSoft)
                Button("允许") { memory.decideSharing(true) }.buttonStyle(.pelorusPrimary)
            }.controlSize(.small)
        }
        .foregroundStyle(PelorusTheme.ink)
        .padding(Space.m).frame(width: 340, alignment: .leading)
        .background(PelorusTheme.surfaceRaised, in: RoundedRectangle(cornerRadius: Radius.card))
        .overlay(RoundedRectangle(cornerRadius: Radius.card).stroke(PelorusTheme.border))
        .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
        .accessibilityElement(children: .contain)
    }
}

/// Adds a skill to a Bot's duties by name, as in "/Tidy a folder".
struct SkillMenu: View {
    @ObservedObject private var store = SkillStore.shared
    @Binding var text: String

    var body: some View {
        let skills = store.skills.filter(\.enabled)
        if !skills.isEmpty {
            Menu {
                ForEach(skills) { skill in
                    Button { text = Self.adding(skill.name, to: text) } label: { Text(verbatim: skill.name) }
                }
            } label: { Label("使用技能", systemImage: "sparkles") }
                .menuStyle(.button).buttonStyle(.studioSoft).controlSize(.small).fixedSize()
        }
    }

    static func adding(_ name: String, to text: String) -> String {
        text + (text.isEmpty || text.last?.isWhitespace == true ? "" : " ") + "/" + name + " "
    }
}
