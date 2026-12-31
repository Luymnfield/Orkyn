import SwiftUI
import ToolulaCore

// 新建工作区和清理工作区

@MainActor
final class NewWorkspaceModel: ObservableObject {
    struct Choice: Identifiable {
        enum Kind { case branch(String), item(GitHubItem) }
        let id: String, title: String, icon: String, kind: Kind
        /// The workspace that has this branch open already.
        var opened: WorktreeRecord?
    }
    let project: ProjectRecord, parent: WorktreeRecord?
    @Published var text = "" { didSet { if text != oldValue { picked = nil; issue = nil } } }
    @Published var picked: GitHubItem?
    @Published var base = "HEAD"
    @Published var agent: NativeAgent? = AgentPreferences.standard
    @Published var setup = WorkspaceSetup()
    @Published private(set) var found: [String] = []
    @Published private(set) var branches: [String] = []
    @Published private(set) var items: [GitHubItem] = []
    @Published private(set) var working = false
    @Published var issue: String?
    private var repositories: [GitHubRepository] = []
    private var trees: [WorktreeRecord] = []

    var isGit: Bool { project.kind == .git }

    init(project: ProjectRecord, parent: WorktreeRecord?) { self.project = project; self.parent = parent }

    func load() async {
        guard isGit else { return }
        let root = project.rootPath, known = project.defaultBaseRef
        let (branches, repositories, found, script) = await Task.detached {
            let git = GitWorkbench(root: root)
            return ((try? git.startingBranches()) ?? [], (try? git.githubRepositories()) ?? [], (try? git.settingsFiles()) ?? [], git.suggestedScript())
        }.value
        self.branches = branches; self.repositories = repositories
        trees = WorkbenchState.shared.worktrees.filter { $0.projectId == project.id }
        base = known.flatMap { branches.contains($0) || branches.contains(GitWorkbench.short($0)) ? $0 : nil } ?? branches.first ?? "HEAD"
        setup = (try? CoreBridge.shared.database?.workspaceSetup(project.id)) ?? WorkspaceSetup()
        if setup.script.isEmpty { setup.script = script }
        self.found = found
        guard let own = repositories.first else { return }
        let client = GitHubClient(repo: own)
        async let pulls = try? client.list(.pulls), issues = try? client.list(.issues)
        items = await (pulls ?? []) + (issues ?? [])
    }

    #if TOOLULA_SELFTEST
    func pretend(_ items: [GitHubItem], in repository: GitHubRepository) { self.items = items; repositories = [repository] }
    #endif

    var source: WorkspaceSource? { try? WorkspaceSource.parse(text, branches: branches, repositories: repositories) }

    var choices: [Choice] {
        let word = text.trimmingCharacters(in: .whitespaces).lowercased()
        guard isGit, !word.isEmpty, picked == nil else { return [] }
        let number = word.hasPrefix("#") ? String(word.dropFirst()) : word
        let issues = items.filter { $0.heading.lowercased().contains(word) || !number.isEmpty && String($0.number ?? 0).hasPrefix(number) }.prefix(4).map {
            Choice(id: "item\($0.id)", title: "\($0.reference) \($0.heading)", icon: $0.section == .pulls ? "arrow.triangle.pull" : "smallcircle.filled.circle", kind: .item($0))
        }
        let own = branches.filter { $0.lowercased().contains(word) }.prefix(4).map { name in
            Choice(id: "branch" + name, title: name, icon: "arrow.triangle.branch", kind: .branch(name), opened: trees.first { $0.branch == name })
        }
        return issues + own
    }

    /// Code from somebody else's repository.
    var foreign: Bool {
        guard let picked, let own = repositories.first, case .fork = picked.start(in: own, remote: "origin", base: base) else { return false }
        return true
    }

    var ready: Bool { !working && !text.trimmingCharacters(in: .whitespaces).isEmpty }

