import SwiftUI
import ToolulaCore

enum FileSearchMode: String, Identifiable {
    case name, content
    var id: String { rawValue }
}

struct WorktreeExplorer: View {
    let worktree: WorktreeRecord
    @ObservedObject var workbench: WorkbenchState
    @State private var files: WorktreeFiles?
    @State private var expanded = Set<String>()
    @State private var reload = 0
    @State private var failure: String?
    @State private var edit: Edit?
    @State private var issue: String?
    @State private var last: Done?
    @State private var working = false
    @State private var target: String?

    /// A name being typed: for something new in `folder`, or for the item at `path`.
    private struct Edit: Equatable {
        var folder = "", path: String?, isFolder = false, text = ""
        let id = UUID()
    }
    private struct Done { let words: String; let step: FileActions.Step; let id = UUID() }

    private var actions: FileActions {
        let root = URL(fileURLWithPath: worktree.path)
        #if TOOLULA_SELFTEST
        // Test files have no place in the real Trash.
        return FileActions(root: root) { url in
            let place = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.moveItem(at: url, to: place)
            return place
        }
        #else
        return FileActions(root: root)
        #endif
    }

    private var activePath: String? {
        let leaf = workbench.focusedLeaf
        guard case .file(let path, _) = leaf.tabs.first(where: { $0.id == leaf.activeTabId })?.kind else { return nil }
        return path
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                Text("文件").font(PelorusTheme.editorialFont(size: 16, weight: .semibold))
                if let files { Text(verbatim: "\(files.paths.count)").font(.caption).foregroundStyle(PelorusTheme.subtle) }
                Spacer()
                Menu {
                    Button("新建文件") { begin(isFolder: false, in: "") }
                    Button("新建文件夹") { begin(isFolder: true, in: "") }
                } label: { Image(systemName: "plus") }
                    .menuStyle(.borderlessButton).tint(PelorusTheme.ink).menuIndicator(.hidden).fixedSize()
                    .help("新建文件或文件夹").accessibilityLabel(Text("新建文件或文件夹"))
                Menu {
                    Button("折叠全部") { expanded.removeAll() }.disabled(expanded.isEmpty)
                    Button("刷新文件") { reload += 1 }
                    Button("在访达中显示") { NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: worktree.path) }
                    if FileManager.default.fileExists(atPath: worktree.path + "/.git") {
                        Toggle("显示 Git 忽略的普通文件", isOn: $workbench.showIgnoredFiles)
                    }
                } label: { Image(systemName: "ellipsis") }
                .menuStyle(.borderlessButton).tint(PelorusTheme.ink).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel(Text("更多"))
            }
            .buttonStyle(.plain)
            VStack(spacing: 2) {
                searchButton(.name, "快速打开文件", "doc.text.magnifyingglass", .openFile)
                searchButton(.content, "搜索文件内容", "magnifyingglass", .searchText)
            }
            .padding(4).pelorusCard()
            if let issue {
                HStack(alignment: .top) {
                    Text(verbatim: issue).foregroundStyle(PelorusTheme.amber).frame(maxWidth: .infinity, alignment: .leading)
                    Button { self.issue = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain).foregroundStyle(PelorusTheme.subtle).accessibilityLabel(Text("关闭"))
                }.font(.caption)
            }
            if let last {
                HStack {
                    Text(verbatim: last.words).lineLimit(2).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
                    Button("撤销") { undo(last) }.buttonStyle(.plain).foregroundStyle(PelorusTheme.accentText).fixedSize()
                }
                .font(.caption).padding(8).pelorusCard()
                .task(id: last.id) {
                    try? await Task.sleep(for: .seconds(12))
                    if !Task.isCancelled { self.last = nil }
                }
            }
            if let failure {
                Text(verbatim: failure).font(.caption).foregroundStyle(PelorusTheme.amber)
            } else if let files {
                let current = activePath, marks = marks
                LazyVStack(alignment: .leading, spacing: 1) {
                    if let edit, edit.path == nil, edit.folder.isEmpty { field(edit, depth: 0) }
                    ForEach(files.visibleItems(expanded: expanded)) { item in
                        if let edit, edit.path == item.path { field(edit, depth: item.depth) }
                        else { row(item, selected: item.path == current, mark: marks[item.path]) }
                        if let edit, edit.path == nil, edit.folder == item.path { field(edit, depth: item.depth + 1) }
                    }
                }
                .disabled(working)
                if files.children().isEmpty, edit == nil {
                    Text("这里还没有文件。").font(.caption).foregroundStyle(PelorusTheme.subtle)
                }
                // Room to drop something at the top level.
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(target == "" ? PelorusTheme.accent : .clear, style: StrokeStyle(lineWidth: 1, dash: [4]))
                    .frame(height: 44).contentShape(Rectangle())
                    .onDrop(of: [.fileURL], isTargeted: targeting("")) { drop($0, into: "") }
                    .contextMenu {
                        Button("新建文件") { begin(isFolder: false, in: "") }
                        Button("新建文件夹") { begin(isFolder: true, in: "") }
                    }
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .task(id: "\(reload)-\(workbench.showIgnoredFiles)-\(workbench.gitRevision)") { await load() }
        // Agents create and remove files too.
        .onChange(of: workbench.gitSnapshot?.changes.map { $0.path + $0.working }) { _, _ in reload += 1 }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in reload += 1 }
        .onChange(of: activePath) { _, path in reveal(path) }
        #if TOOLULA_SELFTEST
        .onReceive(NotificationCenter.default.publisher(for: Self.testStep)) { note in
            switch note.object as? String {
            case "rename": begin(renaming: WorktreeFiles.Item(path: "Sources/Photo.swift", name: "Photo.swift", isFolder: false))
            case "commit": if var edit { edit.text = "Picture.swift"; finish(edit) }
            case "new": expanded.insert("Sources"); begin(isFolder: false, in: "Sources")
            case "trash": run { try $0.trash("Notes.md") }
            case "undo": if let last { undo(last) }
            default: break
            }
        }
        #endif
    }

    #if TOOLULA_SELFTEST
    static let testStep = Notification.Name("orkyn.test.files")
    #endif

    private func load() async {
        failure = nil
        do {
            let snapshot = try await WorktreeFiles(root: URL(fileURLWithPath: worktree.path),
                                                   includeIgnored: workbench.showIgnoredFiles, folders: true)
            try Task.checkCancellation()
            let first = files == nil
            files = snapshot
            if first { reveal(activePath) }
        } catch {
            if !Task.isCancelled { failure = error.localizedDescription }
        }
    }

    // MARK: Changing files

    private func begin(isFolder: Bool, in folder: String) {
        if !folder.isEmpty { expanded.insert(folder) }
        issue = nil
        edit = Edit(folder: folder, isFolder: isFolder)
    }

    private func begin(renaming item: WorktreeFiles.Item) {
        issue = nil
        edit = Edit(path: item.path, isFolder: item.isFolder, text: item.name)
    }

    private func finish(_ item: Edit) {
        guard edit?.id == item.id else { return }
        let name = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
        edit = nil
        guard !name.isEmpty, name != item.path.map({ ($0 as NSString).lastPathComponent }) else { return }
        if let path = item.path {
            guard saved(path) else { return }
            run(retry: item) { try $0.rename(path, to: name) }
        } else {
            run(retry: item, open: true) { try $0.create(name, in: item.folder, isFolder: item.isFolder).step }
        }
    }

    /// An editor with unsaved text would write the old file again.
    private func saved(_ path: String) -> Bool {
        guard EditorRegistry.shared.hasDraft(in: worktree.id, at: path) else { return true }
        issue = String(localized: "请先保存“\((path as NSString).lastPathComponent)”里的改动。")
        return false
    }

    private func run(retry: Edit? = nil, open: Bool = false, _ work: @escaping @Sendable (FileActions) throws -> FileActions.Step) {
        guard !working else { return }
        working = true
        issue = nil
        let actions = actions
        Task {
            defer { working = false; reload += 1 }
            do {
                let step = try await Task.detached { try work(actions) }.value
                let words: String
                switch step {
                case .made(let path):
                    words = String(localized: "已新建“\((path as NSString).lastPathComponent)”")
                case .moved(let from, let to):
                    let renamed = (from as NSString).deletingLastPathComponent == (to as NSString).deletingLastPathComponent
                    words = renamed ? String(localized: "已改名为“\((to as NSString).lastPathComponent)”")
                        : String(localized: "已移动“\((to as NSString).lastPathComponent)”")
                    if expanded.remove(from) != nil { expanded.insert(to) }
                    workbench.filesMoved(from, to: to)
                case .trashed(let path, _):
                    words = String(localized: "“\((path as NSString).lastPathComponent)”已移到废纸篓")
                    workbench.filesMoved(path, to: nil)
                }
                last = Done(words: words, step: step)
                workbench.refreshRuntimeMetrics()
                if open, let retry, case .made = step {
                    let name = retry.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    let path = (retry.folder.isEmpty ? "" : retry.folder + "/") + name.split(separator: "/").joined(separator: "/")
                    if retry.isFolder || name.hasSuffix("/") { expanded.insert(path) } else { workbench.openFileTab(path: path) }
                }
            } catch {
                issue = error.localizedDescription
                // Keep what was typed.
                if let retry, edit == nil { edit = retry }
            }
        }
    }

    private func undo(_ done: Done) {
        switch done.step {
        case .made(let path), .moved(_, let path): guard saved(path) else { return }
        case .trashed: break
        }
        last = nil
        working = true
        let actions = actions
        Task {
            defer { working = false; reload += 1 }
            do {
                try await Task.detached { try actions.undo(done.step) }.value
                switch done.step {
                case .made(let path): workbench.filesMoved(path, to: nil)
                case .moved(let from, let to): workbench.filesMoved(to, to: from)
                case .trashed: break
                }
                workbench.refreshRuntimeMetrics()
            } catch { issue = error.localizedDescription }
        }
    }

    private func targeting(_ folder: String) -> Binding<Bool> {
        Binding(get: { target == folder }, set: { if $0 { target = folder } else if target == folder { target = nil } })
    }

    /// From this list something moves. From elsewhere on this Mac it is copied, the original stays.
    private func drop(_ providers: [NSItemProvider], into folder: String) -> Bool {
        let root = URL(fileURLWithPath: worktree.path).resolvingSymlinksInPath().path + "/"
        Task {
            for provider in providers {
                guard let url = await provider.fileURL() else { continue }
                let path = url.resolvingSymlinksInPath().path
                while working { try? await Task.sleep(for: .milliseconds(50)) }
                if path.hasPrefix(root) {
                    let item = String(path.dropFirst(root.count))
                    guard (item as NSString).deletingLastPathComponent != folder, item != folder, saved(item) else { continue }
                    run { try $0.move(item, into: folder) }
                } else { run { try $0.bring(url, into: folder).step } }
            }
            if !folder.isEmpty { expanded.insert(folder) }
        }
        return true
    }

    // MARK: Rows

    private struct Mark { let color: Color; let words: LocalizedStringKey }

    /// What Git says about each file. A closed folder shows that something inside has changed.
    private var marks: [String: Mark] {
        guard let state = workbench.gitSnapshot, state.root == worktree.path else { return [:] }
        var marks: [String: Mark] = [:]
        for change in state.changes {
            marks[change.path] = change.conflict ? Mark(color: PelorusTheme.amber, words: "两边都改了")
                : change.untracked || change.index == "A" ? Mark(color: PelorusTheme.live, words: "新文件") : Mark(color: PelorusTheme.subtle, words: "已修改")
            var folder = (change.path as NSString).deletingLastPathComponent
            while !folder.isEmpty, marks[folder] == nil {
                if !expanded.contains(folder) { marks[folder] = Mark(color: PelorusTheme.subtle, words: "里面有改动") }
                folder = (folder as NSString).deletingLastPathComponent
            }
        }
        return marks
    }

    private func searchButton(_ mode: FileSearchMode, _ title: LocalizedStringKey, _ icon: String, _ key: MenuAction) -> some View {
        Button { workbench.requestFileSearch(mode) } label: {
            HStack(spacing: 6) {
                Image(systemName: icon).foregroundStyle(PelorusTheme.subtle).frame(width: 14)
                Text(title).lineLimit(1).minimumScaleFactor(0.85)
                Spacer(minLength: 0)
                ShortcutText(key).foregroundStyle(PelorusTheme.subtle).font(.caption2)
            }
            .padding(4).contentShape(Rectangle())
        }
        .buttonStyle(.plain).font(.callout)
    }

    private func reveal(_ path: String?) {
        guard let path else { return }
        var dir = (path as NSString).deletingLastPathComponent
        while !dir.isEmpty && dir != "/" {
            expanded.insert(dir)
            dir = (dir as NSString).deletingLastPathComponent
        }
    }

    private func field(_ item: Edit, depth: Int) -> some View {
        FileNameField(text: item.text, isFolder: item.isFolder) { text in
            var item = item
            item.text = text
            finish(item)
        } cancel: { if edit?.id == item.id { edit = nil } }
            .padding(.leading, 9 + CGFloat(min(depth, 6)) * 10).id(item.id)
    }

    private func open(_ item: WorktreeFiles.Item) {
        if !item.isFolder { workbench.openFileTab(path: item.path) }
        else if expanded.contains(item.path) { expanded.remove(item.path) }
        else { expanded.insert(item.path) }
    }

    private func row(_ item: WorktreeFiles.Item, selected: Bool, mark: Mark?) -> some View {
        let isOpen = expanded.contains(item.path)
        // Beside a file, inside a folder.
        let folder = item.isFolder ? item.path : (item.path as NSString).deletingLastPathComponent
        return HStack(spacing: 4) {
            if item.isFolder {
                Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                    .font(.system(size: 10, weight: .semibold)).frame(width: 10)
            }
            Image(systemName: item.isFolder ? (isOpen ? "folder.fill" : "folder") : "doc.text")
                .foregroundStyle(selected ? PelorusTheme.accentText : PelorusTheme.subtle)
                .frame(width: 14)
            Text(verbatim: item.name).lineLimit(1).truncationMode(.middle).minimumScaleFactor(0.9)
            Spacer(minLength: 0)
            if let mark { Circle().fill(mark.color).frame(width: 6, height: 6).help(mark.words).accessibilityLabel(Text(mark.words)) }
        }
        .font(.callout)
        .padding(.leading, (item.isFolder ? 3 : 9) + CGFloat(min(item.depth, 6)) * 10)
        .padding(.vertical, 4).padding(.trailing, 6)
        .background(selected || item.isFolder && target == item.path ? PelorusTheme.navSelected : .clear, in: RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
        .onTapGesture { open(item) }
        .help(Text(verbatim: item.path))
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { open(item) }
        .onDrag { NSItemProvider(object: URL(fileURLWithPath: worktree.path).appendingPathComponent(item.path) as NSURL) }
        .onDrop(of: [.fileURL], isTargeted: targeting(folder)) { drop($0, into: folder) }
        .contextMenu {
            Button("新建文件") { begin(isFolder: false, in: folder) }
            Button("新建文件夹") { begin(isFolder: true, in: folder) }
            Divider()
            Button("重命名") { begin(renaming: item) }
            Button("制作副本") { run { try $0.duplicate(item.path).step } }
            Button("移到废纸篓") { if saved(item.path) { run { try $0.trash(item.path) } } }
            Divider()
            Button("复制相对路径") { copy(item.path) }
            Button("复制完整路径") { copy(worktree.path + "/" + item.path) }
            Divider()
            if item.isFolder { Button("在这里打开终端") { workbench.openNewTerminal(title: item.name, folder: item.path) } }
            Button("在访达中显示") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: worktree.path).appendingPathComponent(item.path)])
            }
        }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// Return accepts, Escape cancels. Clicking elsewhere accepts too, as in the Finder.
