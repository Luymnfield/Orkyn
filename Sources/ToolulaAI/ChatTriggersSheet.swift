import SwiftUI
import ToolulaCore

/// Feishu, Slack, Discord and Linear: one outbound connection per service, then per-channel (or per-team) member lists.
struct ChatTriggersSheet: View {
    @ObservedObject var bots: BotOrchestrator
    @ObservedObject private var daemon = DaemonBridge.shared
    @State var platform: ChatPlatform = .slack
    @State private var botToken = ""
    @State private var appToken = ""
    @State private var channel = ""
    @State private var label = ""
    @State private var members = ""
    @State private var drafts: [String: String] = [:]
    @State private var issue: String?

    private var triggers: [ChatTrigger] { bots.chatTriggers.filter { $0.platform == platform } }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label("消息触发", systemImage: "bubble.left.and.bubble.right").font(.title2.weight(.semibold))
                Spacer()
                SheetCloseButton()
            }
            Text(platform == .feishu ? "在聊天里把事情交给 Bot。做完后先写好回复，由你检查后发回去。" : "允许的成员在频道或 Linear 评论里以命令开头发消息，即可向绑定的 CLI Bot 提出请求。请求需你在“待处理”中确认。完成后先生成回复草稿，由你回复到原讨论串。")
                .font(.callout).foregroundStyle(PelorusTheme.subtle).fixedSize(horizontal: false, vertical: true)
            Picker("", selection: $platform) {
                ForEach([ChatPlatform.feishu, .slack, .discord, .linear]) { Text(verbatim: $0.name).tag($0) }
            }.pickerStyle(.segmented).labelsHidden().frame(width: 380)
            AdaptiveScroll {
                if platform == .feishu { FeishuPage(bots: bots).padding(2) } else {
                    VStack(alignment: .leading, spacing: 12) {
                        connection
                        ForEach(triggers) { row($0) }
                        addSection
                    }.padding(2)
                }
            }
            if let error = issue ?? bots.lastError {
                Text(verbatim: error).foregroundStyle(PelorusTheme.danger).font(.caption).textSelection(.enabled)
            }
        }
        .padding(24).frame(width: 640).frame(minHeight: 300, maxHeight: 680)
        .background(PelorusTheme.canvas).tint(PelorusTheme.accent)
        .toastHost()
        .onChange(of: platform) { botToken = ""; appToken = ""; channel = ""; label = ""; members = ""; issue = nil }
    }

    /// The service in use. Before that, the one people here are likely to have.
    static func usual(_ bots: BotOrchestrator) -> ChatPlatform {
        let here = Locale.preferredLanguages.first?.hasPrefix("zh") == true
        return ChatPlatform.allCases.filter { $0 != .linear }.first { bots.chatConnected($0) } ?? (here ? .feishu : .slack)
    }

    // MARK: Connection

    private var status: (String, Color, Bool) {
        guard bots.chatConnected(platform) else { return (String(localized: "未连接"), PelorusTheme.tertiary, false) }
        guard daemon.isRunning else { return (String(localized: "令牌已保存 · 网关未运行"), PelorusTheme.amber, false) }
        switch daemon.chatStates[platform] ?? .off {
        case .connected: return (String(localized: "已连接"), PelorusTheme.live, false)
        case .connecting: return (String(localized: "正在连接…"), PelorusTheme.amber, true)
        case .failed(let reason): return (reason, PelorusTheme.danger, false)
        case .off:
            return (triggers.isEmpty ? String(localized: "令牌已保存 · 添加频道后连接") : String(localized: "等待连接"),
                    PelorusTheme.tertiary, false)
        }
    }

    private var connection: some View {
        let (text, color, pulsing) = status
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                StatusDot(color: color, pulsing: pulsing)
                Text(verbatim: text).font(.headline).lineLimit(2)
                Spacer()
                if bots.chatConnected(platform) {
                    Button("断开", role: .destructive) { bots.disconnectChat(platform) }.buttonStyle(.studioSoft).controlSize(.small)
                }
            }
            if !bots.chatConnected(platform) {
                Text(setupHelp)
                    .font(.caption).foregroundStyle(PelorusTheme.subtle).fixedSize(horizontal: false, vertical: true)
                if platform == .slack {
                    SecureField("App-Level Token（xapp-…）", text: $appToken).softField()
                }
                HStack {
                    SecureField(tokenPrompt, text: $botToken).softField()
                    Button("连接") {
                        do {
                            try bots.connectChat(platform, botToken: botToken, appToken: platform == .slack ? appToken : nil)
                            botToken = ""; appToken = ""; issue = nil
                            ToastCenter.shared.show("令牌已保存到钥匙串", icon: "key.fill")
                        } catch { issue = error.localizedDescription }
                    }
                    .buttonStyle(.pelorusPrimary)
                    .disabled(botToken.isEmpty || (platform == .slack && appToken.isEmpty))
                }
                Text(platform == .linear
                     ? "密钥只保存在本机钥匙串，与 Linear 收件箱共用。Orkyn 每 30 秒拉取新评论，不需要公网地址。"
                     : "令牌只保存在本机钥匙串。Orkyn 主动连接服务，不需要公网地址。")
                    .font(.caption).foregroundStyle(PelorusTheme.tertiary)
            }
        }
        .padding(16).pelorusCard(elevated: true, cornerRadius: 10)
    }

    private var setupHelp: LocalizedStringKey {
        switch platform {
        case .slack: return "在 api.slack.com/apps 创建应用：开启 Socket Mode 并生成带 connections:write 的 App-Level Token；在 Event Subscriptions 订阅 message.channels（私有频道加 message.groups）；Bot Token 需要 chat:write 和 channels:history。把应用加入频道后粘贴两个令牌。"
        case .discord: return "在 Discord Developer Portal 创建应用，于 Bot 页开启 Message Content Intent 并重置令牌；用 OAuth2 URL Generator 勾选 bot 与 Send Messages、Read Message History 邀请到服务器。"
        case .feishu: return ""
        case .linear: return "在 Linear 的 Settings → Security & access → API keys 创建个人 API 密钥。回复会以你的账号发在原评论下。"
        }
    }

    private var tokenPrompt: String {
        switch platform {
        case .slack: return "Bot Token（xoxb-…）"
        case .discord: return "Bot Token"
        case .feishu: return ""
        case .linear: return String(localized: "API 密钥（lin_api_…）")
        }
    }

    // MARK: Channels

    private func split(_ text: String) -> [String] {
        text.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map(String.init)
    }

    private func save(_ trigger: ChatTrigger, allowed: [String]? = nil, auto: Bool? = nil) -> Bool {
        do {
            try bots.saveChatTrigger(platform: trigger.platform, channel: trigger.channel, label: trigger.label,
                                     allowed: allowed ?? trigger.allowed, command: trigger.command, autoReply: auto ?? trigger.autoReply)
            issue = nil
            return true
        } catch {
            issue = error.localizedDescription
            return false
        }
    }

    private func row(_ trigger: ChatTrigger) -> some View {
        let bound = bots.boundBots(trigger.platform, channel: trigger.channel)
        let text = Binding(get: { drafts[trigger.id] ?? trigger.allowed.joined(separator: ", ") },
                           set: { drafts[trigger.id] = $0 })
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(verbatim: (trigger.platform == .linear ? "" : "#") + trigger.name).font(.headline)
                if !trigger.label.isEmpty {
                    Text(verbatim: trigger.channel).font(.caption.monospaced()).foregroundStyle(PelorusTheme.tertiary)
                }
                Text(verbatim: trigger.command + " …").font(.caption.monospaced()).foregroundStyle(PelorusTheme.subtle)
                Spacer()
                Toggle("自动回复", isOn: Binding(get: { trigger.autoReply }, set: { _ = save(trigger, auto: $0) }))
                    .toggleStyle(.switch).controlSize(.small)
            }
            if bound.isEmpty {
                Text(trigger.platform == .linear
                     ? "尚无 CLI Bot 绑定此团队。请在 Bot 配置中添加 linear 连接器，目标填写团队 key。"
                     : "尚无 CLI Bot 绑定此频道。请在 Bot 配置中添加 \(trigger.platform.rawValue) 连接器，目标填写频道 ID。")
                    .font(.caption).foregroundStyle(PelorusTheme.amber)
            } else {
                Text(verbatim: bound.map(\.name).joined(separator: " · ")).font(.caption).foregroundStyle(PelorusTheme.subtle)
            }
            HStack {
                TextField(trigger.platform == .linear ? "允许的成员邮箱，用逗号分隔" : "允许的成员 ID，用逗号分隔", text: text).softField()
                Button("保存") {
                    if save(trigger, allowed: split(text.wrappedValue)) {
                        drafts[trigger.id] = nil
                        ToastCenter.shared.show("已保存")
                    }
                }.disabled(drafts[trigger.id] == nil)
                Button("移除", role: .destructive) { bots.removeChatTrigger(trigger) }
            }.controlSize(.small)
        }
        .padding(16).pelorusCard(elevated: true, cornerRadius: 10)
    }

    private var addSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(platform == .linear ? "添加团队" : "添加频道").font(.headline).padding(.top, 4)
            let suggestions = bots.suggestedChannels(platform)
            if !suggestions.isEmpty {
                HStack { ForEach(suggestions, id: \.self) { id in Button(id) { channel = id }.buttonStyle(.studioSoft).controlSize(.small) } }
            }
            HStack {
                TextField(channelPrompt, text: $channel)
                    .softField().frame(width: 190)
                TextField("显示名称（可选）", text: $label).softField().frame(width: 140)
                TextField(platform == .linear ? "允许的成员邮箱" : "允许的成员 ID", text: $members).softField()
                Button("添加") {
                    do {
                        try bots.saveChatTrigger(platform: platform, channel: channel, label: label, allowed: split(members),
                                                 command: "!orkyn", autoReply: false)
                        channel = ""; label = ""; members = ""; issue = nil
                        ToastCenter.shared.show(platform == .linear ? "已添加团队" : "已添加频道")
                    } catch { issue = error.localizedDescription }
                }.buttonStyle(.pelorusPrimary).disabled(channel.isEmpty || members.isEmpty)
                    .keyboardShortcut(.return, modifiers: .command)
            }
            Text(addHelp)
                .font(.caption).foregroundStyle(PelorusTheme.tertiary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var channelPrompt: String {
        switch platform {
        case .slack: return String(localized: "频道 ID，如 C0123ABCD")
        case .discord: return String(localized: "频道 ID")
        case .feishu: return ""
        case .linear: return String(localized: "团队 key，如 ENG")
        }
    }

    private var addHelp: LocalizedStringKey {
        switch platform {
        case .slack: return "频道 ID 在频道详情底部；成员 ID 在个人资料 ⋯ → 复制成员 ID。消息以 !orkyn 开头，例如 “!orkyn 修复导入时的重复照片”。"
        case .discord: return "开启开发者模式后，右键频道或成员即可复制 ID。消息以 !orkyn 开头，例如 “!orkyn 修复导入时的重复照片”。"
        case .feishu: return ""
        case .linear: return "团队 key 是该团队 issue 编号的前缀，如 ENG-123 中的 ENG。在 issue 下评论 “!orkyn 修复导入时的重复照片”，Bot 会收到 issue 标题作为上下文，回复发在该评论下。"
        }
    }
}
