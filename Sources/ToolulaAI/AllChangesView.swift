import SwiftUI
import ToolulaCore

@MainActor
final class AllChangesModel: ObservableObject {
    @Published private(set) var comparison: GitComparison?
    @Published private(set) var loaded: [String: Result<DrawnPatch, Error>] = [:]
    @Published private(set) var issue: String?
    @Published private(set) var noMainBranch = false
    @Published var closed = Set<String>()
    /// Files the user has looked at, with the state they had then.
    @Published private(set) var seen: [String: String] = [:]
    @Published var scope: GitScope?
    private var stamps: [String: String] = [:]
    private var seenSignature: String?
    private var style = GitDiffStyle()
    private let git: GitWorkbench

    init(root: String) { git = GitWorkbench(root: root) }

    /// Cheap when nothing changed: one look at the state and at the dates of the files.
    func refresh(_ style: GitDiffStyle, force: Bool = false, holding file: String? = nil) async {
        let git = git, asked = scope, known = comparison?.files.map(\.path) ?? []
        do {
            let snapshot = try await Task.detached { try git.snapshot() }.value
            let scope = asked ?? (snapshot.changes.isEmpty ? .branch : .uncommitted)
            let paths = Set(known + snapshot.changes.map(\.path))
            let dates = await Task.detached { Dictionary(uniqueKeysWithValues: paths.map { ($0, DrawnPatch.stamp(git.root, $0)) }) }.value
            let signature = "\(scope) \(snapshot.head ?? "") \(snapshot.changes.map { $0.path + $0.index + $0.working }) \(dates.sorted { $0.key < $1.key })"
            guard force || signature != seenSignature || style != self.style else { return }
            let fresh = try await Task.detached { try git.compare(scope) }.value
            let current = await Task.detached { Dictionary(uniqueKeysWithValues: (fresh?.files ?? []).map { ($0.path, DrawnPatch.stamp(git.root, $0.path)) }) }.value
            guard !Task.isCancelled else { return }
            noMainBranch = fresh == nil
            issue = nil
            let otherBase = fresh?.key != comparison?.key || style != self.style
            // Keep what is still true, so that nothing flickers.
            let old = comparison?.files ?? []
            if force || otherBase { loaded = loaded.filter { $0.key == file } }
            for path in loaded.keys where path != file {
                let same = stamps[path] == current[path]
                    && old.first(where: { $0.path == path }) == fresh?.files.first(where: { $0.path == path })
                if !same { await reload(path, fresh, style) }
            }
            self.style = style
            self.scope = scope
            comparison = fresh ?? GitComparison(base: "", name: nil, files: [])
            stamps = current
            seenSignature = known == fresh?.files.map(\.path) ? signature : nil
            for (path, stamp) in seen where stamp != current[path].map({ $0 + (fresh?.key ?? "") }) { seen[path] = nil; closed.remove(path) }
            for file in fresh?.files ?? [] where (file.added ?? 0) + (file.removed ?? 0) > 1500 && !old.contains(where: { $0.path == file.path }) { closed.insert(file.path) }
        } catch {
            if !Task.isCancelled { issue = error.localizedDescription }
        }
    }

    private func reload(_ path: String, _ comparison: GitComparison?, _ style: GitDiffStyle) async {
        guard let comparison, let file = comparison.files.first(where: { $0.path == path }) else { loaded[path] = nil; return }
        let git = git, base = comparison.base, tip = comparison.tip
        do {
            let drawn = try await DrawnPatch.read({ try git.patch(file, since: base, until: tip, style: style) },
                                                  versions: { try git.versions(file.path, original: file.original, since: base, until: tip) })
            loaded[path] = .success(drawn)
        } catch { if !Task.isCancelled { loaded[path] = .failure(error) } }
    }

    func load(_ file: GitDelta) async {
        guard loaded[file.path] == nil else { return }
        // Another range may be chosen while Git is still reading.
        while !Task.isCancelled {
            let (key, style) = (comparison?.key, self.style)
            await reload(file.path, comparison, style)
            if key == comparison?.key, style == self.style { return }
            loaded[file.path] = nil
        }
    }

    func isSeen(_ file: GitDelta) -> Bool { seen[file.path] != nil }

