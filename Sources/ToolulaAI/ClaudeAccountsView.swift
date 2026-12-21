import SwiftUI
import ToolulaCore

struct ClaudeAccountsView: View {
    @State private var policy = ClaudeRouting()
    @State private var accounts: [ClaudeAccount] = []
    @State private var editing = false
    @State private var name = ""
    @State private var secret = ""
    @State private var removal: ClaudeAccount?
    @State private var issue: String?
    private var db: ClaudeAccounts? { CoreBridge.shared.database.map(ClaudeAccounts.init) }

    var body: some View {
        VStack(spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Claude 账号").font(.title2.weight(.semibold))
                    Label("凭据仅保存在本机钥匙串", systemImage: "lock").font(.caption).foregroundStyle(PelorusTheme.subtle)
                }
                Spacer()
                Button { editing = true } label: { Label("添加账号", systemImage: "plus") }
                    .buttonStyle(.pelorusPrimary)
            }
            VStack(alignment: .leading, spacing: 8) {
                Toggle("Claude Code 使用下方账号", isOn: toggle(\.managed))
                Toggle("官方 Anthropic 云端对话共用下方 API Key", isOn: toggle(\.cloud))
                Divider()
                Toggle("API 余额不足时切换到下一个密钥", isOn: toggle(\.automatic))
                if policy.managed && policy.automatic {
                    Text("全部余额不足时，后台任务每 15 分钟重试。添加或恢复可用账号后会提前继续。")
                        .fixedSize(horizontal: false, vertical: true).font(.caption)
                }
                Text("按列表顺序尝试。切换会把本次请求交给下一个账号并可能产生费用。限流、登录失败或已经开始执行时不会重试。")
                    .fixedSize(horizontal: false, vertical: true).font(.caption).foregroundStyle(PelorusTheme.subtle)
            }.toggleStyle(.switch).controlSize(.small).padding(16)
                .background(PelorusTheme.surface, in: RoundedRectangle(cornerRadius: 10))
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(accounts) { account in
                        row(account)
                        Divider()
                    }
                }
            }
            .overlay {
                if accounts.isEmpty {
                    Text("可添加多个 Anthropic API Key。订阅账号请在官方 CLI 登录。").foregroundStyle(PelorusTheme.subtle)
                }
            }
            if let issue, !editing { Text(verbatim: issue).foregroundStyle(PelorusTheme.amber).textSelection(.enabled) }
        }
        .padding(20).foregroundStyle(PelorusTheme.ink).background(PelorusTheme.canvas)
        .onAppear { perform { _ in } }
        .sheet(isPresented: $editing, onDismiss: { name = ""; secret = ""; issue = nil }) { form }
        .alert("移除 Claude 账号？", isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
               presenting: removal) { item in
            Button("移除", role: .destructive) { perform { try $0.remove(item.id) } }
            Button("取消", role: .cancel) {}
        } message: { item in Text(verbatim: item.label) }
    }

    private func row(_ account: ClaudeAccount) -> some View {
        HStack(spacing: 12) {
            Image(systemName: account.kind == .api ? "key" : "person.crop.circle")
                .foregroundStyle(PelorusTheme.accentText).frame(width: 26)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: account.label).fontWeight(.medium).lineLimit(1)
                if account.kind == .login {
                    Text("旧令牌无法使用。关闭此项以恢复 API 调度。").font(.caption).foregroundStyle(PelorusTheme.amber)
                } else { Text(verbatim: "API Key").font(.caption).foregroundStyle(PelorusTheme.subtle) }
            }
            Spacer()
            if account.kind == .api {
                if account.depleted {
                    Text("余额不足").foregroundStyle(PelorusTheme.amber).font(.caption)
                    Button("恢复") { perform { try $0.setDepleted(account.id, false) } }
                } else if account.enabled && account.id == accounts.first(where: { $0.kind == .api && $0.enabled && (!policy.automatic || !$0.depleted) })?.id {
                    Text("优先").font(.caption.weight(.medium)).foregroundStyle(PelorusTheme.accentText)
                }
            }
            if account.kind == .api || account.enabled {
                Toggle("启用账号", isOn: Binding(get: { account.enabled }, set: { value in
                    perform { try $0.enable(account.id, value) }
                })).labelsHidden().toggleStyle(.switch).controlSize(.small)
            }
            Menu {
                if account.kind == .api { Button("设为首选") { perform { try $0.prefer(account.id) } } }
                Button("移除", role: .destructive) { removal = account }
            } label: { Image(systemName: "ellipsis") }
            .menuStyle(.borderlessButton).tint(PelorusTheme.ink).fixedSize().accessibilityLabel(Text("管理账号"))
        }.padding(.vertical, 12).padding(.horizontal, 6)
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("添加账号").font(.headline)
            TextField("账号名称", text: $name)
            SecureField("Anthropic API Key", text: $secret)
            if let issue { Text(verbatim: issue).foregroundStyle(PelorusTheme.amber) }
            HStack {
                Spacer()
                Button("取消") { editing = false }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    perform { try $0.add(label: name, kind: .api, secret: secret) }
                    if issue == nil { secret = ""; editing = false }
                }.keyboardShortcut(.defaultAction).disabled(name.isEmpty || secret.isEmpty)
            }
        }.textFieldStyle(.roundedBorder).padding(24).frame(width: 420)
    }

    private func toggle(_ key: WritableKeyPath<ClaudeRouting, Bool>) -> Binding<Bool> {
        Binding(get: { policy[keyPath: key] }, set: { value in
            perform { pool in
                var next = try pool.routing()
                next[keyPath: key] = value
                try pool.save(next)
            }
        })
    }

    private func perform(_ action: (ClaudeAccounts) throws -> Void) {
        do {
            guard let db else { throw ClaudeAccounts.Failure.unavailable }
            try action(db)
            policy = try db.routing()
            accounts = try db.list()
            issue = nil
        } catch { issue = error.localizedDescription }
    }
}