    /// One plain sentence about what the button will do.
    var summary: LocalizedStringKey? {
        if let picked {
            return picked.section == .pulls ? "继续 PR \(picked.reference) 的分支" : "处理 \(picked.reference)，从 \(base) 开始"
        }
        switch source {
        case .branch(let name): return "继续分支 \(name)"
        case .number(let number): return "打开 GitHub 上的 #\(String(number))"
        case .name: return "新的分支，从 \(base) 开始"
        case nil: return nil
        }
    }

    /// True when the start matters, so that it can be changed.
    var startsFresh: Bool {
        if let picked { return picked.section != .pulls }
        if case .name = source { return true }
        return source == nil
    }

    func pick(_ choice: Choice) {
        switch choice.kind {
        case .branch(let name): text = name
        case .item(let item): text = item.reference + " " + item.heading; picked = item
        }
    }

    func create() async -> Bool {
        guard ready, let manager = CoreBridge.shared.workspaces, let database = CoreBridge.shared.database else { return false }
        working = true
        issue = nil
        defer { working = false }
        do {
            let project = project, parent = parent, title = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard isGit else {
                let tree = try manager.createWorktree(name: title, projectSelector: "id:" + project.id, parentSelector: parent.map { "id:" + $0.id }, noParent: parent == nil)
                show(tree, item: nil, script: nil)
                return true
            }
            var request = WorkspaceRequest(name: title, start: .from(base)), item = picked
            switch picked == nil ? try WorkspaceSource.parse(title, branches: branches, repositories: repositories) : nil {
            case .branch(let name):
                request.start = .branch(name)
                request.name = name.split(separator: "/").last.map(String.init) ?? name
            case .number(let number):
                guard let own = repositories.first else { throw WorkspaceIssue.notFound }
                do { item = try await GitHubClient(repo: own).item(number: number) }
                catch GitHubIssue.inaccessible { throw WorkspaceIssue.notFound }
            default: break
            }
            if let item, let own = repositories.first {
                let root = project.rootPath
                let remote = try await Task.detached { try GitWorkbench(root: root).remote(of: own) }.value ?? "origin"
                request.start = item.start(in: own, remote: remote, base: base)
                request.name = item.workspaceName
                request.link = LinkedReference(kind: item.section == .pulls ? "pull" : "issue", identifier: item.reference, url: item.url(in: own).absoluteString)
            }
            if picked == nil, item != nil, !request.trusted {
                // The user has not seen yet that this is a stranger's code. Show it before anything is fetched.
                picked = item
                return false
            }
            request.copies = setup.copies ? found : []
            try? database.save(setup, project: project.id)
            let final = request
            let made = try await Task.detached { try manager.open(final, project: project, parent: parent) }.value
            show(made.tree, item: item, script: request.trusted && setup.runs ? setup.script : nil)
            if !made.missed.isEmpty { WorkbenchState.shared.lastError = String(localized: "这些设置文件没有带上：\(made.missed.joined(separator: ", "))") }
            else if made.offline { ToastCenter.shared.show("没有连上远端，已从本机已有的版本开始", icon: "wifi.slash") }
            return true
        } catch {
            issue = error.localizedDescription
            return false
        }
    }

    private func show(_ tree: WorktreeRecord, item: GitHubItem?, script: String?) {
        let workbench = WorkbenchState.shared
        workbench.reload()
        workbench.selectedWorktreeId = tree.id
        if let script, !script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // The shell stays open afterwards, so that a failure can be read and repeated.
            workbench.openNewTerminal(command: script + "\nexec /bin/zsh -l -i", title: String(localized: "准备"))
        }
        guard let agent else { return }
        if let item {
            let words = String((item.body ?? "").prefix(4000)).split(separator: "\n", omittingEmptySubsequences: false).map { "> " + $0 }.joined(separator: "\n")
            workbench.openAgent(agent, draft: "\(item.reference) \(item.heading)\n\(tree.comment ?? "")\n\n\(words)\n")
        } else { workbench.startAgent(agent) }
    }
}

