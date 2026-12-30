import AppKit
import SwiftUI
import ToolulaCore

/// Work from GitHub comments: which repositories, who may ask and which Bot answers.
/// Secrets leave the app only through an explicit copy.
struct GitHubTriggersSheet: FormPage {
    @ObservedObject var bots: BotOrchestrator
    let gateway: String?
    var newBot: () -> Void = {}
    @State private var repo = ""
    @State private var logins = ""
    @State private var chosen: String?
    @State private var drafts: [String: String] = [:]
    @State private var adding = false
    @State private var connecting: String?
    @State private var removal: GitHubTrigger?
    @State private var issue: String?

    /// Only these can work on code.
    private var able: [BotRecord] { bots.bots.filter { $0.enabled && $0.projectId != nil && $0.runner.executableName != nil } }
    /// Repositories that Bots already name, written as the user wrote them.
    private var suggestions: [String] {
        bots.boundRepositories.filter { key, _ in !bots.githubTriggers.contains { $0.id == key } }.map { key, found in
            found.first?.connectors.first { $0.kind == .github && $0.target.lowercased() == key }?.target ?? key
        }.sorted()
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 13) {
                Image(systemName: "arrow.triangle.branch").font(.system(size: 17, weight: .semibold)).foregroundStyle(PelorusTheme.accentText)
                    .frame(width: 40, height: 40).background(PelorusTheme.navSelected, in: RoundedRectangle(cornerRadius: 12)).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("GitHub 派活").font(TypeScale.title)
                    Text("在 Issue 或 PR 下留言，Bot 就去做。").font(.callout).foregroundStyle(PelorusTheme.subtle)
                }
                Spacer()
                SheetCloseButton()
            }.padding(.horizontal, 24).padding(.vertical, 20)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let text = issue ?? bots.lastError {
                        Label { Text(verbatim: text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: "exclamationmark.triangle") }
                            .foregroundStyle(PelorusTheme.danger)
                    }
                    if bots.githubTriggers.isEmpty { example }
                    ForEach(bots.githubTriggers) { card($0) }
                    add
                    Label("每件事都先由你确认，才会开始做。", systemImage: "checkmark.shield").font(.caption).foregroundStyle(PelorusTheme.subtle)
                }.padding(.horizontal, 24).padding(.top, 4).padding(.bottom, 24)
            }
        }
        .frame(width: 660, height: 600)
        .background(PelorusTheme.canvas).tint(PelorusTheme.accent)
        .toastHost()
        .confirmationDialog(Text("移除 \(removal?.repo ?? "")？"), isPresented: Binding { removal != nil } set: { if !$0 { removal = nil } },
                            titleVisibility: .visible, presenting: removal) { trigger in
            Button("移除", role: .destructive) { bots.removeGitHubTrigger(trigger.repo) }
        } message: { _ in Text("之后那里的留言不再交给 Bot。GitHub 上的内容不会改变。") }
    }

    /// What a request looks like on GitHub.
    private var example: some View {
        HStack(alignment: .top, spacing: 11) {
            Text(verbatim: "A").font(.callout.weight(.semibold)).foregroundStyle(PelorusTheme.accentText)
                .frame(width: 30, height: 30).background(PelorusTheme.navSelected, in: Circle())
            VStack(alignment: .leading, spacing: 5) {
                Text(verbatim: "Ann").font(.callout.weight(.semibold))
                (Text(verbatim: "/orkyn ").font(.callout.monospaced()).foregroundStyle(PelorusTheme.accentText) + Text("导入照片时会出现重复，帮忙看一下原因。"))
            }
            Spacer(minLength: 0)
        }
        .padding(16).background(PelorusTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: 15)).accessibilityElement(children: .combine)
    }

    // MARK: A repository

    private func card(_ trigger: GitHubTrigger) -> some View {
        let bound = bots.boundRepositories[trigger.id] ?? []
        let people = Binding(get: { drafts[trigger.id] ?? trigger.allowed.joined(separator: ", ") }, set: { drafts[trigger.id] = $0 })
        let open = Binding(get: { connecting == trigger.id }, set: { connecting = $0 ? trigger.id : nil })
        return SettingsPanel {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: trigger.repo).font(TypeScale.section).textSelection(.enabled)
                    Group {
                        if bound.isEmpty { Text("没有 Bot 接手").foregroundStyle(PelorusTheme.amber) }
                        else { Text("由 \(bound.map(\.name).joined(separator: " · ")) 接手").foregroundStyle(PelorusTheme.subtle) }
                    }.font(.callout).lineLimit(1)
                }
                Spacer()
                if bound.isEmpty, !able.isEmpty {
                    Menu("选一个 Bot") { ForEach(able) { bot in Button { bots.assign(bot, repository: trigger.repo) } label: { Text(verbatim: bot.name) } } }.fixedSize()
                }
                Picker("回复", selection: Binding(get: { trigger.autoReply }, set: { _ = save(trigger, people: trigger.allowed.joined(separator: ","), auto: $0) })) {
                    Text("回复先给我看").tag(false)
                    Text("做完直接回复").tag(true)
                }.labelsHidden().fixedSize()
                Menu {
                    Button("复制密钥") { if let secret = bots.githubSecret(trigger.repo) { copy(secret, "密钥已复制") } }
                    Button("换一把新密钥") {
                        if let secret = save(trigger, people: trigger.allowed.joined(separator: ","), auto: trigger.autoReply, rotate: true) {
                            copy(secret, "新密钥已复制，旧的不能再用。请重新连接 GitHub。")
                        }
                    }
                    Divider()
                    Button("移除…", role: .destructive) { removal = trigger }
                } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).tint(PelorusTheme.ink).fixedSize().accessibilityLabel(Text("更多"))
            }
            if able.isEmpty, bound.isEmpty { noBot }
            field("可以派活的人（GitHub 用户名，用逗号分隔）") {
                HStack {
                    TextField("可以派活的人", text: people, prompt: Text(verbatim: "ann, bo")).softField()
                    if drafts[trigger.id] != nil {
                        Button("保存") {
                            _ = save(trigger, people: people.wrappedValue, auto: trigger.autoReply)
                            if issue == nil { drafts[trigger.id] = nil; ToastCenter.shared.show("已保存") }
                        }.buttonStyle(.pelorusPrimary)
                    }
                }
            }
            FineRule()
            GitHubWatchControl(repo: trigger.repo, number: nil)
            fold("高级设置 · Webhook 转发", "link", open)
            if open.wrappedValue {
                hint("这里需要 GitHub 的命令行工具 gh，并且你是仓库的管理员。")
                step(1, "只做一次：安装转发工具") { Button("复制命令") { copy("gh extension install cli/gh-webhook", "已复制，请粘贴到终端运行") } }
                step(2, "在终端运行，开着时就能收到留言") {
                    Button("复制命令") { if let command = forward(trigger) { copy(command, "已复制，其中包含密钥，请不要发给别人") } }.disabled(gateway == nil)
                }
                step(3, "在 Issue 或 PR 下留言，以 \(trigger.command) 开头") { EmptyView() }
                if gateway == nil { hint("后台服务没有运行。请在 Bots 页底部的“高级”里启动它。") }
            }
        }
    }

    private func step<Action: View>(_ number: Int, _ text: LocalizedStringKey, @ViewBuilder _ action: () -> Action) -> some View {
        HStack(spacing: 11) {
            Text(verbatim: String(number)).font(.caption.weight(.semibold)).foregroundStyle(PelorusTheme.accentText)
                .frame(width: 22, height: 22).background(PelorusTheme.navSelected, in: Circle())
            Text(text).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            action().buttonStyle(.studioSoft)
        }
    }

    private var noBot: some View {
        HStack(spacing: 12) {
            hint("还没有能做这件事的 Bot。先建一个，并给它选好项目和 Claude Code 或 Codex 这样的编程工具。")
            Spacer(minLength: 0)
            Button("新建 Bot", action: newBot).buttonStyle(.pelorusPrimary)
        }
    }

    // MARK: Add

    private var add: some View {
        let first = bots.githubTriggers.isEmpty
        let name = Self.repository(repo)
        let bound = bots.boundRepositories[name.lowercased()] ?? []
        return SettingsPanel {
            if first { title("选一个仓库", "plus.circle") } else { fold("再加一个仓库", "plus.circle", $adding) }
            if first || adding {
                if able.isEmpty { noBot } else {
                    field("仓库") { TextField("仓库", text: $repo, prompt: Text("名称或网址，例如 studio/photoshelf")).softField() }
                    if !suggestions.isEmpty, repo.isEmpty {
                        HStack { ForEach(suggestions.prefix(3), id: \.self) { item in Button { repo = item } label: { Text(verbatim: item) }.buttonStyle(.studioSoft).controlSize(.small) } }
                    }
                    field("可以派活的人（GitHub 用户名，用逗号分隔）") { TextField("可以派活的人", text: $logins, prompt: Text(verbatim: "ann, bo")).softField() }
                    HStack(spacing: 10) {
                        if bound.isEmpty {
                            Text("交给").foregroundStyle(PelorusTheme.subtle)
                            Picker("交给", selection: Binding(get: { chosen ?? able.first?.id }, set: { chosen = $0 })) {
                                ForEach(able) { Text(verbatim: $0.name).tag(Optional($0.id)) }
                            }.labelsHidden().fixedSize()
                        } else { Text("由 \(bound.map(\.name).joined(separator: " · ")) 接手").foregroundStyle(PelorusTheme.subtle).lineLimit(1) }
                        Spacer()
                        Button("添加") { create(name, bot: bound.isEmpty ? able.first { $0.id == chosen } ?? able.first : nil) }
                            .buttonStyle(.pelorusPrimary).disabled(name.isEmpty || logins.trimmingCharacters(in: .whitespaces).isEmpty)
                            .keyboardShortcut(.return, modifiers: .command)
                    }
                }
            }
        }
    }

    /// Takes the name or a pasted address.
    static func repository(_ text: String) -> String {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let range = text.range(of: "github.com/") else { return text }
        let parts = text[range.upperBound...].split(whereSeparator: { "/?#".contains($0) }).prefix(2).joined(separator: "/")
        return parts.hasSuffix(".git") ? String(parts.dropLast(4)) : parts
    }

    private func create(_ name: String, bot: BotRecord?) {
        guard !bots.githubTriggers.contains(where: { $0.id == name.lowercased() }) else { issue = String(localized: "这个仓库已经添加过了。"); return }
        do {
            _ = try bots.saveGitHubTrigger(repo: name, allowed: words(logins), command: "/orkyn", autoReply: false)
            if let bot { bots.assign(bot, repository: name) }
            issue = nil; repo = ""; logins = ""; adding = false
            connecting = nil
        } catch { issue = error.localizedDescription }
    }

    private func words(_ text: String) -> [String] {
        text.split(whereSeparator: { $0 == "," || $0 == "，" || $0.isWhitespace }).map { $0.hasPrefix("@") ? String($0.dropFirst()) : String($0) }
    }

    private func save(_ trigger: GitHubTrigger, people: String, auto: Bool, rotate: Bool = false) -> String? {
        do {
            let secret = try bots.saveGitHubTrigger(repo: trigger.repo, allowed: words(people), command: trigger.command, autoReply: auto, rotate: rotate)
            issue = nil
            return secret
        } catch {
            issue = error.localizedDescription
            return nil
        }
    }

    private func copy(_ text: String, _ message: LocalizedStringKey) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        ToastCenter.shared.show(message, icon: "doc.on.doc.fill")
    }

    private func forward(_ trigger: GitHubTrigger) -> String? {
        guard let gateway, let secret = bots.githubSecret(trigger.repo) else { return nil }
        return "gh webhook forward --repo=\(trigger.repo) --events=issue_comment --url=\(gateway)/v1/webhooks/github --secret=\(secret)"
    }
}
