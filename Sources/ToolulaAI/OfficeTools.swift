import SwiftUI
import ToolulaCore

/// The Google account for mail and calendar.
@MainActor
final class OfficeAccount: ObservableObject {
    static let shared = OfficeAccount()
    @Published private(set) var connected = ChatCredentials().hasOffice
    /// Read when first needed. macOS may ask for the Mac password then.
    @Published private(set) var keys: GoogleKeys?
    /// macOS did not let Orkyn read the saved sign-in.
    @Published private(set) var locked = false
    private var reading: Task<GoogleKeys?, Never>?

    func load(_ read: @escaping @Sendable () -> GoogleKeys? = { ChatCredentials().office() }) async -> GoogleKeys? {
        if let keys { return keys }
        guard connected else { return nil }
        if let reading { return await reading.value }
        let task = Task { await KeychainItems.load(read) }
        reading = task
        locked = false
        let found = await task.value
        reading = nil
        // Disconnected or connected again in the meantime.
        guard connected, keys == nil else { return keys }
        keys = found
        locked = found == nil
        return found
    }

    /// What the person typed before signing in. Kept while the app runs, so looking up the next value elsewhere loses nothing; never written to disk.
    @Published var client = ""
    @Published var secret = ""
    @Published private(set) var busy = false
    @Published private(set) var error: String?

    func connect(with signIn: (GoogleKeys) async throws -> GoogleKeys = { try await GoogleSignIn.run($0, for: GoogleOffice.scopes) }) async {
        guard !busy else { return }
        busy = true
        error = nil
        defer { busy = false }
        do {
            let ready = try await signIn(GoogleKeys(client: client, secret: secret))
            try ChatCredentials().setOffice(ready)
            (keys, connected, locked) = (ready, true, false)
            (client, secret) = ("", "")
            NSApp?.activate(ignoringOtherApps: true)
        } catch { self.error = error.localizedDescription }
    }

    #if TOOLULA_SELFTEST
    func stand(_ keys: GoogleKeys?) { (self.keys, connected) = (keys, keys != nil) }
    #endif

    func disconnect() {
        do { try ChatCredentials().setOffice(nil) } catch { self.error = error.localizedDescription; return }
        (keys, connected, locked) = (nil, false, false)
    }
}

/// Mail and calendar for the assistant, its Bots and the agents in conversations.
@MainActor
enum OfficeTools {
    /// Need one permission per conversation, or the Bot's own switch.
    nonisolated static let quiet: Set<String> = ["mail_search", "mail_read", "mail_draft", "calendar_list"]
    /// Reach other people or cannot be undone. The person confirms each one, whatever else is allowed.
    nonisolated static let asking: Set<String> = ["mail_send", "calendar_save", "calendar_delete"]
    nonisolated static let names = quiet.union(asking)

    #if DEBUG || TOOLULA_SELFTEST
    static var pretended: GoogleOfficeClient?
    #endif

    static var connected: Bool {
        #if DEBUG || TOOLULA_SELFTEST
        if pretended != nil { return true }
        #endif
        return OfficeAccount.shared.connected
    }

    private static func client() async -> GoogleOfficeClient? {
        #if DEBUG || TOOLULA_SELFTEST
        if let pretended { return pretended }
        #endif
        return await OfficeAccount.shared.load().map(GoogleOfficeClient.init)
    }

    static func definitions() -> [[String: Any]] {
        guard connected else { return [] }
        func fn(_ name: String, _ text: String, _ properties: [String: Any], _ required: [String] = []) -> [String: Any] {
            ["type": "function", "function": ["name": name, "description": text, "parameters": ["type": "object", "properties": properties, "required": required] as [String: Any]] as [String: Any]]
        }
        let str: [String: Any] = ["type": "string"], list: [String: Any] = ["type": "array", "items": ["type": "string"]]
        func said(_ text: String) -> [String: Any] { ["type": "string", "description": text] }
        let mail: [String: Any] = ["to": list, "cc": list, "subject": str, "body": said("纯文本"), "reply_to": said("回复某封邮件时填它的 message_id")]
        return [
            fn("mail_search", "在用户的 Gmail 里找邮件，返回发件人、主题、摘要和 message_id", ["query": said("Gmail 搜索语法，如 newer_than:1d、from:anna。已读和未读都会找到；用户只要未读邮件时才加 is:unread，要找草稿时才加 in:drafts"), "limit": ["type": "integer"]], ["query"]),
            fn("mail_read", "读一封邮件的正文", ["message_id": str], ["message_id"]),
            fn("mail_draft", "在 Gmail 里存一份草稿，不会发出", mail, ["to", "subject", "body"]),
            fn("mail_send", "发送邮件（每次都会先让用户看内容并确认）。用户没有明确要求发送时用 mail_draft", mail, ["to", "subject", "body"]),
            fn("calendar_list", "查看用户的日历，返回日程和 event_id", ["from": said("YYYY-MM-DD，默认今天"), "to": said("YYYY-MM-DD，含当天，默认同一天"), "query": str]),
            fn("calendar_save", "新建日程；给了 event_id 则修改它，只填要改的（每次都会先问用户）",
               ["event_id": str, "title": str, "start": said("2027-01-31T15:00；全天写 2027-01-31"), "end": said("同上；全天写最后一天"), "place": str, "notes": str,
                "guests": ["type": "array", "items": ["type": "string"], "description": "邮箱地址，会收到邀请"] as [String: Any]]),
            fn("calendar_delete", "删除日程（每次都会先问用户）", ["event_id": str], ["event_id"]),
        ]
    }

