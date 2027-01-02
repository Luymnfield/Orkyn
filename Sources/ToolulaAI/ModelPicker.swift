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
    static func models(_ provider: NativeAgent, profile: String? = nil) -> [AgentModel] {
        AgentModels.shared.list(provider, profile: profile)
    }

    @MainActor
    static func model(_ id: String, profile: String? = nil) -> AgentModel? {
        guard let (provider, model) = parse(id) else { return nil }
        return models(provider, profile: profile).first { $0.id == model || ($0.resolved != nil && $0.resolved == model) }
    }

    @MainActor
    static func options(_ provider: NativeAgent, profile: String? = nil) -> [Option] {
        let listed = models(provider, profile: profile)
        let standard = listed.first { $0.id.isEmpty }
        let fallback = Option(id: id(provider, ""), name: String(localized: "CLI 默认"),
                              detail: standard?.summary ?? String(localized: "用命令行里设置的模型"))
        return [fallback] + listed.filter { !$0.id.isEmpty }.map { Option(id: id(provider, $0.id), name: $0.name, detail: $0.summary) }
    }

    @MainActor
    static func name(_ id: String) -> String? {
        guard let (provider, model) = parse(id) else { return nil }
        return model.isEmpty ? provider.name : Self.model(id)?.name ?? model
    }

    static func effortName(_ effort: String?) -> String {
        switch effort {
        case nil: return String(localized: "默认")
        case "low": return String(localized: "低")
        case "medium": return String(localized: "中")
        case "high": return String(localized: "高")
        case "xhigh": return String(localized: "极高")
        case "max": return String(localized: "最高")
        case "persistent": return String(localized: "持续")
        case let other?: return other.capitalized
        }
    }

    /// Model and effort on one line, for the composer.
    @MainActor
    static func label(_ id: String, effort: String?) -> String? {
        name(id).map { effort == nil ? $0 : $0 + " · " + effortName(effort) }
    }

    static var defaultEffort: String? { UserDefaults.standard.string(forKey: "chatEffort") }

    static func icon(_ provider: NativeAgent) -> String {
        switch provider {
        case .claude: return "staroflife.fill"
        case .codex: return "hexagon"
        case .gemini: return "sparkle"
        case .antigravity: return "mountain.2"
        case .kimi: return "moon.stars"
        case .deepseek: return "water.waves"
        case .opencode: return "curlybraces"
        case .copilot: return "airplane"
        case .grok: return "bolt"
        case .muse: return "infinity"
        }
    }

    /// Model for new chats: the last pick in the chat picker, if it still exists.
    @MainActor
    static var defaultChatModel: String {
        if let pick = UserDefaults.standard.string(forKey: "chatPick"),
           parse(pick) != nil || ModelManager.shared.model(pick) != nil { return pick }
        return ModelManager.shared.chatModel
    }

    /// The conversation whose CLI is already starting for the Chat page.
    @MainActor private static var standby: (provider: NativeAgent, tree: WorktreeRecord, session: UUID)?

    @MainActor
    private static func worktree(_ directory: String) -> WorktreeRecord? {
        let path = URL(fileURLWithPath: directory).standardizedFileURL.path
        return WorkbenchState.shared.worktrees.first { URL(fileURLWithPath: $0.path).standardizedFileURL.path == path }
    }

    /// Starts the CLI while the message is still being typed. Folders that are not in the sidebar yet are left alone.
    @MainActor
    static func prepare(_ id: String, effort: String?, directory: String) {
        guard let (provider, model) = parse(id), let tree = worktree(directory), let db = CoreBridge.shared.database else {
            return discardPrepared()
        }
        do {
            if standby?.provider != provider || standby?.tree.id != tree.id {
                discardPrepared()
                var session = AgentSession(worktreeId: tree.id, provider: provider)
                session.prepared = true
                session.model = model.isEmpty ? nil : model
                session.effort = effort
                try db.saveAgentSession(session)
                standby = (provider, tree, session.id)
            }
            guard let standby, let controller = try AgentWorkspace.shared.controller(id: standby.session, worktree: tree) else { return }
            if (controller.session.model ?? "") != model || controller.session.effort != effort {
                controller.setModel(model, effort: effort)
            } else { controller.warmUp() }
        } catch { discardPrepared() }
    }

    @MainActor
    static func discardPrepared() {
        guard let old = standby else { return }
        standby = nil
        AgentWorkspace.shared.close(old.session)
        try? CoreBridge.shared.database?.discardPreparedAgentSessions(only: old.session)
    }

    /// Runs the prompt in a Code page session for the chat's folder. Returns an error to show, if any.
    @MainActor
    static func handOff(_ id: String, effort: String? = nil, prompt: String, directory: String, start: Bool = true) -> String? {
        guard let (provider, model) = parse(id) else { return nil }
        guard provider.executable != nil else {
            return String(localized: "没有找到 \(provider.name) 命令行。请先安装并登录。")
        }
        let wb = WorkbenchState.shared
        let path = URL(fileURLWithPath: directory).standardizedFileURL.path
        if worktree(path) == nil {
            wb.addProject(path: path, kind: path == NSHomeDirectory() ? .folder : nil)
            if let error = wb.lastError { return error }
        }
        guard let tree = worktree(path), let db = CoreBridge.shared.database else {
            return String(localized: "无法打开这个文件夹：\(path)")
        }
        wb.selectedWorktreeId = tree.id
        do {
            let session: UUID
            if start, let ready = standby, ready.provider == provider, ready.tree.id == tree.id {
                session = ready.session
                standby = nil
            } else {
                let new = AgentSession(worktreeId: tree.id, provider: provider)
                try db.saveAgentSession(new)
                session = new.id
            }
            guard let controller = try AgentWorkspace.shared.controller(id: session, worktree: tree) else {
                return String(localized: "无法打开会话。")
            }
            if (controller.session.model ?? "") != model || controller.session.effort != effort {
                controller.setModel(model, effort: effort)
            }
            controller.draft = prompt
            if start { controller.send() }
            wb.openAgent(provider, id: session)
            return controller.warning
        } catch {
            return error.localizedDescription
        }
    }
}

