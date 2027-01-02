#if TOOLULA_SELFTEST
import SwiftUI
import ToolulaCore

/// Mail and calendar: setup, connected, the Bot's switch and a mail waiting for a yes. Nothing reaches Google.
@MainActor
enum OfficeSelfTest {
    static func run(out: URL) async {
        guard ConversationSelfTest.open() != nil, var keys = try? GoogleKeys(client: "123-example.apps.googleusercontent.com", secret: "GOCSPX-example-only", refresh: "example") else { return }
        keys.channel = "ann@example.com"
        func shoot<V: View>(_ view: V, _ height: CGFloat, _ name: String) async {
            await ConversationSelfTest.picture(view.frame(width: 640), CGSize(width: 640, height: height), out, name)
        }
        var bot = BotRecord(name: "Digest", role: "", preamble: "Sum up my day.", runner: .pelorusLocal, scheduleKind: .cron, workspaceMode: .mainCheckout)
        OfficeAccount.shared.stand(nil)
        await shoot(OfficeSettings(), 560, "setup")
        await shoot(BotEditor(existing: bot, projects: [], project: nil, model: "", installed: [], height: 860), 860, "bot-off")
        OfficeAccount.shared.stand(keys)
        bot.office = true
        await shoot(OfficeSettings(), 460, "connected")
        await shoot(BotEditor(existing: bot, projects: [], project: nil, model: "", installed: [], height: 860), 860, "bot-on")
        if let draft = try? MailDraft(to: ["bo@example.com"], cc: ["cleo@example.com"], subject: "Friday", body: "Hi Bo,\n\nFriday at three works for me.\n\nAnn") {
            _ = await withCheckedContinuation { answer in
                let card = PendingApproval(id: UUID(), conversationId: UUID(), call: ToolCall(id: "1", name: "mail_send", arguments: "{}"),
                                           summary: String(localized: "发送这封邮件：") + "\n\n" + draft.review, continuation: answer)
                Task { await shoot(ApprovalCard(approval: card).environmentObject(ChatStore()).padding(20), 360, "send"); answer.resume(returning: false) }
            }
        }
        await shoot(KeychainNotice().padding(20).background(PelorusTheme.canvas), 200, "keychain")
        let notes = MemoryStore.shared.items
        MemoryStore.shared.items = [MemoryItem(text: "Answer in short sentences."), MemoryItem(text: "Uses Lightroom for photos.")]
        await shoot(MemorySharingNotice().padding(20).background(PelorusTheme.canvas), 230, "share")
        await shoot(MemoryView(), 560, "memory")
        let list = ["我住在科隆", "上个月搬到了柏林", "回答尽量简短", "喜欢简短的回答", "五月去里斯本出差"].enumerated().map { MemoryTidy.Entry(id: "\($0)", text: $1, date: Date(timeIntervalSinceNow: Double($0 - 200) * 86_400)) }
        await shoot(MemoryTidySheet(entries: list) { _ in nil }, 540, "tidy")
        var found = ["1, 2 | 2 | 较新的一条说已经搬家。": MemoryTidy.Kind.conflict, "3, 4 | 3 | 说的是同一件事。": .duplicate].sorted { $0.key < $1.key }
            .flatMap { (try? MemoryTidy.parse($0.key, $0.value, entries: list)) ?? [] }
        if found.count == 2 { found[1].merges = true; found[1].merged = "回答尽量简短" }
        await shoot(MemoryTidySheet(entries: list, groups: found) { _ in nil }, 540, "tidy-found")
        MemoryStore.shared.items = notes
        let states: [ToolResult.State] = [.waiting, .running, .done, .failed, .refused, .stopped]
        await shoot(VStack(spacing: 8) {
            ForEach(states, id: \.self) { ToolCallCard(call: ToolCall(id: "1", name: "mail_search", arguments: #"{"query":"is:unread newer_than:1d"}"#), result: ToolResult(state: $0)) }
        }.padding(20).background(PelorusTheme.canvas), 380, "states")
        OfficeAccount.shared.stand(nil)
    }
}
#endif