    nonisolated static func title(_ name: String) -> String {
        switch name {
        case "mail_search": return String(localized: "查找邮件")
        case "mail_read": return String(localized: "读取邮件")
        case "mail_draft": return String(localized: "存邮件草稿")
        case "mail_send": return String(localized: "发送邮件")
        case "calendar_list": return String(localized: "查看日历")
        case "calendar_save": return String(localized: "更改日历")
        default: return String(localized: "删除日程")
        }
    }

    static var permission: String {
        String(localized: "允许这个对话读取你的 Gmail 和日历，并存草稿。内容会发送给这个对话使用的模型。发送邮件和更改日历仍会每次问你。")
    }

    static func run(_ call: ToolCall, ctx: ToolContext) async -> String {
        guard connected else { return "错误：还没有连接 Google。请用户在「设置 → 邮件和日历」里连接。" }
        let a = call.args
        func text(_ key: String) -> String? { (a[key] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        /// Models also write a list as one text.
        func list(_ key: String) -> [String]? {
            (a[key] as? [String]) ?? text(key).map { $0.split(whereSeparator: { ",;".contains($0) }).map { $0.trimmingCharacters(in: .whitespaces) } }
        }
        func work<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T { try await Task.detached(operation: body).value }
        let refused = String(localized: "用户没有同意。")
        do {
            if quiet.contains(call.name) { guard await ctx.approve(call, permission) else { return refused } }
            guard let client = await client() else { return "错误：macOS 没有允许 Orkyn 读取保存的 Google 登录。请用户再试一次，在系统窗口里输入 Mac 密码并点「始终允许」。" }
            switch call.name {
            case "mail_search":
                let query = text("query") ?? "in:inbox", limit = (a["limit"] as? NSNumber)?.intValue ?? 15
                let found = try await work { try client.search(query, limit: limit) }
                guard !found.isEmpty else { return "没有找到邮件。" }
                return GoogleOffice.warning + found.map { "- \($0.unread ? "[unread] " : "")\($0.date) | \($0.from) | \($0.subject) | \($0.snippet) [message_id \($0.id)]" }.joined(separator: "\n")
            case "mail_read":
                let id = text("message_id") ?? ""
                return GoogleOffice.warning + (try await work { try client.read(id) })
            case "mail_draft", "mail_send":
                let draft = try MailDraft(to: list("to") ?? [], cc: list("cc") ?? [], subject: text("subject") ?? "", body: text("body") ?? "", reply: text("reply_to"))
                if call.name == "mail_draft" {
                    try await work { try client.saveDraft(draft) }
                    return "草稿已存在 Gmail 里，没有发出。"
                }
                guard await ctx.approve(call, String(localized: "发送这封邮件：") + "\n\n" + draft.review) else { return refused }
                try await work { try client.sendMail(draft) }
                return "邮件已发送给 " + (draft.to + draft.cc).joined(separator: ", ") + "。"
            case "calendar_list":
                let first = text("from") ?? CalendarChange.day(Date()), last = text("to") ?? first
                guard let from = CalendarChange.date(first), let until = CalendarChange.date(last), until >= from,
                      let end = Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: until)) else { return "错误：日期写成 YYYY-MM-DD。" }
                let query = text("query") ?? ""
                let events = try await work { try client.events(from: Calendar.current.startOfDay(for: from), to: end, query: query) }
                return events.isEmpty ? "这段时间没有日程。" : GoogleOffice.warning + events.map(\.line).joined(separator: "\n")
            case "calendar_save":
                let change = try CalendarChange(id: text("event_id"), title: text("title"), start: text("start"), end: text("end"),
                                                place: a["place"] as? String, notes: a["notes"] as? String, guests: list("guests"))
                var summary = String(localized: "新建日程：")
                if let id = change.id { summary = String(localized: "修改日程：") + "\n" + (try await work { try client.event(id) }).review + "\n\n" + String(localized: "改成：") }
                guard await ctx.approve(call, summary + "\n" + change.review) else { return refused }
                return "已保存：" + (try await work { try client.save(change) }).line
            case "calendar_delete":
                let id = text("event_id") ?? "", event = try await work { try client.event(id) }
                guard await ctx.approve(call, String(localized: "删除日程：") + "\n" + event.review) else { return refused }
                try await work { try client.delete(id) }
                return "已删除。"
            default: return "错误：不认识的工具 \(call.name)"
            }
        } catch ChatPostError.uncertain {
            return "错误：Google 没有回应，不确定是否已经完成。请先查看，不要直接重试。"
        } catch { return "错误：" + error.localizedDescription }
    }
}

