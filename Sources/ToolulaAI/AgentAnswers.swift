import SwiftUI
import ToolulaCore

extension AgentRuntime.Review {
    /// Needs the user's words or a choice, so a plain "allow" button does not fit.
    var needsAnswer: Bool { questions != nil || plan != nil }
}

/// Claude's questions and plans, in the conversation and under Needs You.
struct AgentAnswerCard: View {
    let item: AgentRuntime.Review
    @ObservedObject var workbench: WorkbenchState
    @State private var picked: [Int: Set<String>] = [:]
    @State private var words: [Int: String] = [:]
    @State private var feedback = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let questions = item.questions { ask(questions) } else if let plan = item.plan { review(plan) }
            if let error = workbench.reviewError { Text(verbatim: error).font(.callout).foregroundStyle(PelorusTheme.danger).textSelection(.enabled) }
        }
        .padding(16).background(PelorusTheme.surface, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(PelorusTheme.borderStrong))
    }

    // MARK: Questions

    /// The user's own words replace a single choice and join a multiple one.
    static func answer(_ question: AgentQuestion, picked: Set<String>, words: String) -> String {
        let own = words.trimmingCharacters(in: .whitespacesAndNewlines)
        let chosen = question.options.map(\.label).filter { picked.contains($0) }
        if question.multiple { return (chosen + (own.isEmpty ? [] : [own])).joined(separator: ", ") }
        return own.isEmpty ? chosen.first ?? "" : own
    }

    private func answers(_ questions: [AgentQuestion]) -> [String: String] {
        Dictionary(questions.enumerated().map { ($1.question, Self.answer($1, picked: picked[$0] ?? [], words: words[$0] ?? "")) }, uniquingKeysWith: { a, _ in a })
    }

    @ViewBuilder private func ask(_ questions: [AgentQuestion]) -> some View {
        Label { Text("\(item.provider.name) 想问你") } icon: { Image(systemName: "questionmark.bubble").foregroundStyle(PelorusTheme.accentText) }
            .font(.callout.weight(.semibold))
        ForEach(Array(questions.enumerated()), id: \.offset) { index, question in
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: question.question).font(.body.weight(.medium)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                if question.multiple { Text("可以选多个").font(.caption).foregroundStyle(PelorusTheme.subtle) }
                ForEach(Array(question.options.enumerated()), id: \.offset) { _, option in choice(option, index, question.multiple) }
                TextField("其他答案", text: Binding(get: { words[index] ?? "" }, set: {
                    words[index] = $0
                    if !question.multiple, !$0.isEmpty { picked[index] = [] }
                }), axis: .vertical)
                    .lineLimit(1...5).textFieldStyle(.plain).padding(.horizontal, 12).padding(.vertical, 9)
                    .background(PelorusTheme.canvas, in: RoundedRectangle(cornerRadius: 9))
                    .overlay(RoundedRectangle(cornerRadius: 9).stroke(PelorusTheme.border))
            }
        }
        let all = answers(questions)
        HStack {
            Spacer()
            Button("不回答") { workbench.decide(item, allow: false) }
            Button("发送答案") { workbench.decide(item, allow: true, answer: AgentQuestion.encode(all)) }
                .buttonStyle(.pelorusPrimary).disabled(all.values.contains(""))
        }
    }

    private func choice(_ option: AgentQuestion.Option, _ index: Int, _ multiple: Bool) -> some View {
        let on = picked[index]?.contains(option.label) == true
        return Button {
            if multiple {
                if on { picked[index]?.remove(option.label) } else { picked[index, default: []].insert(option.label) }
            } else {
                picked[index] = on ? [] : [option.label]
                words[index] = ""
            }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: multiple ? (on ? "checkmark.square.fill" : "square") : (on ? "checkmark.circle.fill" : "circle"))
                    .foregroundStyle(on ? PelorusTheme.accent : PelorusTheme.tertiary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: option.label)
                    if !option.detail.isEmpty { Text(verbatim: option.detail).font(.callout).foregroundStyle(PelorusTheme.subtle) }
                }.multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12).padding(.vertical, 9)
            .background(on ? PelorusTheme.accent.opacity(0.09) : .clear, in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(on ? PelorusTheme.accent : PelorusTheme.border))
            .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(on ? .isSelected : [])
    }

    // MARK: Plan

    @ViewBuilder private func review(_ plan: String) -> some View {
        let note = feedback.trimmingCharacters(in: .whitespacesAndNewlines)
        Label { Text("\(item.provider.name) 的计划") } icon: { Image(systemName: "list.bullet.clipboard").foregroundStyle(PelorusTheme.accentText) }
            .font(.callout.weight(.semibold))
        ScrollView { MarkdownText(text: plan).font(.system(size: 14)).lineSpacing(4).frame(maxWidth: .infinity, alignment: .leading) }
            .frame(maxHeight: 360).fixedSize(horizontal: false, vertical: true)
        TextField("想改什么？写在这里", text: $feedback, axis: .vertical)
            .lineLimit(1...6).textFieldStyle(.plain).padding(.horizontal, 12).padding(.vertical, 9)
            .background(PelorusTheme.canvas, in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(PelorusTheme.border))
        HStack {
            Spacer()
            Button("退回修改") { workbench.decide(item, allow: false, answer: note.isEmpty ? nil : note) }
            Button("批准并开始") { workbench.decide(item, allow: true) }
                .buttonStyle(.pelorusPrimary).disabled(!note.isEmpty)
                .help(Text("写了修改意见时，请先退回修改。"))
        }
    }
}

/// Messages waiting for their turn, above the composer.
struct AgentQueueList: View {
    @ObservedObject var model: AgentController

    var body: some View {
        let held = model.queue.contains(where: \.held)
        VStack(alignment: .leading, spacing: 8) {
            if held {
                HStack {
                    Text("上一轮没有正常完成，排队的消息先不发送。").foregroundStyle(PelorusTheme.amber)
                    Spacer()
                    Button("继续发送") { model.releaseQueue() }.buttonStyle(.studioSoft).controlSize(.small)
                }.font(.caption)
            }
            ForEach(model.queue) { item in
                HStack(alignment: .firstTextBaseline, spacing: 9) {
                    Image(systemName: item.steer ? "arrow.turn.down.right" : "clock").foregroundStyle(PelorusTheme.accentText)
                    Text(verbatim: AgentAttachments.readable(item.text)).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading).help(Text(verbatim: AgentAttachments.readable(item.text)))
                    if item.steer {
                        Text("正在插话…").foregroundStyle(PelorusTheme.subtle)
                    } else {
                        if model.canSteer { Button("立即插话") { model.steer(item) }.help(Text("不等这一轮结束，在下一步之前告诉智能体。")) }
                        Button { model.edit(item) } label: { Image(systemName: "pencil") }.help(Text("改一改再发")).accessibilityLabel(Text("改一改再发"))
                        Button { model.discard(item) } label: { Image(systemName: "xmark") }.help(Text("删除这条消息")).accessibilityLabel(Text("删除这条消息"))
                    }
                }.buttonStyle(.plain).font(.callout)
            }
        }
        .padding(12).background(PelorusTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: 10))
    }
}
