#if TOOLULA_SELFTEST
import SwiftUI
import ToolulaCore

/// The Feishu page from the first step to a working chat. Nothing is sent to Feishu.
@MainActor
enum FeishuSelfTest {
    static func run(out: URL) async {
        guard let (db, tree) = ConversationSelfTest.open() else { return }
        let bots = BotOrchestrator.shared, daemon = DaemonBridge.shared
        func shoot(_ name: String) async {
            await ConversationSelfTest.picture(ChatTriggersSheet(bots: bots, platform: .feishu), CGSize(width: 640, height: 620), out, name)
        }
        await shoot("start")
        FeishuConnect.shared.stand(URL(string: "https://open.feishu.cn/page/launcher?user_code=EXAM-PLE1&from=sdk&tp=sdk&source=go-sdk%2Forkyn&name=Orkyn&createOnly=true&addons=" + String(repeating: "H4sIAAAA", count: 40)))
        await shoot("scan")
        FeishuConnect.shared.stand(nil)
        do {
            daemon.stop()
            try ChatCredentials().setFeishu(FeishuKeys(id: "cli_a1b2c3d4e5", secret: "ExampleOnly1"))
            await shoot("empty")
            func message(_ chat: String, _ id: String, _ text: String, _ name: String, _ place: String) -> ChatKnock {
                var item = ChatInbound(platform: .feishu, workspace: "feishu", channel: chat, id: id, thread: id, author: "ou_\(id.dropFirst(3))", authorName: name,
                                       text: text, addressed: true, direct: place.isEmpty)
                item.place = place
                return ChatKnock(message: item)
            }
            daemon.receive(message("oc_0123456789ab", "om_annexample1", "导入照片时会出现重复，帮忙看一下原因。", "Ann", "照片整理"))
            await shoot("nobot")
            let bot = BotRecord(name: "Fixer", role: "", preamble: "", projectId: tree.projectId, runner: .claudeCode, workspaceMode: .mainCheckout, connectors: [])
            try db.upsertBot(bot)
            bots.reload()
            await shoot("knock")
            if let first = daemon.chatKnocks.first { try bots.welcome(first, bot: bot.id, label: "照片整理") }
            daemon.receive(message("oc_ba9876543210", "om_myself00001", "检查一下昨天的改动。", "", ""))
            await shoot("chats")
            OrchestrationSelfTest.shoot(out, "main")
            try ChatCredentials().disconnect(.feishu)
        } catch { try? "\(error)".write(to: out.appendingPathExtension("txt"), atomically: true, encoding: .utf8) }
    }
}
#endif
