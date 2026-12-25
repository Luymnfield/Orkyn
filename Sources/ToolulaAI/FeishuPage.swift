import SwiftUI
import ToolulaCore

extension ChatPlatform {
    /// The name as people know it here.
    var name: String { self == .feishu ? String(localized: "飞书") : title }
}

/// Waits for the scan. It goes on when the sheet closes, because the owner may already be confirming on the phone.
@MainActor
final class FeishuConnect: ObservableObject {
    static let shared = FeishuConnect()

    @Published private(set) var page: URL?
    @Published private(set) var busy = false
    @Published var error: String?
    private var work: Task<Void, Never>?

    func start() {
        cancel()
        busy = true
        work = Task {
            do {
                let setup = try await FeishuSetup.begin()
                try Task.checkCancellation()
                page = setup.page
                let keys = try await setup.keys()
                try Task.checkCancellation()
                try BotOrchestrator.shared.connectFeishu(keys)
                ToastCenter.shared.show("飞书已连接", icon: "checkmark.circle.fill")
            } catch {
                if Task.isCancelled { return }
                self.error = error.localizedDescription
            }
            page = nil
            busy = false
        }
    }

    func cancel() {
        work?.cancel()
        work = nil
        page = nil
        busy = false
        error = nil
    }

    #if TOOLULA_SELFTEST
    func stand(_ url: URL?) { page = url; busy = url != nil }
    #endif
}

struct FeishuPage: FormPage {
    @ObservedObject var bots: BotOrchestrator
    @ObservedObject private var daemon = DaemonBridge.shared
    @ObservedObject private var setup = FeishuConnect.shared
    @State private var advanced = false
    @State private var id = ""
    @State private var secret = ""
    @State private var choice: [String: String] = [:]
    @State private var issue: String?
    @State private var removal = false

