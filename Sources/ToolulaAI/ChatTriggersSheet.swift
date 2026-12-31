import SwiftUI
import ToolulaCore

extension ChatPlatform {
    /// The name as people know it here.
    var name: String { self == .feishu ? String(localized: "飞书") : title }
    var symbol: String {
        switch self {
        case .feishu: return "paperplane.fill"
        case .slack: return "number"
        case .discord: return "gamecontroller.fill"
        case .linear: return "checklist"
        }
    }
    /// Told apart by colour as well as by sign and name.
    var colors: [Color] {
        switch self {
        case .feishu: return [Color(red: 0.16, green: 0.62, blue: 0.93), Color(red: 0.12, green: 0.42, blue: 0.86)]
        case .slack: return [Color(red: 0.70, green: 0.27, blue: 0.58), Color(red: 0.48, green: 0.16, blue: 0.46)]
        case .discord: return [Color(red: 0.45, green: 0.50, blue: 0.96), Color(red: 0.31, green: 0.35, blue: 0.84)]
        case .linear: return [Color(red: 0.42, green: 0.46, blue: 0.56), Color(red: 0.25, green: 0.28, blue: 0.37)]
        }
    }
    /// How a request begins there.
    var call: String { self == .feishu ? "@Orkyn" : "!orkyn" }
}

private struct ServiceTile: View {
    let platform: ChatPlatform
    var size: CGFloat = 30

    var body: some View {
        Image(systemName: platform.symbol).font(.system(size: size * 0.45, weight: .semibold)).foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(LinearGradient(colors: platform.colors, startPoint: .topLeading, endPoint: .bottomTrailing), in: RoundedRectangle(cornerRadius: size * 0.3))
            .accessibilityHidden(true)
    }
}

/// Work from chats: services on the left, one step at a time on the right.
struct ChatTriggersSheet: View {
    @ObservedObject var bots: BotOrchestrator
    @ObservedObject private var daemon = DaemonBridge.shared
    @State var platform: ChatPlatform = .slack

    /// The service in use. Before that, the one people here are likely to have.
    static func usual(_ bots: BotOrchestrator) -> ChatPlatform {
        let here = Locale.preferredLanguages.first?.hasPrefix("zh") == true
        return ChatPlatform.allCases.filter { $0 != .linear }.first { bots.chatConnected($0) } ?? (here ? .feishu : .slack)
    }

    var body: some View {
        HStack(spacing: 0) {
            services
            PaneLine()
            ServicePage(bots: bots, platform: platform).id(platform)
        }
        .frame(width: 800, height: 600)
        .background(PelorusTheme.canvas).tint(PelorusTheme.accent)
        .toastHost()
    }

    private var services: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("聊天派活").font(TypeScale.title).padding(.horizontal, 10)
            Text("在聊天里说一句，Bot 就去做。").font(.callout).foregroundStyle(PelorusTheme.subtle).fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 10).padding(.bottom, 14)
            ForEach([ChatPlatform.feishu, .slack, .discord, .linear]) { item in
                let state = ServiceState(item, bots: bots, daemon: daemon)
                let waiting = daemon.chatKnocks.filter { $0.message.platform == item }.count
                Button { platform = item } label: {
                    HStack(spacing: 11) {
                        ServiceTile(platform: item)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(verbatim: item.name).fontWeight(.medium)
                            state.text.font(.caption).foregroundStyle(state.problem ? PelorusTheme.danger : PelorusTheme.subtle).lineLimit(1)
                        }
                        Spacer(minLength: 0)
                        if waiting > 0 {
                            Text(verbatim: String(waiting)).font(.caption.weight(.semibold)).foregroundStyle(PelorusTheme.onAccent)
                                .padding(.horizontal, 7).padding(.vertical, 2).background(PelorusTheme.accent, in: Capsule())
                                .accessibilityLabel(Text("\(String(waiting)) 条消息在等你"))
                        } else if state.live { StatusDot(color: PelorusTheme.live, pulsing: false) }
                    }
                    .padding(.horizontal, 10).padding(.vertical, 8)
                    .background(platform == item ? PelorusTheme.navSelected : .clear, in: RoundedRectangle(cornerRadius: 11))
                    .contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityAddTraits(platform == item ? .isSelected : [])
            }
            Spacer()
            Label { Text("每件事都先由你确认，才会开始做。").fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: "checkmark.shield") }
                .font(.caption).foregroundStyle(PelorusTheme.subtle).padding(.horizontal, 10)
        }
        .padding(.horizontal, 12).padding(.vertical, 22).frame(width: 226).background(PelorusTheme.sidebar)
    }
}