    func toggleSeen(_ file: GitDelta) {
        if seen.removeValue(forKey: file.path) != nil { closed.remove(file.path) }
        else {
            seen[file.path] = (stamps[file.path] ?? "") + (comparison?.key ?? "")
            closed.insert(file.path)
        }
    }
}

/// Every changed file below the other, to read through once before a commit or a pull request.
struct AllChangesView: View {
    let tree: WorktreeRecord
    let leaf: UUID
    @ObservedObject var workbench: WorkbenchState
    @ObservedObject var model: AllChangesModel
    @AppStorage("diffSides") private var sides = true
    @AppStorage("diffIgnoreSpace") private var ignoreSpace = false
    @State private var wholeFile = false
    @State private var draft: DiffDraft?
    @State private var refresh = UUID()

    private var style: GitDiffStyle { GitDiffStyle(wholeFile: wholeFile, ignoreSpace: ignoreSpace) }
    private struct Request: Equatable { let id: UUID; let style: GitDiffStyle; let scope: GitScope? }

    var body: some View {
        GeometryReader { proxy in
            let roomy = proxy.size.width >= 680
            ScrollViewReader { scroll in
                VStack(spacing: 0) {
                    header(roomy: roomy, scroll)
                    PelorusTheme.border.frame(height: 1)
                    if let issue = model.issue { Text(verbatim: issue).font(.callout).foregroundStyle(PelorusTheme.amber).padding(8) }
                    if let comparison = model.comparison {
                        if comparison.files.isEmpty { empty } else { files(comparison, sides: sides && roomy) }
                    } else if model.issue == nil { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
                    else { Spacer() }
                    ReviewNotesBar(tree: tree, leaf: leaf, workbench: workbench)
                }
            }
        }
        .background(PelorusTheme.canvas)
        .onChange(of: workbench.gitRevision) { _, _ in refresh = UUID() }
        .task(id: Request(id: refresh, style: style, scope: model.scope)) {
            while !Task.isCancelled {
                if model.comparison == nil || NSApp.isActive || SelfTest.isActive {
                    await model.refresh(style, holding: draft?.blank == false ? draft?.file : nil)
                }
                try? await Task.sleep(for: .seconds(4))
            }
        }
    }

    private var empty: some View {
        VStack(spacing: 8) {
            Image(systemName: "checkmark.circle").font(.title2).foregroundStyle(PelorusTheme.subtle)
            Text(model.noMainBranch ? "没有可以对比的主分支。" : model.scope == .branch ? "这个分支和主分支没有差别。" : model.scope == .uncommitted ? "没有未提交的改动。" : "这个提交没有改动文件。")
                .foregroundStyle(PelorusTheme.subtle)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func header(roomy: Bool, _ scroll: ScrollViewProxy) -> some View {
        let files = model.comparison?.files ?? []
        let seen = files.filter(model.isSeen).count
        return HStack(spacing: 10) {
            Picker("范围", selection: Binding(get: { model.scope ?? .uncommitted }, set: { model.scope = $0 })) {
                Text("未提交").tag(GitScope.uncommitted)
                Text("整个分支").tag(GitScope.branch)
            }.labelsHidden().pickerStyle(.segmented).fixedSize().controlSize(.small)
                .help(model.scope == .branch ? model.comparison?.name.map { Text("和 \($0) 相比的全部改动，包括没提交的") } ?? Text("整个分支") : Text("上次提交以后的改动"))
            if case .commit(let id)? = model.scope {
                Text(verbatim: "\(id.prefix(7))  \(model.comparison?.tip == id ? model.comparison?.name ?? "" : "")").font(.callout).lineLimit(1).truncationMode(.tail)
                    .help(Text(verbatim: model.comparison?.name ?? ""))
            }
            if !files.isEmpty {
                Menu {
                    ForEach(files) { file in
                        Button { model.closed.remove(file.path); scroll.scrollTo(file.path, anchor: .top) } label: {
                            if model.isSeen(file) { Label { Text(verbatim: file.path) } icon: { Image(systemName: "checkmark") } }
                            else { Text(verbatim: file.path) }
                        }
                    }
                } label: { Text("\(files.count) 个文件").font(.callout) }
                    .menuStyle(.borderlessButton).tint(PelorusTheme.ink).fixedSize().help("跳到一个文件")
                // The water rises with every file that has been looked at.
                Text("看过 \(String(seen * 100 / files.count) + "%")").font(.system(size: 11).monospacedDigit()).foregroundStyle(PelorusTheme.ink)
                    .padding(.horizontal, 10).frame(height: 24)
                    .background { if seen > 0 { Water(level: Double(seen) / Double(files.count), wave: 12, height: 3).fill(PelorusTheme.accent.opacity(0.28)) } }
                    .clipShape(Capsule()).overlay(Capsule().stroke(PelorusTheme.border)).fixedSize()
                    .animation(.easeOut(duration: 0.3), value: seen)
            }
            Spacer(minLength: 0)
            DiffStyleControls(wholeFile: $wholeFile, roomy: roomy) { Task { await model.refresh(style, force: true) } }
        }.padding(.horizontal, 12).frame(height: 38).background(PelorusTheme.sidebar)
    }

    private func files(_ comparison: GitComparison, sides: Bool) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: .sectionHeaders) {
                ForEach(comparison.files) { file in
                    Section {
                        if !model.closed.contains(file.path) {
                            switch model.loaded[file.path] {
                            case .success(let drawn): diffLines(drawn, sides: sides, draft: $draft, add: add)
                            case .failure(let error): Text(verbatim: error.localizedDescription).foregroundStyle(PelorusTheme.amber).padding(16)
                            case nil: ProgressView().controlSize(.small).padding(16).frame(height: 120, alignment: .top).task { await model.load(file) }
                            }
                        }
                    } header: { title(file) }
                }
            }.padding(.bottom, 24)
        }
    }