/// The CLI's own model list, kept from the last launch and refreshed when a picker opens.
@MainActor
final class AgentModels: ObservableObject {
    static let shared = AgentModels()
    @Published private var lists: [String: [AgentModel]]
    private var refreshed: [String: Date] = [:]
    private static let key = "agentModelLists"

    private init() {
        lists = UserDefaults.standard.data(forKey: Self.key)
            .flatMap { try? JSONDecoder().decode([String: [AgentModel]].self, from: $0) } ?? [:]
    }

    private func id(_ provider: NativeAgent, _ profile: String?) -> String {
        provider == .codex ? "codex/" + (profile ?? "default") : provider.rawValue
    }

    func list(_ provider: NativeAgent, profile: String? = nil) -> [AgentModel] { lists[id(provider, profile)] ?? [] }

    func refresh(_ provider: NativeAgent, profile: String? = nil) {
        let id = id(provider, profile)
        guard Date().timeIntervalSince(refreshed[id] ?? .distantPast) > 300 else { return }
        refreshed[id] = Date()
        let layout = CoreBridge.shared.layout
        Task {
            let found = await Task.detached(priority: .userInitiated) {
                let home = provider == .codex && profile != nil && profile != "default"
                    ? try? BotProfiles(layout: layout).home(for: profile ?? "").path : nil
                return try? AgentCatalog.fetch(provider, codexHome: home)
            }.value
            guard let found, !found.isEmpty else {
                refreshed[id] = nil
                return
            }
            lists[id] = found
            UserDefaults.standard.set(try? JSONEncoder().encode(lists), forKey: Self.key)
        }
    }
}

/// Orca-style picker: search on top, sources on the left, models on the right, effort at the bottom.
struct ModelPickerPanel: View {
    @ObservedObject var models = ModelManager.shared
    @ObservedObject private var agents = AgentModels.shared
    let selection: String
    @Binding var reasoning: String
    @Binding var effort: String?
    /// Limits the panel to the CLI that owns the open conversation.
    var only: NativeAgent?
    var profile: String?
    /// Tool pages run the model directly, so command-line agents are left out.
    var tool = false
    var visionOnly = false
    /// For a new coding conversation: only what can run one.
    var agentsOnly = false
    let pick: (String) -> Void
    let manage: () -> Void

    private enum Source: Hashable {
        case local, api(String), cli(NativeAgent)
    }

    @State private var source: Source = .local
    @State private var query = ""
    @State private var installed: [NativeAgent] = []
    @FocusState private var searching: Bool

    private var apiNames: [String] {
        var seen = Set<String>()
        return (models.cloudModels.map(\.providerName) + (tool ? models.providers.map(\.name) : [])).filter { seen.insert($0).inserted }
    }