/// How a service is doing, in a few words.
@MainActor
struct ServiceState {
    var text: Text
    var live = false
    var problem = false
    var waiting = false
    var reason: String?

    init(_ platform: ChatPlatform, bots: BotOrchestrator, daemon: DaemonBridge) {
        text = Text("未连接")
        guard bots.chatConnected(platform) else { return }
        guard daemon.isRunning else { text = Text("后台服务没有运行"); problem = true; return }
        switch daemon.chatStates[platform] ?? .off {
        case .connected: text = Text("已连接"); live = true
        case .connecting: text = Text("正在连接…"); waiting = true
        case .failed(let why): text = Text("连接出了问题"); problem = true; reason = why
        case .off:
            if platform == .linear, !bots.chatTriggers.contains(where: { $0.platform == .linear }) { text = Text("还没选团队") }
            else { text = Text("正在连接…"); waiting = true }
        }
    }
}

private struct ServicePage: FormPage {
    @ObservedObject var bots: BotOrchestrator
    let platform: ChatPlatform
    @ObservedObject private var daemon = DaemonBridge.shared
    @ObservedObject private var feishu = FeishuConnect.shared
    @State private var token = ""
    @State private var second = ""
    @State private var channel = ""
    @State private var label = ""
    @State private var people = ""
    @State private var chosen: String?
    @State private var choice: [String: String] = [:]
    @State private var open = false
    @State private var removal = false
    @State private var issue: String?

    private var connected: Bool { bots.chatConnected(platform) }
    private var triggers: [ChatTrigger] { bots.chatTriggers.filter { $0.platform == platform } }
    private var knocks: [ChatKnock] { daemon.chatKnocks.filter { $0.message.platform == platform } }
    /// Only these can work on code.
    private var able: [BotRecord] { bots.bots.filter { $0.enabled && $0.projectId != nil && $0.runner.executableName != nil } }

    var body: some View {
        VStack(spacing: 0) {
            header.task(id: connected) { if platform == .discord, connected { await bots.loadInvite() } }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let text = issue ?? (platform == .feishu ? feishu.error : nil) { problem(text) }
                    if connected {
                        ForEach(knocks) { knock($0) }
                        if triggers.isEmpty && knocks.isEmpty { next }
                        if !triggers.isEmpty { chats; example }
                        if platform != .feishu { byHand }
                    } else {
                        ChatPreview(platform: platform)
                        if platform == .feishu { scan } else { steps }
                    }
                }.padding(.horizontal, 24).padding(.top, 4).padding(.bottom, 24)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .confirmationDialog(Text("断开 \(platform.name)？"), isPresented: $removal, titleVisibility: .visible) {
            Button("断开连接", role: .destructive) { bots.disconnectChat(platform) }
        } message: {
            Text(platform == .linear ? "密钥会从此 Mac 移除，“任务”页的 Linear 也会一起断开。" : "密钥会从此 Mac 移除。\(platform.name) 里的机器人还在，不需要时请到那边删除。")
        }
    }

