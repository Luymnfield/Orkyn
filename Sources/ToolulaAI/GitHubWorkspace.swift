import SwiftUI
import ToolulaCore

@MainActor
final class GitHubWorkspaceModel: ObservableObject {
    @Published var repos: [GitHubRepository] = []
    @Published var repo: GitHubRepository?
    @Published var section: GitHubSection = .pulls
    @Published var items: [GitHubItem] = []
    @Published var selection: GitHubItem?
    @Published var detail: GitHubDetail?
    @Published var filter = ""
    @Published var page = 1
    @Published var all = false
    @Published var loading = true
    @Published var error: String?
    @Published var detailError: String?
    @Published var updated: Date?
    @Published var revision = UUID()
    @Published var detailRequest = UUID()
    @Published var showDetail = false
    @Published var published: URL?

    init() {
        #if TOOLULA_SELFTEST
        if ProcessInfo.processInfo.arguments.contains("--github-test"),
           let value = ProcessInfo.processInfo.environment["ORKYN_TEST_SECTION"],
           let section = GitHubSection(rawValue: value) { self.section = section }
        #endif
    }

    var filtered: [GitHubItem] {
        let q = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        return q.isEmpty ? items : items.filter { item in
            [item.reference, item.heading, item.user?.login, item.head?.ref, item.headBranch, item.result]
                .compactMap { $0 }.joined(separator: " ").localizedCaseInsensitiveContains(q)
        }
    }

    func reset(page: Int = 1) {
        self.page = page
        filter = ""
        items = []
        showDetail = false
        select(nil)
        revision = UUID()
    }

    func select(_ item: GitHubItem?) {
        selection = item
        detail = nil
        detailError = nil
        detailRequest = UUID()
    }