    private var triggers: [ChatTrigger] { bots.chatTriggers.filter { $0.platform == .feishu } }
    private var knocks: [ChatKnock] { daemon.chatKnocks.filter { $0.message.platform == .feishu } }
    /// Only these can work on code.
    private var able: [BotRecord] { bots.bots.filter { $0.enabled && $0.projectId != nil && $0.runner.executableName != nil } }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let text = issue ?? setup.error {
                Label { Text(verbatim: text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: "exclamationmark.triangle") }
                    .foregroundStyle(PelorusTheme.danger)
            }
            if bots.chatConnected(.feishu) {
                connected
                ForEach(knocks) { knock($0) }
                if !triggers.isEmpty { chats }
            } else if let page = setup.page { scan(page) } else { invitation; own }
        }
    }

    // MARK: Connect

    private var invitation: some View {
        SettingsPanel {
            title("在飞书里给 Bot 派活", "message")
            hint("在飞书里给 Orkyn 发消息，或在群里 @它，任务就会到这台 Mac。先由你确认，再开始做。")
            Button { setup.start() } label: {
                HStack(spacing: 8) { if setup.busy { ProgressView().controlSize(.small) }; Text("用飞书扫码连接") }
            }.buttonStyle(.pelorusPrimary).disabled(setup.busy)
        }
    }

    private func scan(_ page: URL) -> some View {
        SettingsPanel {
            HStack(alignment: .top, spacing: 20) {
                if let image = PhoneShare.code(page.absoluteString) {
                    Image(nsImage: image).interpolation(.none).resizable().frame(width: 220, height: 220)
                        .padding(8).background(.white, in: RoundedRectangle(cornerRadius: 12)).accessibilityLabel(Text("连接飞书的二维码"))
                }
                VStack(alignment: .leading, spacing: 10) {
                    title("用手机飞书扫一扫", "qrcode.viewfinder")
                    hint("在手机上确认，就会在你的飞书里建好一个叫 Orkyn 的机器人。它只能看到发给它的消息、群名和群成员的名字。")
                    hint("有些公司需要管理员批准。")
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("等你在手机上确认…").foregroundStyle(PelorusTheme.subtle)
                    }
                    HStack(spacing: 12) {
                        Link(destination: page) { Text("在浏览器里打开") }.foregroundStyle(PelorusTheme.accentText)
                        Button("取消") { setup.cancel() }.buttonStyle(.studioSoft)
                    }
                }
            }
        }
    }

    private var own: some View {
        SettingsPanel {
            fold("使用自己建的应用", "slider.horizontal.3", $advanced)
            if advanced {
                hint("在飞书开放平台建一个企业自建应用，打开机器人功能，用长连接订阅 im.message.receive_v1，然后发布。")
                field("App ID") { TextField("App ID", text: $id, prompt: Text(verbatim: "cli_…")).softField() }
                field("App Secret") { SecureField("App Secret", text: $secret).softField() }
                HStack {
                    Label("密钥只保存在本机钥匙串", systemImage: "lock").font(.caption).foregroundStyle(PelorusTheme.subtle)
                    Spacer()
                    Button("连接") { act { try bots.connectChat(.feishu, botToken: secret, appToken: id); id = ""; secret = "" } }
                        .buttonStyle(.studioSoft).disabled(id.isEmpty || secret.isEmpty)
                }
            }
        }
    }

    // MARK: Connected

    private var status: (Text, Color, Bool) {
        guard daemon.isRunning else { return (Text("已保存，但后台服务没有运行"), PelorusTheme.amber, false) }
        switch daemon.chatStates[.feishu] ?? .off {
        case .connected: return (Text("飞书已连接"), PelorusTheme.live, false)
        case .connecting, .off: return (Text("正在连接…"), PelorusTheme.amber, true)
        case .failed(let reason): return (Text(verbatim: reason), PelorusTheme.danger, false)
        }
    }

    private var connected: some View {
        let (text, color, pulsing) = status
        return SettingsPanel {
            HStack(spacing: 8) {
                StatusDot(color: color, pulsing: pulsing)
                text.font(TypeScale.section).lineLimit(2)
                Spacer()
                Button("断开", role: .destructive) { removal = true }.buttonStyle(.studioSoft)
            }
            if triggers.isEmpty && knocks.isEmpty {
                hint("下一步：在飞书里搜索 Orkyn，给它发一句话；或者把它拉进群里，@它说一句。收到后会显示在这里，由你决定交给谁。")
            }
        }
        .confirmationDialog(Text("断开飞书？"), isPresented: $removal, titleVisibility: .visible) {
            Button("断开连接", role: .destructive) { bots.disconnectChat(.feishu) }
        } message: { Text("密钥会从此 Mac 移除。飞书里的机器人还在，要删除请到飞书开放平台。") }
    }

    private func knock(_ item: ChatKnock) -> some View {
        let message = item.message, bound = bots.boundBots(.feishu, channel: message.channel)
        let bot = choice[item.id] ?? able.first?.id
        return SettingsPanel {
            HStack(spacing: 8) {
                title("有人找 Orkyn", "hand.wave")
                Spacer()
                Text(verbatim: place(message)).font(.callout).foregroundStyle(PelorusTheme.subtle).lineLimit(1)
            }
            Text(verbatim: (message.authorName.isEmpty ? "" : message.authorName + "：") + message.text).lineLimit(3).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12).background(PelorusTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: 10))
            if bound.isEmpty && able.isEmpty {
                hint("还没有能做这件事的 Bot。先建一个，并给它选好项目和 Claude Code 或 Codex 这样的编程工具。")
            } else {
                HStack(spacing: 12) {
                    if bound.isEmpty {
                        Text("交给")
                        Picker("交给", selection: Binding(get: { bot }, set: { choice[item.id] = $0 })) {
                            ForEach(able) { Text(verbatim: $0.name).tag(Optional($0.id)) }
                        }.labelsHidden().fixedSize()
                    } else { Text(verbatim: bound.map(\.name).joined(separator: " · ")).foregroundStyle(PelorusTheme.subtle) }
                    Spacer()
                    Button("忽略") { daemon.dismiss(item) }.buttonStyle(.studioSoft)
                    Button("允许") { act { try bots.welcome(item, bot: bound.isEmpty ? bot : nil, label: place(message)) } }.buttonStyle(.pelorusPrimary)
                }
                hint(message.direct ? "以后你可以直接在这个私聊里派活。每件事仍要你在“待处理”里确认。" : "以后这个人可以在这个群里 @Orkyn 派活。每件事仍要你在“待处理”里确认。")
            }
        }
    }

    private func place(_ message: ChatInbound) -> String {
        if let known = triggers.first(where: { $0.channel == message.channel }) { return known.name }
        return message.direct ? String(localized: "私聊") : message.place.isEmpty ? String(localized: "群聊") : message.place
    }

    private var chats: some View {
        SettingsPanel {
            title("可以派活的地方", "bubble.left.and.bubble.right")
            ForEach(triggers) { trigger in
                let bound = bots.boundBots(.feishu, channel: trigger.channel)
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: trigger.name).fontWeight(.medium).lineLimit(1)
                        Group {
                            if bound.isEmpty { Text("没有 Bot 接手") } else { Text("由 \(bound.map(\.name).joined(separator: " · ")) 接手") }
                        }.font(.caption).foregroundStyle(bound.isEmpty ? PelorusTheme.amber : PelorusTheme.subtle).lineLimit(1)
                    }
                    Spacer()
                    Menu {
                        ForEach(trigger.allowed, id: \.self) { person in
                            Button { withdraw(person, trigger) } label: { Text("不再允许 \(name(person))") }
                        }
                    } label: { Text("\(trigger.allowed.count) 人可以派活") }.menuStyle(.borderlessButton).tint(PelorusTheme.ink).fixedSize()
                    Toggle("自动回复", isOn: Binding(get: { trigger.autoReply }, set: { on in save(trigger, trigger.allowed, on) }))
                        .toggleStyle(.switch).controlSize(.small).help(Text("做完后直接把结果发回飞书，不再等你检查。"))
                    Button { bots.removeChatTrigger(trigger) } label: { Image(systemName: "xmark") }
                        .buttonStyle(.plain).foregroundStyle(PelorusTheme.subtle).accessibilityLabel(Text("移除"))
                }
            }
        }
    }

    private func name(_ person: String) -> String { bots.chatNames[person] ?? "…" + person.suffix(6) }

    private func withdraw(_ person: String, _ trigger: ChatTrigger) {
        let rest = trigger.allowed.filter { $0 != person }
        if rest.isEmpty { bots.removeChatTrigger(trigger) } else { save(trigger, rest, trigger.autoReply) }
    }

    private func save(_ trigger: ChatTrigger, _ allowed: [String], _ auto: Bool) {
        act { try bots.saveChatTrigger(platform: .feishu, channel: trigger.channel, label: trigger.label, allowed: allowed, command: trigger.command, autoReply: auto) }
    }

    private func act(_ work: () throws -> Void) {
        do { try work(); issue = nil } catch { issue = error.localizedDescription }
    }
}