struct OfficeSettings: View {
    @ObservedObject private var account = OfficeAccount.shared
    @State private var made = false

    var body: some View {
        PreferenceList {
            PreferenceGroup("Gmail 和 Google 日历", "envelope") {
                if account.connected {
                    Label { if let keys = account.keys { Text("已连接 \(keys.channel)") } else { Text("已连接") } } icon: { Image(systemName: "checkmark.circle.fill").foregroundStyle(PelorusTheme.live) }
                    Text("对话第一次读取邮件或日历时会问你一次。发送邮件、更改或删除日程每次都会先给你看内容。")
                        .font(.callout).foregroundStyle(PelorusTheme.subtle).fixedSize(horizontal: false, vertical: true)
                    if account.locked {
                        HStack {
                            Text("macOS 没有允许 Orkyn 读取保存的登录信息。").font(.callout).foregroundStyle(PelorusTheme.danger)
                            Button("再试一次") { Task { _ = await account.load() } }.buttonStyle(.pelorusPrimary)
                        }
                    }
                    HStack {
                        Button("断开连接", role: .destructive) { account.disconnect() }
                        Link("在 Google 撤销授权", destination: URL(string: "https://myaccount.google.com/connections")!)
                    }
                } else { setup }
                if let error = account.error { Text(verbatim: error).font(.callout).foregroundStyle(PelorusTheme.danger).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) }
            }
            if account.connected {
                PreferenceGroup("每天的摘要", "sun.max") {
                    Text("建一个 Bot，工作日 8:00 整理新邮件和当天的日程。它用你选的对话模型，只读取和写摘要。")
                        .font(.callout).foregroundStyle(PelorusTheme.subtle).fixedSize(horizontal: false, vertical: true)
                    if made { Label("已建好，可以在 Bots 页更改", systemImage: "checkmark").foregroundStyle(PelorusTheme.subtle) }
                    else { Button("建立摘要 Bot") { Self.makeDigest(); made = true }.buttonStyle(.pelorusPrimary) }
                }
            }
        }
        .task {
            if account.connected { _ = await account.load(); return }
            guard account.client.isEmpty, account.secret.isEmpty, ChatCredentials().hasGoogle, let known = await KeychainItems.load({ ChatCredentials().google() }),
                  account.client.isEmpty, account.secret.isEmpty else { return }
            (account.client, account.secret) = (known.client, known.secret)
        }
    }

    @ViewBuilder private var setup: some View {
        Text("Orkyn 用你自己的 Google Cloud 客户端登录，邮件不经过我们的服务器。只需设置一次：")
            .font(.callout).foregroundStyle(PelorusTheme.subtle).fixedSize(horizontal: false, vertical: true)
        VStack(alignment: .leading, spacing: 8) {
            step(1, "启用 Gmail 和 Google 日历", "https://console.cloud.google.com/flows/enableapi?apiid=gmail.googleapis.com,calendar-json.googleapis.com")
            step(2, "把应用设为正式发布，否则 7 天后要重新登录", "https://console.cloud.google.com/auth/audience")
            step(3, "建一个“桌面应用”客户端，把编号和密钥贴到下面", "https://console.cloud.google.com/auth/clients")
        }
        TextField("客户端编号", text: $account.client, prompt: Text(verbatim: "….apps.googleusercontent.com")).studioField()
        SecureField("客户端密钥", text: $account.secret).studioField()
        Text("登录时 Google 会提示应用未经验证，因为它是你自己建的。请勾选全部三项权限。").font(.callout).foregroundStyle(PelorusTheme.subtle).fixedSize(horizontal: false, vertical: true)
        HStack {
            Button("登录 Google") { Task { await account.connect() } }
                .buttonStyle(.pelorusPrimary).disabled(account.busy || account.client.isEmpty || account.secret.isEmpty)
            if account.busy { ProgressView().controlSize(.small); Text("在浏览器里完成登录").font(.callout).foregroundStyle(PelorusTheme.subtle) }
        }
    }

    private func step(_ number: Int, _ text: LocalizedStringKey, _ address: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(verbatim: "\(number).").monospacedDigit().foregroundStyle(PelorusTheme.subtle)
            Text(text).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Link("打开", destination: URL(string: address)!)
        }
    }

    @MainActor static func makeDigest() {
        let bots = BotOrchestrator.shared
        var bot = bots.createBot(name: String(localized: "早间摘要"), role: "Daily digest",
                                 preamble: String(localized: "查看过去 24 小时的未读邮件和今天的日程。先列出今天要回复的邮件和理由，再列今天的日程和时间冲突，最后用一两句概括其余邮件。不要发送邮件，也不要更改日历。"),
                                 project: nil, scheduleKind: .cron, cronExpression: "0 8 * * 1-5", workspaceMode: .mainCheckout)
        bot.office = true
        _ = bots.saveBot(bot)
    }
}