private struct FileNameField: View {
    @State var text: String
    let isFolder: Bool
    let commit: (String) -> Void
    let cancel: () -> Void
    @FocusState private var focused: Bool
    @State private var had = false

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: isFolder ? "folder" : "doc.text").foregroundStyle(PelorusTheme.subtle).frame(width: 14)
            TextField(isFolder ? "文件夹名称" : "文件名称", text: $text).textFieldStyle(.plain).focused($focused)
                .onSubmit { commit(text) }.onExitCommand(perform: cancel)
        }
        .font(.callout).padding(.vertical, 4).padding(.horizontal, 6)
        .background(PelorusTheme.surface, in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(PelorusTheme.accent.opacity(0.6)))
        .onAppear { focused = true }
        .onChange(of: focused) { _, now in
            if now { had = true } else if had { commit(text) }
        }
    }
}

private extension NSItemProvider {
    func fileURL() async -> URL? {
        await withCheckedContinuation { done in
            _ = loadObject(ofClass: URL.self) { url, _ in done.resume(returning: url?.isFileURL == true ? url : nil) }
        }
    }
}

private extension WorktreeFiles.Item {
    var depth: Int { path.filter { $0 == "/" }.count }
}

extension WorktreeFiles {
    func visibleItems(expanded: Set<String>) -> [Item] {
        var items: [Item] = []
        func visit(_ folder: String) {
            for item in children(of: folder) {
                items.append(item)
                if item.isFolder && expanded.contains(item.path) { visit(item.path) }
            }
        }
        visit("")
        return items
    }
}