struct NewWorkspaceSheet: View {
    @StateObject private var model: NewWorkspaceModel
    @Environment(\.dismiss) private var dismiss
    @State private var more = false
    @FocusState private var typing: Bool

    init(project: ProjectRecord, parent: WorktreeRecord?) { _model = StateObject(wrappedValue: NewWorkspaceModel(project: project, parent: parent)) }
    init(model: NewWorkspaceModel, more: Bool = false) { _model = StateObject(wrappedValue: model); _more = State(initialValue: more) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("新建工作区").font(TypeScale.section)
                Text(verbatim: model.project.name).foregroundStyle(PelorusTheme.subtle).lineLimit(1)
                Spacer()
                SheetCloseButton()
            }
            VStack(alignment: .leading, spacing: 6) {
                TextField(model.isGit ? "要做什么？也可以输入分支、#编号或 GitHub 链接" : "名称", text: $model.text)
                    .studioField().focused($typing).onSubmit(create)
                if !model.choices.isEmpty { choices }
            }
            if model.isGit { start }
            if model.foreign {
                Label("这是别人仓库里的代码。不会带上本机设置，也不会自动运行命令。", systemImage: "hand.raised")
                    .font(.callout).foregroundStyle(PelorusTheme.amber).fixedSize(horizontal: false, vertical: true)
            } else if model.isGit, !model.found.isEmpty {
                Toggle(isOn: $model.setup.copies) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("带上本机设置")
                        Text(verbatim: model.found.joined(separator: ", ")).font(.caption).foregroundStyle(PelorusTheme.subtle).lineLimit(2)
                    }
                }.toggleStyle(.studio)
            }
            if model.isGit, !model.foreign {
                Button { more.toggle() } label: {
                    HStack(spacing: 5) { Text("高级"); Image(systemName: more ? "chevron.up" : "chevron.down").font(.caption2) }.contentShape(Rectangle())
                }.buttonStyle(.plain).font(.callout).foregroundStyle(PelorusTheme.subtle)
                if more { advanced }
            }
            if let issue = model.issue { Text(verbatim: issue).foregroundStyle(PelorusTheme.amber).fixedSize(horizontal: false, vertical: true) }
            HStack {
                agents
                Spacer()
                if model.working { ProgressView().controlSize(.small) }
                Button("创建", action: create).buttonStyle(.pelorusPrimary).controlSize(.large).disabled(!model.ready)
            }
        }
        .foregroundStyle(PelorusTheme.ink).padding(20).frame(width: 460).background(PelorusTheme.canvas)
        .disabled(model.working)
        .task { typing = true; await model.load() }
    }

    private var choices: some View {
        VStack(spacing: 0) {
            ForEach(model.choices) { choice in
                Button {
                    if let tree = choice.opened { WorkbenchState.shared.selectedWorktreeId = tree.id; dismiss() } else { model.pick(choice) }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: choice.icon).foregroundStyle(PelorusTheme.subtle).frame(width: 16)
                        Text(verbatim: choice.title).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 4)
                        if choice.opened != nil { Text("去打开的工作区").font(.caption).foregroundStyle(PelorusTheme.subtle) }
                    }.padding(.horizontal, 10).padding(.vertical, 6).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        }.font(.callout).padding(.vertical, 4).pelorusCard()
    }

    private var start: some View {
        HStack(spacing: 6) {
            Image(systemName: "arrow.triangle.branch").foregroundStyle(PelorusTheme.subtle)
            Text(model.summary ?? "新的分支，从 \(model.base) 开始").lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 4)
            if model.startsFresh, model.branches.count > 1 {
                Menu("换一个起点") {
                    ForEach(model.branches.prefix(40), id: \.self) { name in Button { model.base = name } label: { Text(verbatim: name) } }
                }.menuStyle(.borderlessButton).fixedSize().foregroundStyle(PelorusTheme.subtle)
            }
        }.font(.callout)
    }

    private var advanced: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("创建后运行命令", isOn: $model.setup.runs).toggleStyle(.studio)
            TextField("例如 npm install", text: $model.setup.script, axis: .vertical).lineLimit(1...4)
                .font(.callout.monospaced()).studioField().disabled(!model.setup.runs)
            Text("在新工作区的终端里运行。这个项目以后也会这样做。").font(.caption).foregroundStyle(PelorusTheme.subtle)
        }.padding(12).pelorusCard()
    }

    private var agents: some View {
        Menu {
            ForEach(AgentPreferences.ordered, id: \.self) { agent in Button { model.agent = agent } label: { Text(verbatim: agent.name) } }
            Divider()
            Button("先不打开") { model.agent = nil }
        } label: {
            if let agent = model.agent { Text("用 \(agent.name) 打开") } else { Text("先不打开") }
        }.menuStyle(.borderlessButton).fixedSize()
    }

    private func create() { Task { if await model.create() { dismiss() } } }
}

