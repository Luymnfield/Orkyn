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
        MemoryStore.shared.items = notes
        let states: [ToolResult.State] = [.waiting, .running, .done, .failed, .refused, .stopped]
        await shoot(VStack(spacing: 8) {
            ForEach(states, id: \.self) { ToolCallCard(call: ToolCall(id: "1", name: "mail_search", arguments: #"{"query":"is:unread newer_than:1d"}"#), result: ToolResult(state: $0)) }
        }.padding(20).background(PelorusTheme.canvas), 380, "states")
        OfficeAccount.shared.stand(nil)
    }
}
#endif