    private var header: some View {
        let state = ServiceState(platform, bots: bots, daemon: daemon)
        return HStack(spacing: 13) {
            ServiceTile(platform: platform, size: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: platform.name).font(TypeScale.title)
                HStack(spacing: 6) {
                    if state.waiting { ProgressView().controlSize(.mini) }
                    (state.reason.map { Text(verbatim: $0) } ?? state.text).font(.callout)
                        .foregroundStyle(state.problem ? PelorusTheme.danger : state.live ? PelorusTheme.live : PelorusTheme.subtle).lineLimit(2)
                }
            }
            Spacer()
            if connected {
                if !daemon.isRunning { Button("启动") { daemon.startIfNeeded() }.buttonStyle(.pelorusPrimary) }
                Menu {
                    Button("断开连接", role: .destructive) { removal = true }
                } label: { Image(systemName: "ellipsis.circle").accessibilityLabel(Text("更多")) }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).tint(PelorusTheme.ink).fixedSize()
            }
            SheetCloseButton()
        }.padding(.horizontal, 24).padding(.vertical, 20)
    }

    private func problem(_ text: String) -> some View {
        Label { Text(verbatim: text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: "exclamationmark.triangle") }
            .foregroundStyle(PelorusTheme.danger)
    }

    // MARK: Connect

    @ViewBuilder private var scan: some View {
        if let page = feishu.page {
            SettingsPanel {
                HStack(alignment: .top, spacing: 18) {
                    if let image = PhoneShare.code(page.absoluteString) {
                        Image(nsImage: image).interpolation(.none).resizable().frame(width: 196, height: 196)
                            .padding(8).background(.white, in: RoundedRectangle(cornerRadius: 12)).accessibilityLabel(Text("连接飞书的二维码"))
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        Text("用手机飞书扫一扫").font(TypeScale.section)
                        hint("确认后，你的飞书里会多一个叫 Orkyn 的机器人。它只能看到发给它的消息、群名和群成员的名字。")
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("等你在手机上确认…").foregroundStyle(PelorusTheme.subtle)
                        }
                        HStack(spacing: 12) {
                            Link(destination: page) { Text("在浏览器里打开") }.foregroundStyle(PelorusTheme.accentText)
                            Button("取消") { feishu.cancel() }.buttonStyle(.studioSoft)
                        }
                    }
                }
            }
        } else {
            HStack(spacing: 14) {
                Button { feishu.start() } label: {
                    HStack(spacing: 8) {
                        if feishu.busy { ProgressView().controlSize(.small) } else { Image(systemName: "qrcode.viewfinder") }
                        Text("用飞书扫码连接")
                    }
                }.buttonStyle(.pelorusPrimary).disabled(feishu.busy)
                Text("有些公司需要管理员批准。").font(.callout).foregroundStyle(PelorusTheme.subtle)
            }
            SettingsPanel {
                fold("使用自己建的应用", "slider.horizontal.3", $open)
                if open {
                    hint("在飞书开放平台建一个企业自建应用，打开机器人功能，用长连接订阅 im.message.receive_v1，然后发布。")
                    field("App ID") { TextField("App ID", text: $second, prompt: Text(verbatim: "cli_…")).softField() }
                    field("App Secret") { SecureField("App Secret", text: $token).softField().onSubmit(connect) }
                    finish
                }
            }
        }
    }

    private var steps: some View {
        SettingsPanel {
            switch platform {
            case .slack:
                step(1, "建一个 Slack 应用", "名字和权限都已经填好，一路确认，再点 Install to Workspace。") { go("去创建", ChatCredentials.slackSetup) }
                step(2, "粘贴 App-Level Token", "在 Basic Information 页的 App-Level Tokens 里生成，权限选 connections:write。") {}
                secret("xapp-…", $second)
                step(3, "粘贴 Bot Token", "在 OAuth & Permissions 页可以复制。") {}
                secret("xoxb-…", $token)
            case .discord:
                step(1, "建一个 Discord 应用", "在 Bot 页打开 Message Content Intent，再点 Reset Token。") { go("去创建", URL(string: "https://discord.com/developers/applications")!) }
                step(2, "粘贴 Bot Token", "连上后，这里会给你一个邀请它进服务器的按钮。") {}
                secret("Bot Token", $token)
            case .linear, .feishu:
                step(1, "建一个 API 密钥", "在 Linear 设置的 Security & access 页。以后的回复会用你的名字发出。") { go("去创建", URL(string: "https://linear.app/settings/account/security")!) }
                step(2, "粘贴密钥", "“任务”页里的 Linear 也用这一个。") {}
                secret("lin_api_…", $token)
            }
            finish
        }
    }

    private func step<Value: View>(_ number: Int, _ name: LocalizedStringKey, _ text: LocalizedStringKey, @ViewBuilder _ action: () -> Value) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(verbatim: String(number)).font(.callout.weight(.semibold)).foregroundStyle(PelorusTheme.accentText)
                .frame(width: 24, height: 24).background(PelorusTheme.navSelected, in: Circle())
            VStack(alignment: .leading, spacing: 3) {
                Text(name).fontWeight(.medium)
                Text(text).font(.callout).foregroundStyle(PelorusTheme.subtle).fixedSize(horizontal: false, vertical: true)
            }.padding(.top, 2)
            Spacer(minLength: 8)
            action()
        }
    }
    private func go(_ name: LocalizedStringKey, _ url: URL) -> some View {
        Link(destination: url) { Label(name, systemImage: "arrow.up.right") }.buttonStyle(.studioSoft)
    }
    private func secret(_ example: String, _ text: Binding<String>) -> some View {
        SecureField("密钥", text: text, prompt: Text(verbatim: example)).softField().onSubmit(connect).padding(.leading, 36)
    }

    private var pair: Bool { platform == .slack || platform == .feishu }
    private var filled: Bool { !token.isEmpty && (!pair || !second.isEmpty) }
    private var finish: some View {
        HStack {
            Label("密钥只保存在本机钥匙串", systemImage: "lock").font(.caption).foregroundStyle(PelorusTheme.subtle)
            Spacer()
            Button("连接", action: connect).buttonStyle(.pelorusPrimary).disabled(!filled)
        }
    }

    private func connect() {
        guard filled else { return }
        act {
            try bots.connectChat(platform, botToken: token, appToken: pair ? second : nil)
            token = ""
            second = ""
            open = false
        }
    }

    // MARK: Connected

    /// The one thing left to do.
    private var next: some View {
        VStack(spacing: 12) {
            Image(systemName: platform == .linear ? "person.3" : "bubble.left.and.text.bubble.right").font(.system(size: 30, weight: .light)).foregroundStyle(PelorusTheme.accentText)
            Text(platform == .linear ? "选一个 Linear 团队" : "还差一步：跟它说句话").font(TypeScale.section)
            Group {
                switch platform {
                case .feishu: Text("在飞书里搜索 Orkyn，给它发一句话；或者把它拉进群里，@它说一句。")
                case .slack: Text("在频道里先发 /invite @Orkyn，再发下面这样的一句话。")
                case .discord: Text("先邀请它进你的服务器，再在频道里发下面这样的一句话。")
                case .linear: Text("在下面填团队和可以派活的人。之后在这个团队的 issue 里评论就行。")
                }
            }.foregroundStyle(PelorusTheme.subtle).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            if platform == .discord, let url = bots.discordInvite {
                Link(destination: url) { Text("邀请到服务器") }.buttonStyle(.pelorusPrimary)
            }
            if platform != .linear {
                sample
                Text("收到后会显示在这里，由你决定交给谁。").font(.callout).foregroundStyle(PelorusTheme.tertiary)
            }
        }.frame(maxWidth: .infinity).padding(.vertical, 26).padding(.horizontal, 20)
            .background(PelorusTheme.surface, in: RoundedRectangle(cornerRadius: 15))
            .overlay(RoundedRectangle(cornerRadius: 15).stroke(PelorusTheme.border))
    }

    /// A message to copy.
    private var sample: some View {
        let call = triggers.first?.command ?? platform.call, task = String(localized: "修复导入时的重复照片")
        return HStack(spacing: 10) {
            Text(verbatim: platform == .feishu ? "@Orkyn" : call).fontWeight(.semibold).foregroundStyle(PelorusTheme.accentText) + Text(verbatim: " " + task)
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString((platform == .feishu ? "" : call + " ") + task, forType: .string)
                ToastCenter.shared.show("已复制")
            } label: { Image(systemName: "doc.on.doc") }.buttonStyle(.plain).foregroundStyle(PelorusTheme.subtle).accessibilityLabel(Text("复制"))
        }.padding(.horizontal, 14).padding(.vertical, 9).background(PelorusTheme.userBubble, in: RoundedRectangle(cornerRadius: 14))
    }

    private var example: some View {
        HStack(spacing: 12) {
            Text(platform == .linear ? "在 issue 里这样评论：" : "在聊天里这样说：").foregroundStyle(PelorusTheme.subtle)
            sample
            Spacer(minLength: 0)
            if platform == .discord, let url = bots.discordInvite { Link(destination: url) { Text("邀请到服务器") }.foregroundStyle(PelorusTheme.accentText) }
        }.font(.callout)
    }

    private func knock(_ item: ChatKnock) -> some View {
        let message = item.message, bound = bots.boundBots(platform, channel: message.channel)
        let bot = choice[item.id] ?? able.first?.id
        return VStack(alignment: .leading, spacing: 13) {
            HStack(alignment: .top, spacing: 12) {
                face(message.authorName)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        if message.authorName.isEmpty { Text("有人找 Orkyn").fontWeight(.semibold) } else { Text(verbatim: message.authorName).fontWeight(.semibold) }
                        Text(verbatim: place(message)).foregroundStyle(PelorusTheme.subtle).lineLimit(1)
                    }
                    Text(verbatim: item.text).lineLimit(4).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 13).padding(.vertical, 9).background(PelorusTheme.userBubble, in: RoundedRectangle(cornerRadius: 14))
                }
            }
            if bound.isEmpty && able.isEmpty { noBot } else {
                HStack(spacing: 10) {
                    if bound.isEmpty { Text("交给").foregroundStyle(PelorusTheme.subtle); picker(Binding(get: { bot }, set: { choice[item.id] = $0 })) }
                    else { Text("由 \(bound.map(\.name).joined(separator: " · ")) 接手").foregroundStyle(PelorusTheme.subtle) }
                    Spacer()
                    Button("忽略") { daemon.dismiss(item) }.buttonStyle(.studioSoft)
                    Button("允许") { act { try bots.welcome(item, bot: bound.isEmpty ? bot : nil, label: message.direct ? place(message) : message.place) } }.buttonStyle(.pelorusPrimary)
                }
                Text(message.direct ? "以后可以直接在这个私聊里派活。" : "以后这个人可以在这里派活，不用再问你。").font(.caption).foregroundStyle(PelorusTheme.tertiary)
            }
        }
        .padding(18).frame(maxWidth: .infinity, alignment: .leading)
        .background(PelorusTheme.surface, in: RoundedRectangle(cornerRadius: 15))
        .overlay(RoundedRectangle(cornerRadius: 15).stroke(PelorusTheme.accent.opacity(0.5)))
    }

    private var noBot: some View {
        hint("还没有能做这件事的 Bot。先建一个，并给它选好项目和 Claude Code 或 Codex 这样的编程工具。")
    }

    private func face(_ name: String) -> some View {
        Group {
            if let first = name.first { Text(verbatim: String(first).uppercased()).font(.callout.weight(.semibold)) } else { Image(systemName: "person.fill") }
        }.foregroundStyle(PelorusTheme.accentText).frame(width: 32, height: 32).background(PelorusTheme.navSelected, in: Circle()).accessibilityHidden(true)
    }

    private func picker(_ bot: Binding<String?>) -> some View {
        Picker("交给", selection: bot) { ForEach(able) { Text(verbatim: $0.name).tag(Optional($0.id)) } }.labelsHidden().fixedSize()
    }

    private func place(_ message: ChatInbound) -> String {
        if let known = triggers.first(where: { $0.channel == message.channel }) { return known.name }
        if message.direct { return String(localized: "私聊") }
        return !message.place.isEmpty ? message.place : platform == .feishu ? String(localized: "群聊") : message.channel
    }

    private var chats: some View {
        SettingsPanel {
            Text(platform == .linear ? "可以派活的团队" : "可以派活的聊天").font(TypeScale.section)
            ForEach(triggers) { trigger in
                if trigger.id != triggers.first?.id { FineRule() }
                chat(trigger)
            }
        }
    }

    private func chat(_ trigger: ChatTrigger) -> some View {
        let bound = bots.boundBots(platform, channel: trigger.channel)
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: trigger.name).fontWeight(.medium).lineLimit(1).help(Text(verbatim: trigger.channel))
                Group {
                    if bound.isEmpty { Text("没有 Bot 接手").foregroundStyle(PelorusTheme.amber) }
                    else { Text("由 \(bound.map(\.name).joined(separator: " · ")) 接手").foregroundStyle(PelorusTheme.subtle) }
                }.font(.caption).lineLimit(1)
            }
            Spacer()
            Picker("回复", selection: Binding(get: { trigger.autoReply }, set: { save(trigger, trigger.allowed, $0) })) {
                Text("回复先给我看").tag(false)
                Text("做完直接回复").tag(true)
            }.labelsHidden().fixedSize()
            Menu {
                Section("可以派活的人") {
                    ForEach(trigger.allowed, id: \.self) { person in
                        Button { withdraw(person, trigger) } label: { Text("不再允许 \(name(person))") }
                    }
                }
                if bound.isEmpty, !able.isEmpty {
                    Section("交给") {
                        ForEach(able) { bot in
                            Button { act { try bots.openChat(platform, channel: trigger.channel, label: "", people: [], bot: bot.id) } } label: { Text(verbatim: bot.name) }
                        }
                    }
                }
                Divider()
                Button("移除", role: .destructive) { bots.removeChatTrigger(trigger) }
            } label: { Label { Text(verbatim: String(trigger.allowed.count)) } icon: { Image(systemName: "person.2") }.labelStyle(.titleAndIcon).accessibilityLabel(Text("\(trigger.allowed.count) 人可以派活")) }
                .menuStyle(.borderlessButton).tint(PelorusTheme.ink).fixedSize()
        }
    }

    private var byHand: some View {
        let linear = platform == .linear, shown = linear && triggers.isEmpty
        let bound = bots.boundBots(platform, channel: linear ? channel.uppercased() : channel)
        return SettingsPanel {
            if !shown { fold(linear ? "再加一个团队或人" : "用 ID 添加", "plus.circle", $open) }
            if shown || open {
                HStack(alignment: .top, spacing: 12) {
                    field(linear ? "团队 key" : "频道 ID") {
                        TextField("频道", text: $channel, prompt: Text(verbatim: linear ? "ENG" : platform == .slack ? "C0123ABCD" : "223456789012345678")).softField()
                    }
                    field("显示名称（可选）") { TextField("显示名称（可选）", text: $label, prompt: Text(verbatim: "")).softField() }
                }
                field(linear ? "可以派活的人（邮箱，用逗号分隔）" : "可以派活的人（成员 ID，用逗号分隔）") {
                    TextField("成员", text: $people, prompt: Text(verbatim: linear ? "ann@example.com" : platform == .slack ? "U0123ABCD" : "123456789012345678")).softField()
                }
                if linear { hint("团队 key 是 issue 编号的前缀，例如 ENG-123 里的 ENG。") }
                if able.isEmpty && bound.isEmpty { noBot } else {
                    HStack(spacing: 10) {
                        if bound.isEmpty { Text("交给").foregroundStyle(PelorusTheme.subtle); picker(Binding(get: { chosen ?? able.first?.id }, set: { chosen = $0 })) }
                        Spacer()
                        Button("添加") {
                            act {
                                try bots.openChat(platform, channel: channel, label: label, people: people.split { $0 == "," || $0 == "，" || $0.isWhitespace }.map(String.init),
                                                  bot: chosen ?? able.first?.id)
                                channel = ""; label = ""; people = ""; open = false
                            }
                        }.buttonStyle(.pelorusPrimary).disabled(channel.isEmpty || people.isEmpty)
                    }
                }
            }
        }
    }

    private func name(_ person: String) -> String { bots.chatNames[person] ?? (platform == .feishu ? "…" + person.suffix(6) : person) }

    private func withdraw(_ person: String, _ trigger: ChatTrigger) {
        let rest = trigger.allowed.filter { $0 != person }
        if rest.isEmpty { bots.removeChatTrigger(trigger) } else { save(trigger, rest, trigger.autoReply) }
    }

    private func save(_ trigger: ChatTrigger, _ allowed: [String], _ auto: Bool) {
        act { try bots.saveChatTrigger(platform: platform, channel: trigger.channel, label: trigger.label, allowed: allowed, command: trigger.command, autoReply: auto) }
    }

    private func act(_ work: () throws -> Void) {
        do { try work(); issue = nil } catch { issue = error.localizedDescription }
    }
}