// MARK: Tidying up

@MainActor
enum WorkspaceTidier {
    private static var last = Date.distantPast

    /// Whatever the user has open stays.
    static var open: Set<String> {
        let workbench = WorkbenchState.shared
        var keep = Set(TerminalManager.shared.list().compactMap(\.worktreeId))
        keep.formUnion(workbench.worktrees.map(\.id).filter { EditorRegistry.shared.hasDraft(in: $0) })
        if let selected = workbench.selectedWorktreeId { keep.insert(selected) }
        return keep
    }

    static func find(_ project: ProjectRecord) async -> [FinishedWorkspace] {
        guard let manager = CoreBridge.shared.workspaces else { return [] }
        let pulls = WorkspaceGitStatus.shared.pulls, keep = open
        return await Task.detached(priority: .utility) { (try? manager.finishedWorkspaces(project.id, pulls: pulls, keep: keep)) ?? [] }.value
    }

    /// How many could be removed. Each one is examined again first.
    static func remove(_ items: [FinishedWorkspace]) async -> Int {
        guard let manager = CoreBridge.shared.workspaces else { return 0 }
        var count = 0
        for item in items where !open.contains(item.id) {
            let pulls = WorkspaceGitStatus.shared.pulls[item.id] ?? []
            guard (try? await Task.detached(priority: .utility, operation: { try manager.tidy(item, pulls: pulls) }).value) != nil else { continue }
            AgentWorkspace.shared.close(in: item.id)
            WorkbenchState.shared.forget(item.id)
            count += 1
        }
        if count > 0 { WorkbenchState.shared.reload() }
        return count
    }

    /// The others, each with its reason.
    static func kept(_ project: ProjectRecord) async -> [(tree: WorktreeRecord, reason: KeptWorkspace)] {
        guard let manager = CoreBridge.shared.workspaces else { return [] }
        let pulls = WorkspaceGitStatus.shared.pulls, keep = open
        return await Task.detached(priority: .utility) { (try? manager.keptWorkspaces(project.id, pulls: pulls, keep: keep)) ?? [] }.value
    }

    /// Once an hour, for every project or for those where the user switched it on.
    static func tick(_ workbench: WorkbenchState) async {
        guard Date().timeIntervalSince(last) > 3600, let manager = CoreBridge.shared.workspaces, let database = CoreBridge.shared.database else { return }
        last = Date()
        var count = 0
        for project in workbench.projects where project.kind == .git {
            let own = (try? database.workspaceSetup(project.id).cleans) == true
            let rules = CleanupRules(merged: own || CleanupPreference.merged, untouched: CleanupPreference.untouched)
            guard rules.merged || rules.untouched else { continue }
            let quiet = await find(project).filter { (try? manager.quiet($0, rules: rules)) == true }
            guard !quiet.isEmpty else { continue }
            let removed = await remove(quiet)
            guard removed > 0 else { continue }
            count += removed
            let left = Set(workbench.worktrees.map(\.id))
            CleanupPreference.note(quiet.filter { !left.contains($0.id) }, in: project)
        }
        if count > 0 { ToastCenter.shared.show("已自动清理 \(count) 个工作区") }
    }
}