    func load(path: String) async {
        let request = revision
        loading = true
        error = nil
        let previous = selection?.id
        select(nil)
        items = []
        defer { if request == revision { loading = false } }
        do {
            let remotes = try await Task.detached { try GitWorkbench(root: path).githubRepositories() }.value
            guard request == revision, !Task.isCancelled else { return }
            repos = remotes
            if !remotes.contains(where: { $0 == repo }) { repo = remotes.first; page = 1; published = nil }
            guard let repo else { return }
            let results = try await GitHubClient(repo: repo).list(section, page: page, all: all)
            guard request == revision, !Task.isCancelled else { return }
            items = results
            updated = Date()
            select(filtered.first { $0.id == previous } ?? filtered.first)
        } catch {
            if request == revision && !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    func loadSelection() async {
        guard let repo, let selection else { return }
        let request = detailRequest
        do {
            repeat {
                let fresh = try await GitHubClient(repo: repo).detail(selection)
                guard !Task.isCancelled, request == detailRequest else { return }
                detail = fresh
                if let i = items.firstIndex(where: { $0.id == selection.id }) { items[i] = fresh.item }
                guard fresh.active else { break }
                try await Task.sleep(for: .seconds(45))
            } while !Task.isCancelled && request == detailRequest
        } catch {
            if request == detailRequest && !Task.isCancelled { detailError = error.localizedDescription }
        }
    }
}

struct GitHubWorkspace: View {
    let tree: WorktreeRecord
    let leaf: UUID
    @ObservedObject var workbench: WorkbenchState
    @ObservedObject var model: GitHubWorkspaceModel
    @State private var composer: GitHubComposer.Context?

    var body: some View {
        GeometryReader { proxy in
            let compact = proxy.size.width < 630
            VStack(spacing: 0) {
                header
                PaneLine()
                if let error = model.error {
                    placeholder("GitHub", error)
                } else if model.repo == nil && !model.loading {
                    placeholder("GitHub", String(localized: "请先为当前仓库添加 GitHub.com 远端。"))
                } else if compact {
                    if model.showDetail, model.selection != nil { reader(back: true) }
                    else { inbox }
                } else {
                    HStack(spacing: 0) {
                        inbox.frame(width: min(320, max(230, proxy.size.width * 0.34)))
                        PaneLine()
                        reader(back: false)
                    }
                }
            }
        }
        .background(PelorusTheme.canvas)
        .task(id: model.revision) { await model.load(path: tree.path) }
        .task(id: model.detailRequest) { await model.loadSelection() }
        .onChange(of: model.filter) { _, _ in
            if !model.filtered.contains(where: { $0.id == model.selection?.id }) { model.select(model.filtered.first) }
        }
        #if TOOLULA_SELFTEST
        .onChange(of: model.detail?.item.id) { _, _ in
            guard let state = workbench.gitSnapshot, let detail = model.detail else { return }
            let args = ProcessInfo.processInfo.arguments
            if args.contains("--composer-merge") { composer = .init(repo: detail.repository, state: state, kind: .merge(detail)) }
            if args.contains("--composer-draft") { composer = .init(repo: detail.repository, state: state, kind: .draft) }
        }
        #endif
        .sheet(item: $composer) { context in
            GitHubComposer(context: context, tree: tree, workbench: workbench) { url in
                model.published = url
                model.revision = UUID()
                Task { await WorkspaceGitStatus.shared.refresh(workbench, now: true) }
            }
        }
    }

    private var header: some View {
        VStack(spacing: 8) {
            HStack(spacing: 12) {
                Image(systemName: "point.3.connected.trianglepath.dotted").foregroundStyle(PelorusTheme.accentText)
                if let repo = model.repo {
                    Menu {
                        ForEach(model.repos) { choice in
                            Button { model.repo = choice; model.published = nil; model.reset() }
                                label: { Text(verbatim: choice.name) }
                        }
                        Divider()
                        Link("在 GitHub 上查看", destination: repo.url)
                    } label: { Text(verbatim: repo.name).lineLimit(1).truncationMode(.middle) }
                        .menuStyle(.borderlessButton).tint(PelorusTheme.ink).frame(maxWidth: 250, alignment: .leading)
                } else { Text(verbatim: "GitHub").font(.headline) }
                Spacer(minLength: 0)
                GitHubWatchMenu()
                if model.loading { ProgressView().controlSize(.mini) }
                if let repo = model.repo, let snapshot = workbench.gitSnapshot, snapshot.root == tree.path {
                    Button { composer = .init(repo: repo, state: snapshot, kind: .draft) } label: {
                        Label("新建 PR", systemImage: "plus")
                    }.controlSize(.small).disabled(snapshot.head == nil || snapshot.branch == nil || snapshot.paused)
                }
                Button { model.revision = UUID() } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.plain).accessibilityLabel(Text("刷新 GitHub"))
            }
            if let url = model.published {
                HStack {
                    Link(destination: url) { Label("已发布，在 GitHub 查看", systemImage: "checkmark.circle") }
                    Spacer()
                    Button { model.published = nil } label: { Image(systemName: "xmark") }
                        .buttonStyle(.plain).accessibilityLabel(Text("关闭"))
                }.font(.caption)
            }
        }.padding(.horizontal, 16).padding(.vertical, 12).background(PelorusTheme.sidebar)
    }

    private var inbox: some View {
        VStack(spacing: 12) {
            Picker("GitHub", selection: Binding(get: { model.section }, set: { model.section = $0; model.reset() })) {
                ForEach(GitHubSection.allCases, id: \.self) { Text(verbatim: $0.rawValue).tag($0) }
            }.pickerStyle(.segmented).labelsHidden()
            TextField("筛选本页标题、编号或分支", text: $model.filter).softField()
            HStack {
                if model.section != .actions {
                    Toggle("含已关闭", isOn: Binding(get: { model.all }, set: { model.all = $0; model.reset() }))
                        .toggleStyle(.checkbox)
                }
                Spacer()
                if let date = model.updated { Text(date, style: .time).foregroundStyle(.secondary) }
            }.font(.caption).controlSize(.small)
            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(model.filtered) { item in
                        Button {
                            model.showDetail = true
                            model.select(item)
                        } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text(verbatim: item.reference).font(.caption.monospaced().bold())
                                    Spacer()
                                    GitHubStateBadge(state: item.result)
                                }
                                Text(verbatim: item.heading).font(.callout.weight(.medium)).lineLimit(2)
                                    .multilineTextAlignment(.leading)
                                Text(verbatim: [item.user?.login ?? item.headBranch, String(item.updatedAt.prefix(10))]
                                    .compactMap { $0 }.joined(separator: "  ·  "))
                                    .lineLimit(1).font(.caption).foregroundStyle(PelorusTheme.subtle)
                            }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
                                .background(item.id == model.selection?.id ? PelorusTheme.navSelected : PelorusTheme.surface,
                                            in: RoundedRectangle(cornerRadius: 10))
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                    if !model.loading && model.filtered.isEmpty {
                        Text("没有匹配的记录").font(.callout).foregroundStyle(.secondary).padding(.top, 24)
                    }
                }
            }.frame(maxHeight: .infinity)
            HStack {
                Button { model.reset(page: model.page - 1) } label: { Image(systemName: "chevron.left") }
                    .disabled(model.page == 1 || model.loading).accessibilityLabel(Text("上一页"))
                Spacer()
                Text(verbatim: "\(model.page)").font(.caption.monospacedDigit())
                Spacer()
                Button { model.reset(page: model.page + 1) } label: { Image(systemName: "chevron.right") }
                    .disabled(model.items.count < GitHubClient.pageSize || model.loading).accessibilityLabel(Text("下一页"))
            }.controlSize(.small)
        }.padding(12).background(PelorusTheme.sidebar)
    }

    @ViewBuilder private func reader(back: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if back { Button("返回列表") { model.showDetail = false }.padding(12) }
            if let error = model.detailError { placeholder("GitHub", error) }
            else if let detail = model.detail {
                GitHubReader(detail: detail, tree: tree, leaf: leaf, workbench: workbench, composer: $composer) { model.detailRequest = UUID() }
                    .id(detail.item.id)
            } else if model.selection != nil || model.loading {
                SkeletonRows()
            } else {
                Text("选择一条记录查看详情").foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func placeholder(_ title: String, _ message: String) -> some View {
        VStack(spacing: 12) {
            Text(verbatim: title).font(.headline)
            Text(verbatim: message).multilineTextAlignment(.center).foregroundStyle(.secondary).textSelection(.enabled)
            Button("重试") { model.revision = UUID() }
        }.padding().frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct GitHubStateBadge: View {
    let state: String
    private var label: String {
        switch state.lowercased() {
        case "success": return String(localized: "已通过")
        case "failure": return String(localized: "失败")
        case "open": return String(localized: "开放中")
        case "merged": return String(localized: "已合并")
        case "closed": return String(localized: "关闭了")
        case "draft": return String(localized: "草稿")
        case "approved": return String(localized: "已批准")
        case "changes_requested": return String(localized: "需要修改")
        case "commented": return String(localized: "已评论")
        case "in_progress": return String(localized: "运行中")
        case "queued": return String(localized: "排队中")
        case "cancelled": return String(localized: "已取消")
        default: return state.lowercased().replacingOccurrences(of: "_", with: " ")
        }
    }
    private var color: Color {
        switch state.lowercased() {
        case "success", "approved", "open": return PelorusTheme.live
        case "failure", "timed_out", "changes_requested", "action_required": return PelorusTheme.removedLine
        case "in_progress", "queued", "pending": return PelorusTheme.amber
        default: return PelorusTheme.subtle
        }
    }
    var body: some View {
        Text(verbatim: label)
            .font(.caption.weight(.medium)).foregroundStyle(color).lineLimit(1)
            .padding(.horizontal, 6).padding(.vertical, 2).background(color.opacity(0.1), in: Capsule())
    }
}
