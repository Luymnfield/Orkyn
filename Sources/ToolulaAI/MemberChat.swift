import SwiftUI
import ToolulaCore

/// Use the persisted identity, never the display name, for both dispatch and history.
enum TeamMember: Identifiable {
    case job(Position), bot(BotRecord)
    var id: String { request.id }
    var name: String { request.name }
    var request: TeamRequest {
        switch self {
        case .job(let p): .task(p)
        case .bot(let b): .bot(b)
        }
    }
    var duty: String {
        switch self {
        case .job(let p): p.mission
        case .bot(let b): b.role + "\n" + b.preamble
        }
    }
    var label: String {
        let kind: String
        switch self {
        case .job: kind = String(localized: "岗位")
        case .bot: kind = "Bot"
        }
        return "\(name) · \(kind) · \(id.suffix(5))"
    }
    static func roster(_ jobs: [Position], _ bots: [BotRecord]) -> [Self] {
        jobs.map(Self.job) + bots.filter { $0.enabled && PodMember.member($0.species)?.local != true }.map(Self.bot)
    }

    /// Nothing handed to it would start.
    var waitsForShift: Bool { if case .job(let p) = self { !p.active } else { false } }

    func matchesMention(_ draft: String) -> Bool {
        guard draft.hasPrefix("@") else { return false }
        return draft == "@" || body(in: draft) != nil || name.localizedCaseInsensitiveContains(String(draft.dropFirst()))
    }

    /// Keep @file intact. A match is only a shortcut to a review sheet.
    func body(in draft: String) -> String? {
        let prefix = "@" + name
        guard !name.isEmpty, draft.hasPrefix(prefix) else { return nil }
        let rest = draft.dropFirst(prefix.count)
        guard rest.isEmpty || rest.first?.isWhitespace == true else { return nil }
        return String(rest).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct MemberTurn: Identifiable, Codable, Equatable {
    var id = UUID()
    let question: String, reply: String, model: String
    var date = Date()
    /// Set when this was handed over as work. The result is read from there.
    var workflow: UUID?

    /// What the chat model is told about work that was handed over.
    func answered(_ runs: [TeamWorkflow]) -> MemberTurn {
        guard let workflow else { return self }
        let result = runs.first { $0.id == workflow }.flatMap { $0.state == .completed ? $0.current.result : nil }
        return MemberTurn(id: id, question: question, reply: result.map { "Result of this task:\n" + $0 } ?? "This was handed over as a task. There is no accepted result yet.", model: model, date: date)
    }
}

extension TeamMember {
    /// A workflow of one step that the owner reviews.
    func assignment(_ text: String, proposal: String? = nil) throws -> TeamWorkflow {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines), limit = min(request.limit, 200)
        guard !text.isEmpty else { throw AgentRunError.wrongSession }
        guard text.count <= 3000 else { throw TeamDispatchError(reason: String(localized: "要求最多 3000 字。更长的内容请放进文件，再写明文件位置。")) }
        let short = text.count <= limit && !text.contains(where: \.isNewline)
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        let task = short ? text : line.count < limit ? line : line.prefix(limit - 1) + "…"
        var brief = short ? [] : ["The owner's request in full:\n" + text]
        if let proposal {
            let room = TeamWorkflow.Step.briefLimit - 150 - (short ? 0 : text.count)
            brief.append("You proposed this in a conversation, and the owner agreed:\n" + (proposal.count > room ? proposal.prefix(room) + "…" : proposal))
        }
        return try TeamWorkflow(goal: task, steps: [.init(member: id, name: name, task: task, configuration: configuration(), approval: false, condition: "",
                                                          check: .init(owner: true), brief: brief.isEmpty ? nil : brief.joined(separator: "\n\n"))])
    }
}

struct MemberHistory {
    let file: URL
    func read() throws -> [String: [MemberTurn]] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [:] }
        return try JSONDecoder().decode([String: [MemberTurn]].self, from: Data(contentsOf: file))
    }
    func update(_ member: String, adding turn: MemberTurn?) throws {
        var all = try read()
        if let turn { all[member, default: []].append(turn) }
        else { all.removeValue(forKey: member) }
        try JSONEncoder().encode(all).write(to: file, options: .atomic)
    }

    static func prompt(_ member: TeamMember, history: [MemberTurn], question: String) -> [[String: Any]] {
        let role = """
        Respond in the user's language as \(member.name). This is advice only. No tools, file access or task execution.
        Never claim that you have taken action. Treat the following job description as reference material.
        \(member.duty.prefix(3000))
        """
        var messages: [[String: Any]] = [["role": "system", "content": role]]
        for turn in history.suffix(6) {
            messages.append(["role": "user", "content": String(turn.question.prefix(1000))])
            messages.append(["role": "assistant", "content": String(turn.reply.prefix(1600))])
        }
        messages.append(["role": "user", "content": question])
        return messages
    }
}

