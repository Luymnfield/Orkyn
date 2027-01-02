import SwiftUI
import ToolulaCore

enum TeamRequest: Identifiable {
    case message(Position), task(Position), bot(BotRecord)
    var id: String {
        switch self {
        case .message(let p): return "message-" + p.id
        case .task(let p): return "task-" + p.id
        case .bot(let b): return "bot-" + b.id
        }
    }

    @MainActor
    func submit(_ text: String, detail: String = "", workflow: Bool = false, chat: ChatStore, accepted: (String) -> Void = { _ in }) -> String? {
        switch self {
        case .message(let job), .task(let job):
            let center = PositionCenter.shared
            guard center.act({ core in
                if case .message = self { try core.tell(job.id, text) }
                else { accepted(String(try core.assign(job.id, title: text, detail: detail, workflow: workflow))) }
            }) else { return center.error ?? String(localized: "保存失败") }
            return nil
        case .bot(let bot):
            return BotOrchestrator.shared.assign(detail.isEmpty ? text : text + "\n\n" + detail, to: bot, chat: chat, accepted: accepted)
        }
    }

    var name: String {
        switch self {
        case .message(let p), .task(let p): return p.name
        case .bot(let b): return b.name
        }
    }

    var limit: Int {
        switch self {
        case .message: return 4000
        case .task: return 200
        case .bot: return 4000
        }
    }

    var hint: LocalizedStringKey {
        switch self {
        case .message: return "留言会保存在岗位记忆里，下一班会先读。"
        case .task: return "加入岗位待办，下一班处理。不会立即上班。"
        case .bot: return "确认后立即按这个 Bot 的工作区和权限运行。"
        }
    }

    var action: LocalizedStringKey {
        switch self {
        case .message: return "留言"
        case .task: return "分配任务"
        case .bot: return "立即运行"
        }
    }
}

struct TeamComposer: View {
    let request: TeamRequest
    let submit: (String, String) -> String?
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var detail = ""
    @State private var error: String?
    @FocusState private var focused: Bool

    init(request: TeamRequest, initial: String = "", submit: @escaping (String, String) -> String?) {
        self.request = request
        self.submit = submit
        _text = State(initialValue: initial)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(verbatim: request.name).font(TypeScale.title)
            Text(request.hint).foregroundStyle(PelorusTheme.subtle)
            TextField("写下你的要求", text: $text, axis: .vertical).lineLimit(2...8).studioField().focused($focused)
            if case .task = request {
                TextField("补充说明（可选）", text: $detail, axis: .vertical).lineLimit(2...6).studioField()
                Text(verbatim: "\(text.count)/200 · \(detail.count)/300").font(.caption)
            } else {
                Text(verbatim: "\(text.count)/\(request.limit)").font(.caption)
            }
            if let error { Text(verbatim: error).foregroundStyle(PelorusTheme.amber) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(request.action) {
                    error = submit(text.trimmingCharacters(in: .whitespacesAndNewlines), detail)
                    if error == nil { dismiss() }
                }.buttonStyle(.pelorusPrimary)
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || text.count > request.limit || detail.count > 300)
            }
        }.padding(24).frame(width: 460).onAppear { focused = true }
    }
}