/// What it looks like in the chat, before anything is connected.
private struct ChatPreview: View {
    let platform: ChatPlatform

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                Text(verbatim: "A").font(.caption.weight(.bold)).foregroundStyle(.white).frame(width: 28, height: 28).background(Color.orange.gradient, in: Circle())
                bubble(Text(verbatim: platform.call).fontWeight(.semibold).foregroundStyle(PelorusTheme.accentText) + Text(verbatim: " " + String(localized: "修复导入时的重复照片")), PelorusTheme.surface)
            }
            HStack(alignment: .top, spacing: 10) {
                Image(nsImage: PelorusTheme.appIcon).resizable().frame(width: 28, height: 28)
                bubble(Text("修好了：同一张照片只会导入一次。改了 2 个文件，测试都通过。"), PelorusTheme.navSelected)
            }
        }
        .padding(18).frame(maxWidth: .infinity, alignment: .leading)
        .background(LinearGradient(colors: platform.colors.map { $0.opacity(0.13) }, startPoint: .topLeading, endPoint: .bottomTrailing), in: RoundedRectangle(cornerRadius: 15))
        .accessibilityElement(children: .combine)
    }

    private func bubble(_ text: Text, _ fill: Color) -> some View {
        text.fixedSize(horizontal: false, vertical: true).padding(.horizontal, 13).padding(.vertical, 9).background(fill, in: RoundedRectangle(cornerRadius: 14))
    }
}