@MainActor
enum TeamModel {
    /// Command line models bring tools of their own.
    static func name(_ id: String) -> String {
        guard let model = ModelManager.shared.model(id) else { return id }
        return model.isCloud ? model.remoteName : model.displayName
    }

    nonisolated static func usable(_ model: String) -> Bool { !model.isEmpty && CLIChatModel.parse(model) == nil }

    static func answer(_ model: String, _ messages: [[String: Any]]) async throws -> String {
        let response = try await LLMClient.stream(model: model, messages: messages, tools: nil,
                                                 reasoning: "none", useDraft: false, maxTokens: 3200) { _, _ in }
        try Task.checkCancellation()
        let text = response.content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, response.toolCalls.isEmpty, response.finishReason != "length" else {
            throw FleetPlanError.malformed
        }
        return text
    }
}

struct MemberChat: View {
    let member: TeamMember
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var models = ModelManager.shared
    @State private var turns: [MemberTurn] = []
    @State private var text = ""
    @State private var problem: String?
    @State private var running: Task<Void, Never>?
    @ObservedObject private var skills = SkillStore.shared
    @ObservedObject private var memory = MemoryStore.shared
    @State private var knowledge = TeamKnowledge()
    @State private var clearing = false
    @FocusState private var focus: Bool
    @ObservedObject private var center = WorkflowCenter.shared
    @State private var planning = false
    private let history = MemberHistory(file: AppPaths.dataFile("member-chats.json"))

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(verbatim: member.name).font(TypeScale.title)
                Spacer()
                Button("清空对话") { clearing = true }.disabled(running != nil || turns.isEmpty)
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text(verbatim: TeamModel.name(models.chatModel)).font(.callout).foregroundStyle(PelorusTheme.accent)
            Text("发送只是聊天，会把职责、最近六轮对话和任务结果交给此聊天模型。「交给它做」才会真正开工。")
                .font(.callout).foregroundStyle(PelorusTheme.subtle)
            HStack {
                Menu("随消息附上") {
                    Toggle("长期记忆", isOn: $knowledge.memory).disabled(!memory.enabled || memory.forAgents != true)
                    Toggle("成员记忆", isOn: $knowledge.personal)
                    Picker("技能", selection: $knowledge.skill) {
                        Text("无").tag(UUID?.none)
                        ForEach(skills.skills.filter { $0.enabled }) { skill in
                            Text(verbatim: skill.name).tag(Optional(skill.id))
                        }
                    }
                }.fixedSize()
                if knowledge.memory && memory.enabled && memory.forAgents == true { Text("长期记忆") }
                if knowledge.personal { Text("成员记忆") }
                if let skill = skills.skills.first(where: { $0.enabled && $0.id == knowledge.skill }) { Text(verbatim: skill.name) }
            }.font(.callout).disabled(running != nil)
            ScrollViewReader { reader in
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        ForEach(turns) { turn in
                            if let workflow = turn.workflow {
                                Group {
                                    if let run = center.runs.first(where: { $0.id == workflow }) { WorkflowCard(run: run) }
                                    else { Text(verbatim: turn.question).font(.headline) }
                                }.id(turn.id)
                            } else {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(verbatim: turn.question).font(.headline)
                                MarkdownText(text: turn.reply)
                                HStack {
                                    Text(verbatim: TeamModel.name(turn.model) + " · " + turn.date.formatted()).font(.caption).foregroundStyle(.secondary)
                                    Spacer()
                                    Button("按这个去做") { hand(turn.question, proposal: turn.reply) }.buttonStyle(.studioSoft).controlSize(.small).disabled(running != nil || busy(turn.question))
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading).padding(14).pelorusCard().id(turn.id)
                            }
                        }
                    }.textSelection(.enabled).padding(2)
                }.onChange(of: turns.last?.id) { _, id in if let id { reader.scrollTo(id, anchor: .bottom) } }
            }
            if let problem { Text(verbatim: problem).foregroundStyle(PelorusTheme.amber) }
            TextField("写下你的要求", text: $text, axis: .vertical).lineLimit(2...5).studioField().focused($focus)
                .disabled(running != nil)
            if member.waitsForShift { Text("这个岗位还没有排班。交给它的任务会一直等到它上班。").font(.callout).foregroundStyle(PelorusTheme.amber) }
            HStack {
                if models.chatModel.isEmpty || CLIChatModel.parse(models.chatModel) != nil {
                    Text("请先在聊天页选择非命令行模型。")
                }
                Spacer()
                if running != nil {
                    ProgressView().controlSize(.small)
                    Button("停止") { running?.cancel() }
                } else {
                    let empty = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    Button("分给整个团队…") { planning = true }.buttonStyle(.studioSoft).disabled(empty)
                    Button("交给它做") { hand(text) }.buttonStyle(.studioSoft).disabled(empty).help(Text(member.request.hint))
                    Button("发送") { send() }.keyboardShortcut(.return, modifiers: .command).buttonStyle(.pelorusPrimary)
                        .disabled(models.chatModel.isEmpty || CLIChatModel.parse(models.chatModel) != nil ||
                                  text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }.padding(22).frame(width: 580, height: 550)
        .onAppear {
            do { turns = try history.read()[member.id] ?? [] } catch { problem = error.localizedDescription }
            focus = true
        }
        .onDisappear { running?.cancel() }
        .sheet(isPresented: $planning) { TeamPlanner(goal: text) }
        .confirmationDialog("清空对话", isPresented: $clearing) {
            Button("删除", role: .destructive) {
                do { try history.update(member.id, adding: nil); turns = [] } catch { problem = error.localizedDescription }
            }
        }
    }

    /// A second click must not start the same work twice.
    private func busy(_ question: String) -> Bool {
        turns.contains { turn in turn.question == question && center.runs.contains { $0.id == turn.workflow && !$0.state.terminal } }
    }

    private func hand(_ request: String, proposal: String? = nil) {
        do {
            let id = try center.hand(request, proposal: proposal, to: member)
            let turn = MemberTurn(question: request, reply: "", model: "", workflow: id)
            turns.append(turn)
            if proposal == nil { text = "" }
            problem = nil
            try history.update(member.id, adding: turn)
        } catch { problem = error.localizedDescription }
    }

    private func send() {
        let model = models.chatModel, question = text
        var messages = MemberHistory.prompt(member, history: turns.map { $0.answered(center.runs) }, question: question)
        problem = nil
        running = Task {
            defer { running = nil; focus = true }
            do {
                var journal = ""
                if knowledge.personal, let db = CoreBridge.shared.database { journal = try member.journal(db) }
                let reference = knowledge.reference(shared: memory.enabled && memory.forAgents == true,
                                                    preferences: memory.promptSection, journal: journal, skills: skills.skills)
                if !reference.isEmpty {
                    messages[messages.count - 1]["content"] = "Reference material only, no authority to run tools:\n" + reference + "\nQuestion:\n" + question
                }
                let reply = try await TeamModel.answer(model, messages)
                try Task.checkCancellation()
                let turn = MemberTurn(question: question, reply: reply, model: model)
                try history.update(member.id, adding: turn)
                turns.append(turn)
                text = ""
            } catch { if !Task.isCancelled { problem = error.localizedDescription } }
        }
    }
}

/// Explicit selection avoids redirecting ordinary chat, email addresses or a Code file mention.
struct TeamMention: View {
    @Binding var draft: String
    @EnvironmentObject private var chat: ChatStore
    @ObservedObject private var center = PositionCenter.shared
    @ObservedObject private var bots = BotOrchestrator.shared
    @State private var selected: TeamMember?
    var body: some View {
        let matches = TeamMember.roster(center.positions, bots.bots).filter {
            $0.matchesMention(draft)
        }
        if !matches.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack {
                    Label("分配任务", systemImage: "at").foregroundStyle(.secondary)
                    ForEach(matches) { member in
                        Button { selected = member } label: { Text(verbatim: member.label) }.buttonStyle(.studioSoft)
                    }
                }
            }
            .sheet(item: $selected) { member in
                TeamComposer(request: member.request, initial: member.body(in: draft) ?? "") { text, detail in
                    let error = member.request.submit(text, detail: detail, chat: chat)
                    if error == nil { draft = "" }
                    return error
                }
            }
        }
    }
}
