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

    private var activePath: String? {
        let leaf = workbench.focusedLeaf
        guard case .file(let path, _) = leaf.tabs.first(where: { $0.id == leaf.activeTabId })?.kind else { return nil }
        return path
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 8) {
                Text("文件").font(PelorusTheme.editorialFont(size: 16, weight: .semibold))
                if let files { Text(verbatim: "\(files.paths.count)").font(.caption).foregroundStyle(PelorusTheme.subtle) }
                Spacer()
                Button { expanded.removeAll() } label: { Image(systemName: "arrow.up.left.and.arrow.down.right") }
                    .disabled(expanded.isEmpty).help("折叠全部").accessibilityLabel(Text("折叠全部"))
                Button { reload += 1 } label: { Image(systemName: "arrow.clockwise") }
                    .help("刷新文件").accessibilityLabel(Text("刷新文件"))
                Menu {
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
                searchButton(.name, "快速打开文件", "doc.text.magnifyingglass", "⌘P")
                searchButton(.content, "搜索文件内容", "magnifyingglass", "⌥⌘F")
            }
            .padding(4).pelorusCard()
            if let failure {
                Text(verbatim: failure).font(.caption).foregroundStyle(PelorusTheme.amber)
            } else if let files {
                if files.paths.isEmpty {
                    Text("没有可显示的文件").font(.caption).foregroundStyle(PelorusTheme.subtle)
                } else {
                    let current = activePath
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(files.visibleItems(expanded: expanded)) { item in
                            row(item, selected: item.path == current)
                        }
                    }
                }
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .task(id: "\(reload)-\(workbench.showIgnoredFiles)") {
            failure = nil
            do {
                let snapshot = try await WorktreeFiles(root: URL(fileURLWithPath: worktree.path),
                                                       includeIgnored: workbench.showIgnoredFiles)
                try Task.checkCancellation()
                files = snapshot
                reveal(activePath)
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
        .onChange(of: activePath) { _, path in reveal(path) }
    }

    private func searchButton(_ mode: FileSearchMode, _ title: LocalizedStringKey, _ icon: String, _ key: String) -> some View {
        Button { workbench.requestFileSearch(mode) } label: {
            HStack(spacing: 6) {
                Image(systemName: icon).foregroundStyle(PelorusTheme.accentText).frame(width: 14)
                Text(title).lineLimit(1).minimumScaleFactor(0.85)
                Spacer(minLength: 0)
                Text(verbatim: key).foregroundStyle(PelorusTheme.subtle).font(.caption2)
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

    private func row(_ item: WorktreeFiles.Item, selected: Bool) -> some View {
        let open = expanded.contains(item.path)
        let depth = item.path.filter { $0 == "/" }.count
        return Button {
            if item.isFolder {
                if open { expanded.remove(item.path) } else { expanded.insert(item.path) }
            } else {
                workbench.openFileTab(path: item.path)
            }
        } label: {
            HStack(spacing: 4) {
                if item.isFolder {
                    Image(systemName: open ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold)).frame(width: 10)
                }
                Image(systemName: item.isFolder ? (open ? "folder.fill" : "folder") : "doc.text")
                    .foregroundStyle(item.isFolder || selected ? PelorusTheme.accentText : PelorusTheme.subtle)
                    .frame(width: 14)
                Text(verbatim: item.name).lineLimit(1).truncationMode(.middle).minimumScaleFactor(0.9)
                Spacer(minLength: 0)
            }
            .font(.callout)
            .padding(.leading, (item.isFolder ? 3 : 9) + CGFloat(min(depth, 6)) * 10)
            .padding(.vertical, 4).padding(.trailing, 4)
            .background(selected ? PelorusTheme.navSelected : .clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(Text(verbatim: item.path))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .contextMenu {
            Button("复制相对路径") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(item.path, forType: .string)
            }
            Button("在访达中显示") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: worktree.path).appendingPathComponent(item.path)])
            }
        }
    }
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
