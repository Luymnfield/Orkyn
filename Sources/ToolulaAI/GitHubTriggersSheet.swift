import AppKit
import SwiftUI
import ToolulaCore

/// Per-repository policy for signed `/orkyn` comments. Secrets leave the app only through an explicit copy.
struct GitHubTriggersSheet: View {
    @ObservedObject var bots: BotOrchestrator
    let gateway: String?
    @Environment(\.dismiss) private var dismiss
    @State private var repo = ""
    @State private var logins = ""
    @State private var drafts: [String: String] = [:]
    @State private var issue: String?

    private var suggestions: [String] {
        bots.boundRepositories.keys.filter { key in !bots.githubTriggers.contains { $0.id == key } }.sorted()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label("GitHub 触发", systemImage: "arrow.triangle.pull").font(.title2.weight(.semibold))
                Spacer()
                SheetCloseButton()
            }
            Text("允许的账号在 Issue 或 PR 评论开头输入命令，即可向绑定该仓库的 CLI Bot 提出请求。请求需你在“待处理”中确认。完成后先生成回复草稿，由你发布到原讨论。")
                .font(.callout).foregroundStyle(PelorusTheme.subtle).fixedSize(horizontal: false, vertical: true)
            AdaptiveScroll {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(bots.githubTriggers) { trigger in
                        row(trigger)
                    }
                    addSection
                }.padding(2)
            }
            if let error = issue ?? bots.lastError {
                Text(verbatim: error).foregroundStyle(PelorusTheme.danger).font(.caption).textSelection(.enabled)
            }
        }
        .padding(24).frame(width: 640).frame(minHeight: 240, maxHeight: 640)
        .background(PelorusTheme.canvas).tint(PelorusTheme.accent)
        .toastHost()
    }

    private func save(_ repo: String, allowed: String, command: String, auto: Bool, rotate: Bool = false) -> String? {
        do {
            let secret = try bots.saveGitHubTrigger(repo: repo, allowed: allowed.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map(String.init),
                                                    command: command, autoReply: auto, rotate: rotate)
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

    private func row(_ trigger: GitHubTrigger) -> some View {
        let bound = bots.boundRepositories[trigger.id] ?? []
        let text = Binding(get: { drafts[trigger.id] ?? trigger.allowed.joined(separator: ", ") },
                           set: { drafts[trigger.id] = $0 })
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(verbatim: trigger.repo).font(.headline.monospaced())
                Text(verbatim: trigger.command + " …").font(.caption.monospaced()).foregroundStyle(PelorusTheme.subtle)
                Spacer()
                Toggle("自动发布回复", isOn: Binding(get: { trigger.autoReply }, set: {
                    _ = save(trigger.repo, allowed: trigger.allowed.joined(separator: ","), command: trigger.command, auto: $0)
                })).toggleStyle(.switch).controlSize(.small)
            }
            if bound.isEmpty {
                Text("尚无 CLI Bot 绑定此仓库。请在 Bot 配置中添加 github 连接器，目标填写仓库名。")
                    .font(.caption).foregroundStyle(PelorusTheme.amber)
            } else {
                Text(verbatim: bound.map(\.name).joined(separator: " · ")).font(.caption).foregroundStyle(PelorusTheme.subtle)
            }
            HStack {
                TextField("允许的 GitHub 账号，用逗号分隔", text: text).textFieldStyle(.roundedBorder)
                Button("保存") {
                    if save(trigger.repo, allowed: text.wrappedValue, command: trigger.command, auto: trigger.autoReply) == nil, issue == nil {
                        drafts[trigger.id] = nil
                        ToastCenter.shared.show("已保存")
                    }
                }.disabled(drafts[trigger.id] == nil)
            }
            HStack {
                Button("复制 Secret") {
                    if let secret = bots.githubSecret(trigger.repo) { copy(secret, "Secret 已复制") }
                }
                Button("复制转发命令") {
                    if let command = forward(trigger) { copy(command, "转发命令已复制，其中包含 Secret") }
                }.disabled(gateway == nil).help(gateway == nil ? "请先启动网关" : "")
                Button("轮换 Secret") {
                    if let secret = save(trigger.repo, allowed: trigger.allowed.joined(separator: ","), command: trigger.command,
                                         auto: trigger.autoReply, rotate: true) {
                        copy(secret, "新 Secret 已复制。请同步更新 GitHub Webhook。")
                    }
                }
                Spacer()
                Button("移除", role: .destructive) { bots.removeGitHubTrigger(trigger.repo) }
            }.controlSize(.small)
        }
        .padding(16).pelorusCard(elevated: true, cornerRadius: 10)
    }

    private var addSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("添加仓库").font(.headline).padding(.top, 4)
            if !suggestions.isEmpty {
                HStack {
                    ForEach(suggestions, id: \.self) { name in
                        let shown = bots.boundRepositories[name]?.first?.connectors
                            .first { $0.kind == .github && $0.target.lowercased() == name }?.target ?? name
                        Button(shown) { repo = shown }.controlSize(.small)
                    }
                }
            }
            HStack {
                TextField("owner/name", text: $repo).textFieldStyle(.roundedBorder).frame(width: 200)
                TextField("允许的 GitHub 账号，用逗号分隔", text: $logins).textFieldStyle(.roundedBorder)
                Button("添加") {
                    let name = repo.trimmingCharacters(in: .whitespaces)
                    if let secret = save(name, allowed: logins, command: "/orkyn", auto: false) {
                        copy(secret, "已添加，Secret 已复制。在 GitHub Webhook 中使用它。")
                        repo = ""
                        logins = ""
                    }
                }.buttonStyle(.pelorusPrimary).disabled(repo.isEmpty || logins.isEmpty)
                    .keyboardShortcut(.return, modifiers: .command)
            }
        }
    }
}