/// Holds for every project. A project can also switch the first rule on for itself.
@MainActor
enum CleanupPreference {
    static let mergedKey = "cleansMergedWorkspaces", untouchedKey = "cleansUntouchedWorkspaces"
    static var merged: Bool { UserDefaults.standard.bool(forKey: mergedKey) }
    static var untouched: Bool { UserDefaults.standard.bool(forKey: untouchedKey) }

    struct Removed: Codable, Identifiable {
        var id = UUID()
        var name: String, project: String, merged: Bool
        var date = Date()
    }
    private static let logKey = "cleanedWorkspaces"
    /// The latest ones first.
    static var log: [Removed] {
        UserDefaults.standard.data(forKey: logKey).flatMap { try? JSONDecoder().decode([Removed].self, from: $0) } ?? []
    }
    static func note(_ items: [FinishedWorkspace], in project: ProjectRecord) {
        let new = items.map { Removed(name: $0.tree.displayName ?? $0.tree.name, project: project.name, merged: $0.reason != .untouched) }
        UserDefaults.standard.set(try? JSONEncoder().encode(Array((new + log).prefix(20))), forKey: logKey)
    }
}

struct CleanupSettings: View {
    @AppStorage(CleanupPreference.mergedKey) private var merged = false
    @AppStorage(CleanupPreference.untouchedKey) private var untouched = false
    @State private var log: [CleanupPreference.Removed] = []

    var body: some View {
        PreferenceGroup("自动清理工作区", "sparkles") {
            PreferenceSwitch("移除已经合并的", detail: "分支合并一天后移除，对所有项目生效。", isOn: $merged)
            FineRule()
            PreferenceSwitch("移除没有动过的", detail: "建好后没提交过改动，并且 7 天没用。", isOn: $untouched)
            Text("有改动、没合并、正在使用或打开着的工作区从不移除。对话会移到主工作区。").font(.callout).foregroundStyle(PelorusTheme.subtle).fixedSize(horizontal: false, vertical: true)
            if !log.isEmpty {
                DisclosureGroup("最近自动清理的 \(log.count) 个") {
                    ForEach(log) { item in
                        HStack {
                            Text(verbatim: item.name + " · " + item.project).lineLimit(1)
                            Spacer()
                            Text(item.merged ? "已合并" : "没有改动过")
                            Text(item.date, format: .dateTime.month().day())
                        }.font(.callout).foregroundStyle(PelorusTheme.subtle)
                    }
                }
            }
        }.onAppear { log = CleanupPreference.log }
    }
}

struct TidySheet: View {
    let project: ProjectRecord
    @Environment(\.dismiss) private var dismiss
    @State private var items: [FinishedWorkspace]?
    @State private var kept: [(tree: WorktreeRecord, reason: KeptWorkspace)] = []
    @State private var chosen: Set<String> = []
    @State private var cleans = false
    @State private var working = false
    @State private var issue: LocalizedStringKey?

    @State private var showsKept = false

