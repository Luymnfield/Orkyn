import SwiftUI
import ToolulaCore

/// Chat models served by an installed agent CLI with its own login: `cli:<provider>/<model>`.
/// An empty model uses the CLI's configured default.
enum CLIChatModel {
    struct Option: Identifiable, Hashable {
        let id: String
        let name: String
        var detail = ""
    }

    static let prefix = "cli:"

    static func id(_ provider: NativeAgent, _ model: String) -> String { "\(prefix)\(provider.rawValue)/\(model)" }

    static func parse(_ id: String) -> (provider: NativeAgent, model: String)? {
        guard id.hasPrefix(prefix) else { return nil }
        let parts = id.dropFirst(prefix.count).split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard let provider = parts.first.flatMap({ NativeAgent(rawValue: String($0)) }) else { return nil }
        return (provider, parts.count > 1 ? String(parts[1]) : "")
    }

    @MainActor
    static func options(_ provider: NativeAgent) -> [Option] {
        let fallback = Option(id: id(provider, ""), name: String(localized: "CLI 默认"), detail: String(localized: "用命令行里设置的模型"))
        switch provider {
        case .claude:
            return [fallback] + [("claude-opus-5-5", "Opus 5.5"), ("claude-sonnet-5-5", "Sonnet 5.5"),
                                 ("claude-fable-5-2", "Fable 5.2"), ("claude-haiku-5-5", "Haiku 5.5")]
                .map { Option(id: id(provider, $0.0), name: $0.1) }
        case .codex:
            return [fallback] + BotProfiles(layout: CoreBridge.shared.layout).models()
                .map { Option(id: id(provider, $0.slug), name: $0.name, detail: $0.summary) }
        case .gemini:
            return [fallback, Option(id: id(provider, "pro"), name: "Gemini Pro"),
                    Option(id: id(provider, "flash"), name: "Gemini Flash")]
        }
    }

    @MainActor
    static func name(_ id: String) -> String? {
        guard let (provider, model) = parse(id) else { return nil }
        if model.isEmpty { return provider.name }
        return options(provider).first { $0.id == id }?.name ?? model
    }

    static func icon(_ provider: NativeAgent) -> String {
        switch provider {
        case .claude: return "staroflife.fill"
        case .codex: return "hexagon"
        case .gemini: return "sparkle"
        }
    }

    /// Model for new chats: the last pick in the chat picker, if it still exists.
    @MainActor
    static var defaultChatModel: String {
        if let pick = UserDefaults.standard.string(forKey: "chatPick"),
           parse(pick) != nil || ModelManager.shared.model(pick) != nil { return pick }
        return ModelManager.shared.chatModel
    }

    /// Runs the prompt in a Code page session for the chat's folder. Returns an error to show, if any.
    @MainActor
    static func handOff(_ id: String, prompt: String, directory: String, start: Bool = true) -> String? {
        guard let (provider, model) = parse(id) else { return nil }
        guard provider.executable != nil else {
            return String(localized: "没有找到 \(provider.name) 命令行。请先安装并登录。")
        }
        let wb = WorkbenchState.shared
        let path = URL(fileURLWithPath: directory).standardizedFileURL.path
        func match() -> WorktreeRecord? {
            wb.worktrees.first { URL(fileURLWithPath: $0.path).standardizedFileURL.path == path }
        }
        if match() == nil {
            wb.addProject(path: path, kind: path == NSHomeDirectory() ? .folder : nil)
            if let error = wb.lastError { return error }
        }
        guard let tree = match(), let db = CoreBridge.shared.database else {
            return String(localized: "无法打开这个文件夹：\(path)")
        }
        wb.selectedWorktreeId = tree.id
        do {
            var session = AgentSession(worktreeId: tree.id, provider: provider)
            try db.saveAgentSession(session)
            session = try AgentRuntime(store: db).setModel(model, for: session)
            wb.openAgent(provider, id: session.id)
            guard let controller = try AgentWorkspace.shared.controller(id: session.id, worktree: tree) else {
                return String(localized: "无法打开会话。")
            }
            controller.draft = prompt
            if start { controller.send() }
            return controller.warning
        } catch {
            return error.localizedDescription
        }
    }
}

/// Orca-style picker: search on top, sources on the left, models on the right, effort at the bottom.
struct ModelPickerPanel: View {
    @ObservedObject var models = ModelManager.shared
    let selection: String
    @Binding var reasoning: String
    let pick: (String) -> Void
    let manage: () -> Void

    private enum Source: Hashable {
        case local, api(String), cli(NativeAgent)
    }

    @State private var source: Source = .local
    @State private var query = ""
    @State private var installed: [NativeAgent] = []
    @State private var cliOptions: [NativeAgent: [CLIChatModel.Option]] = [:]
    @FocusState private var searching: Bool

    private var apiNames: [String] {
        var seen = Set<String>()
        return models.cloudModels.map(\.providerName).filter { seen.insert($0).inserted }
    }