    private func title(_ file: GitDelta) -> some View {
        let closed = model.closed.contains(file.path), seen = model.isSeen(file)
        return HStack(spacing: 8) {
            Button { if closed { model.closed.remove(file.path) } else { model.closed.insert(file.path) } } label: {
                HStack(spacing: 8) {
                    Image(systemName: closed ? "chevron.right" : "chevron.down").font(.system(size: 10, weight: .semibold)).frame(width: 12)
                    Text(verbatim: (file.path as NSString).lastPathComponent).font(.callout.weight(.medium)).foregroundStyle(seen ? PelorusTheme.subtle : PelorusTheme.ink)
                        .lineLimit(1).truncationMode(.middle).layoutPriority(1)
                    Text(verbatim: file.original.map { $0 + " → " + file.path } ?? (file.path as NSString).deletingLastPathComponent)
                        .font(.caption).foregroundStyle(PelorusTheme.tertiary).lineLimit(1).truncationMode(.head)
                    if let word = Self.word(file) { Text(word).font(.caption).foregroundStyle(PelorusTheme.subtle).fixedSize() }
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).help(Text(verbatim: file.path))
            if let added = file.added, added > 0 { Text(verbatim: "+\(added)").foregroundStyle(PelorusTheme.live) }
            if let removed = file.removed, removed > 0 { Text(verbatim: "−\(removed)").foregroundStyle(PelorusTheme.removedLine) }
            if file.kind != .removed {
                Button { workbench.openFileTab(path: file.path, inLeaf: leaf) } label: { Text(WorkspacePreview.handles(file.path) ? "打开" : "编辑").foregroundStyle(PelorusTheme.subtle) }
                    .buttonStyle(.plain).fixedSize()
            }
            Toggle("看过了", isOn: Binding(get: { seen }, set: { _ in model.toggleSeen(file) })).toggleStyle(.checkbox).font(.caption).fixedSize()
                .help("收起这个文件。它再有改动时会重新出现。")
        }
        .font(.caption.monospacedDigit()).padding(.horizontal, 12).frame(height: 34)
        .background(PelorusTheme.sidebar)
        .overlay(alignment: .bottom) { PelorusTheme.border.frame(height: 1) }
    }

    private static func word(_ file: GitDelta) -> LocalizedStringKey? {
        switch file.kind {
        case .added: return "新文件"
        case .removed: return "已删除"
        case .moved: return "已移动"
        case .changed: return nil
        }
    }

    private func add(_ patch: GitPatch, _ item: DiffDraft) {
        if workbench.add(item, of: patch, in: tree.id) { draft = nil }
        refresh = UUID()
    }
}