    init(project: ProjectRecord, showsKept: Bool = false) { self.project = project; _showsKept = State(initialValue: showsKept) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack { Text("清理工作区").font(TypeScale.section); Spacer(); SheetCloseButton() }
            if items?.isEmpty != true { Text("这些工作区里的内容都已经在主分支里。对话会移到主工作区。").foregroundStyle(PelorusTheme.subtle).fixedSize(horizontal: false, vertical: true) }
            if let items, !items.isEmpty {
                AdaptiveScroll { VStack(spacing: 8) { ForEach(items, content: row) }.padding(12) }
                    .frame(maxHeight: 260).fixedSize(horizontal: false, vertical: true).pelorusCard()
            } else if items != nil {
                Label("没有可以清理的工作区。有改动、没合并或正在使用的不会列出来。", systemImage: "checkmark.circle")
                    .foregroundStyle(PelorusTheme.subtle).fixedSize(horizontal: false, vertical: true)
            } else { HStack(spacing: 8) { ProgressView().controlSize(.small); Text("正在查看…").foregroundStyle(PelorusTheme.subtle) } }
            if !kept.isEmpty {
                DisclosureGroup("留下的 \(kept.count) 个", isExpanded: $showsKept) {
                    AdaptiveScroll {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(kept, id: \.tree.id) { item in
                                HStack(alignment: .firstTextBaseline) {
                                    Text(verbatim: item.tree.displayName ?? item.tree.name).lineLimit(1)
                                    Spacer(minLength: 12)
                                    Text(verbatim: item.reason.title).foregroundStyle(PelorusTheme.subtle).lineLimit(1).truncationMode(.middle)
                                }
                            }
                        }.padding(.top, 6)
                    }.frame(maxHeight: 160).fixedSize(horizontal: false, vertical: true)
                }.font(.callout)
            }
            if CleanupPreference.merged {
                Text("所有项目都已开启自动清理，可以在设置 → 通用里更改。").font(.callout).foregroundStyle(PelorusTheme.subtle).fixedSize(horizontal: false, vertical: true)
            } else { Toggle(isOn: $cleans) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("以后自动清理")
                    Text("分支合并一天后，移除它的工作区。").font(.caption).foregroundStyle(PelorusTheme.subtle)
                }
            }.toggleStyle(.studio) }
            if let issue { Text(issue).foregroundStyle(PelorusTheme.amber) }
            if let items, !items.isEmpty {
                Button { remove(items) } label: { Text("移除 \(chosen.count) 个工作区").frame(maxWidth: .infinity) }
                    .buttonStyle(.pelorusPrimary).controlSize(.large).disabled(chosen.isEmpty || working)
            }
        }
        .foregroundStyle(PelorusTheme.ink).padding(20).frame(width: 420).background(PelorusTheme.canvas)
        .task {
            cleans = (try? CoreBridge.shared.database?.workspaceSetup(project.id).cleans) ?? false
            await look()
        }
        .onChange(of: cleans) { _, on in
            guard let database = CoreBridge.shared.database, var setup = try? database.workspaceSetup(project.id), setup.cleans != on else { return }
            setup.cleans = on
            try? database.save(setup, project: project.id)
        }
    }

    private func row(_ item: FinishedWorkspace) -> some View {
        Toggle(isOn: Binding(get: { chosen.contains(item.id) }, set: { if $0 { chosen.insert(item.id) } else { chosen.remove(item.id) } })) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: item.tree.displayName ?? item.tree.name).lineLimit(1)
                Group {
                    switch item.reason {
                    case .merged(let pull?): Text("PR #\(String(pull)) 已合并")
                    case .merged: Text("已合并")
                    case .untouched: Text("没有改动过")
                    }
                }.font(.caption).foregroundStyle(PelorusTheme.subtle)
            }
        }.toggleStyle(.studio)
    }

    private func look() async {
        async let others = WorkspaceTidier.kept(project)
        let found = await WorkspaceTidier.find(project)
        kept = await others
        items = found
        // A workspace nobody worked in may just be new.
        chosen = Set(found.filter { $0.reason != .untouched }.map(\.id))
    }

    private func remove(_ items: [FinishedWorkspace]) {
        working = true
        issue = nil
        let wanted = items.filter { chosen.contains($0.id) }
        Task {
            let count = await WorkspaceTidier.remove(wanted)
            working = false
            if count == wanted.count { ToastCenter.shared.show("已移除 \(count) 个工作区"); dismiss() }
            else { issue = "有的工作区刚刚有变化，没有移除。"; await look() }
        }
    }
}

extension KeptWorkspace {
    var title: String {
        switch self {
        case .open: return String(localized: "打开着")
        case .children: return String(localized: "还有从它分出去的工作区")
        case .running: return String(localized: "正在使用")
        case .unsaved: return String(localized: "有没提交的改动")
        case .unmerged: return String(localized: "还没合并")
        case .settings(let file): return String(localized: "\(file) 在这里改过")
        case .unknown: return String(localized: "无法检查")
        }
    }
}