    private var sources: [Source] {
        if let only { return [.cli(only)] }
        if agentsOnly { return installed.map { .cli($0) } }
        return [.local] + apiNames.map { .api($0) } + (tool ? [] : installed.map { .cli($0) })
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
            return models.localChatModels.filter { !visionOnly || $0.vision }.map { .init(id: $0.id, name: $0.displayName, detail: $0.vision ? String(localized: "能看图") : "") }
        case .api(let name):
            return models.cloudModels.filter { $0.providerName == name && (!visionOnly || $0.vision) }
                .map { .init(id: $0.id, name: $0.remoteName, detail: $0.vision ? String(localized: "能看图") : "") }
        case .cli(let provider):
            return CLIChatModel.options(provider, profile: profile)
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
                    .onSubmit { if let custom { pick(custom) } else if let first = rows.first, !query.isEmpty { pick(first.1.id) } }
            }
            .padding(.horizontal, 12).padding(.vertical, 9)
            line
            HStack(spacing: 0) {
                if only == nil { ScrollView {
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
                            .buttonStyle(.plain).focusEffectDisabled()
                            .help(Text(verbatim: title(s)))
                            .accessibilityLabel(Text(verbatim: title(s)))
                        }
                    }.padding(6)
                }.frame(width: 46)
                PelorusTheme.border.frame(width: 1) }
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
                        if let custom {
                            row(.init(id: custom, name: String(format: String(localized: "使用“%@”"), CLIChatModel.parse(custom)?.model ?? "")),
                                source: source)
                        } else if rows.isEmpty {
                            Text(emptyText)
                                .font(.callout).foregroundStyle(.secondary)
                                .padding(12)
                        }
                    }
                }
            }
            .frame(height: 300)
            line
            if let levels { effortRow(levels) }
            footer
        }
        .frame(width: 440)
        .background(PelorusTheme.surface.padding(-40))
        .onAppear {
            if let (provider, _) = CLIChatModel.parse(selection) {
                source = .cli(provider)
            } else if let m = models.model(selection), m.isCloud {
                source = .api(m.providerName)
            }
            installed = NativeAgent.allCases.filter { $0.executable != nil }
            for provider in installed where !tool && (only == nil || only == provider) { agents.refresh(provider, profile: profile) }
            // A popover hands focus to its first button while it opens.
            DispatchQueue.main.async { searching = true }
        }
    }

    private var emptyText: LocalizedStringKey {
        guard query.isEmpty else { return "没有匹配的模型" }
        if visionOnly { return "这里没有能看图的模型" }
        if case .api = source { return "这个服务商还没有启用模型，点「添加 API…」去选择。" }
        return "本机还没有对话模型"
    }

    private var line: some View { PelorusTheme.border.frame(height: 1) }

    /// Any model name the CLI accepts can be typed.
    private var custom: String? {
        let name = query.trimmingCharacters(in: .whitespaces)
        guard case .cli(let provider) = source, !name.isEmpty, rows.isEmpty, !name.hasPrefix("-") else { return nil }
        return CLIChatModel.id(provider, name)
    }

    /// Levels the selected CLI model supports.
    private var levels: [String]? {
        guard CLIChatModel.parse(selection) != nil, let model = CLIChatModel.model(selection, profile: profile) else { return nil }
        return model.efforts.isEmpty ? nil : model.efforts
    }

    private func effortRow(_ levels: [String]) -> some View {
        HStack(spacing: 8) {
            Text("思考强度").font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 2) {
                ForEach([nil] + levels.map(Optional.some), id: \.self) { level in
                    Button { effort = level } label: {
                        Text(verbatim: CLIChatModel.effortName(level))
                            .font(.caption.weight(level == effort ? .semibold : .regular))
                            .foregroundStyle(level == effort ? PelorusTheme.accentText : PelorusTheme.ink)
                            .lineLimit(1).minimumScaleFactor(0.7)
                            .frame(maxWidth: .infinity).padding(.vertical, 5)
                            .background(level == effort ? PelorusTheme.navSelected : .clear, in: RoundedRectangle(cornerRadius: 6))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).focusEffectDisabled()
                    .accessibilityAddTraits(level == effort ? .isSelected : [])
                }
            }
            .padding(2).background(PelorusTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: 8))
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 12).padding(.top, 9)
    }

    private func isSelected(_ id: String) -> Bool {
        if id == selection { return true }
        guard let chosen = CLIChatModel.model(selection, profile: profile), let (provider, name) = CLIChatModel.parse(id) else { return false }
        return CLIChatModel.parse(selection)?.provider == provider && chosen.id == name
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
                if isSelected(option.id) {
                    Image(systemName: "checkmark").font(.caption.weight(.semibold))
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 7)
            .background(isSelected(option.id) ? PelorusTheme.ink.opacity(0.06) : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var footer: some View {
        HStack(spacing: 10) {
            if let (provider, _) = CLIChatModel.parse(selection) {
                Text(only == nil ? "用本机 \(provider.name) 的登录。发送后在代码页打开会话。" : "从下一轮开始生效，继续同一个会话。")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if tool {
                if case .api(let name) = source {
                    Text("内容会发送给 \(name)。").font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("只在这台 Mac 上运行。").font(.caption).foregroundStyle(.secondary)
                }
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
            if only == nil && !agentsOnly {
                Button("添加 API…", action: manage)
                    .buttonStyle(.link).font(.caption)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
    }
}