    private var sources: [Source] {
        [.local] + apiNames.map { .api($0) } + installed.map { .cli($0) }
    }

    private func title(_ source: Source) -> String {
        switch source {
        case .local: return String(localized: "本机")
        case .api(let name): return name
        case .cli(let provider): return provider.name
        }
    }

    @ViewBuilder private func mark(_ source: Source) -> some View {
        switch source {
        case .local: Image(systemName: "desktopcomputer")
        case .api(let name):
            ProviderMark(name: name, size: 17)
                .overlay(alignment: .bottomTrailing) {
                    Image(systemName: "cloud.fill").font(.system(size: 8))
                        .foregroundStyle(PelorusTheme.accent).padding(1)
                        .background(PelorusTheme.surface, in: Circle()).offset(x: 4, y: 3)
                }
        case .cli(let provider): ProviderMark(name: provider.name, size: 17)
        }
    }

    private func options(_ source: Source) -> [CLIChatModel.Option] {
        switch source {
        case .local:
            return models.localChatModels.map { .init(id: $0.id, name: $0.displayName, detail: $0.vision ? String(localized: "能看图") : "") }
        case .api(let name):
            return models.cloudModels.filter { $0.providerName == name }
                .map { .init(id: $0.id, name: $0.remoteName, detail: $0.vision ? String(localized: "能看图") : "") }
        case .cli(let provider):
            return cliOptions[provider] ?? []
        }
    }

    private var rows: [(Source, CLIChatModel.Option)] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        if q.isEmpty { return options(source).map { (source, $0) } }
        return sources.flatMap { s in
            options(s).filter { ($0.name + " " + $0.id + " " + title(s)).lowercased().contains(q) }.map { (s, $0) }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(PelorusTheme.tertiary)
                TextField("搜索所有模型…", text: $query)
                    .textFieldStyle(.plain)
                    .focused($searching)
            }
            .padding(.horizontal, 12).padding(.vertical, 9)
            Divider()
            HStack(spacing: 0) {
                ScrollView {
                    VStack(spacing: 4) {
                        ForEach(sources, id: \.self) { s in
                            Button {
                                source = s
                                query = ""
                            } label: {
                                mark(s)
                                    .font(.system(size: 14, weight: .medium))
                                    .frame(width: 32, height: 32)
                                    .background(
                                        s == source && query.isEmpty ? PelorusTheme.navSelected : .clear,
                                        in: RoundedRectangle(cornerRadius: 8)
                                    )
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help(Text(verbatim: title(s)))
                            .accessibilityLabel(Text(verbatim: title(s)))
                        }
                    }.padding(6)
                }.frame(width: 46)
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        if query.isEmpty {
                            Text(verbatim: title(source))
                                .font(.caption.weight(.semibold)).foregroundStyle(PelorusTheme.tertiary)
                                .padding(.horizontal, 12).padding(.top, 8).padding(.bottom, 4)
                        }
                        ForEach(rows, id: \.1.id) { s, option in
                            row(option, source: s)
                        }
                        if rows.isEmpty {
                            Text(source == .local && query.isEmpty ? "本机还没有对话模型" : "没有匹配的模型")
                                .font(.callout).foregroundStyle(.secondary)
                                .padding(12)
                        }
                    }
                }
            }
            .frame(height: 300)
            Divider()
            footer
        }
        .frame(width: 440)
        .onAppear {
            if let (provider, _) = CLIChatModel.parse(selection) {
                source = .cli(provider)
            } else if let m = models.model(selection), m.isCloud {
                source = .api(m.providerName)
            }
            searching = true
            installed = NativeAgent.allCases.filter { $0.executable != nil }
            for provider in installed { cliOptions[provider] = CLIChatModel.options(provider) }
        }
    }

    private func row(_ option: CLIChatModel.Option, source s: Source) -> some View {
        Button { pick(option.id) } label: {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: option.name).foregroundStyle(PelorusTheme.ink)
                    let detail = query.isEmpty ? option.detail : title(s)
                    if !detail.isEmpty {
                        Text(verbatim: detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer()
                if option.id == selection {
                    Image(systemName: "checkmark").font(.caption.weight(.semibold))
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 7)
            .background(option.id == selection ? PelorusTheme.ink.opacity(0.06) : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var footer: some View {
        HStack(spacing: 10) {
            if let (provider, _) = CLIChatModel.parse(selection) {
                Text("用本机 \(provider.name) 的登录。发送后在代码页打开会话。")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("思考").font(.caption).foregroundStyle(.secondary)
                Picker("思考", selection: $reasoning) {
                    Text("快").tag("none")
                    Text("低").tag("low")
                    Text("中").tag("medium")
                    Text("高").tag("high")
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 180)
            }
            Spacer()
            Button("添加 API…", action: manage)
                .buttonStyle(.link).font(.caption)
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
    }
}
