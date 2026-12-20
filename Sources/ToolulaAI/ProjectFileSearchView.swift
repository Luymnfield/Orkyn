import SwiftUI
import ToolulaCore

struct ProjectFileSearchView: View {
    let worktree: WorktreeRecord
    let includeIgnored: Bool
    let open: (ProjectFileSearch.Hit) -> Void
    @State var search: ProjectFileSearch
    @State private var files: WorktreeFiles?
    @State private var results = ProjectFileSearch.Results()
    @State private var completed: ProjectFileSearch?
    @State private var failure: String?
    @State private var index = 0
    @FocusState private var focused: Bool
    @Environment(\.dismiss) private var dismiss

    private var waiting: Bool { completed != search && failure == nil }
    private var emptyTerm: Bool { search.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "folder").foregroundStyle(PelorusTheme.accentText)
                Text(verbatim: worktree.displayName ?? worktree.name).lineLimit(1).truncationMode(.middle)
                Spacer()
                Picker("搜索范围", selection: $search.mode) {
                    Text("文件名").tag(FileSearchMode.name)
                    Text("文件内容").tag(FileSearchMode.content)
                }
                .labelsHidden().pickerStyle(.segmented).fixedSize()
                .onChange(of: search.mode) { _, _ in focused = true }
                Button { dismiss() } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(PelorusTheme.subtle).accessibilityLabel(Text("关闭搜索"))
            }
            .padding(.horizontal, 20).padding(.vertical, 12)
            HStack(spacing: 12) {
                Image(systemName: "magnifyingglass").foregroundStyle(PelorusTheme.accentText)
                TextField(search.mode == .name ? String(localized: "输入文件名或路径，可加 :行号") : String(localized: "搜索当前工作区的文件内容"),
                          text: $search.query)
                    .textFieldStyle(.plain).font(.title3).focused($focused)
                    .onSubmit { select(index) }
                if search.mode == .content {
                    Toggle(isOn: $search.caseSensitive) { Text(verbatim: "Aa").font(.body.monospaced()) }
                        .toggleStyle(.button).help("区分大小写").accessibilityLabel(Text("区分大小写"))
                }
                if waiting { ProgressView().controlSize(.small) }
            }
            .padding(.horizontal, 16).frame(height: 44).pelorusCard(cornerRadius: 10)
            .padding(.horizontal, 16).padding(.bottom, 8)
            resultsList
            PelorusTheme.border.frame(height: 1)
            HStack(spacing: 12) {
                if let failure {
                    Text(verbatim: failure).foregroundStyle(PelorusTheme.amber).lineLimit(2)
                } else if let files {
                    Text("\(files.paths.count) 个文件")
                    if !waiting && results.truncated { Text("仅显示前 200 条") }
                    if !waiting && results.skipped > 0 {
                        Text("跳过 \(results.skipped) 个文件").help("仅搜索不超过 2 MB 的 UTF-8 文本文件")
                    }
                }
                Spacer()
                Text("↑↓ 选择    ↩ 打开    esc 关闭")
            }
            .font(.caption).foregroundStyle(PelorusTheme.subtle)
            .padding(.horizontal, 20).frame(height: 36)
        }
        .frame(width: 660, height: 465)
        .background(PelorusTheme.canvas).tint(PelorusTheme.accent)
        .onAppear { focused = true }
        .onExitCommand { dismiss() }
        .onKeyPress(.downArrow) { index = min(index + 1, max(0, results.hits.count - 1)); return .handled }
        .onKeyPress(.upArrow) { index = max(0, index - 1); return .handled }
        .task {
            do {
                files = try await WorktreeFiles(root: URL(fileURLWithPath: worktree.path), includeIgnored: includeIgnored)
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
        .task(id: files == nil ? nil : search) {
            guard let files else { return }
            let request = search
            index = 0
            do {
                if !emptyTerm { try await Task.sleep(for: .milliseconds(request.mode == .content ? 230 : 70)) }
                let hits = try await request.run(in: files)
                try Task.checkCancellation()
                guard request == search else { return }
                results = hits
                index = 0
                completed = request
            } catch is CancellationError {
                return
            } catch {
                failure = error.localizedDescription
            }
        }
    }

    @ViewBuilder private var resultsList: some View {
        if completed == search, !results.hits.isEmpty {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(Array(results.hits.enumerated()), id: \.element.id) { i, hit in
                            resultRow(hit, i).id(i)
                        }
                    }
                    .padding(.horizontal, 16).padding(.vertical, 4)
                }
                .onChange(of: index) { _, i in proxy.scrollTo(i) }
            }
        } else {
            VStack(spacing: 8) {
                Image(systemName: "doc.text.magnifyingglass").font(.title)
                if waiting { Text("正在搜索…") }
                else if failure != nil { Text("无法读取工作区") }
                else if emptyTerm && search.mode == .content { Text("仅搜索不超过 2 MB 的 UTF-8 文本文件") }
                else { Text("没有找到匹配的结果") }
            }
            .foregroundStyle(PelorusTheme.subtle)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func resultRow(_ hit: ProjectFileSearch.Hit, _ i: Int) -> some View {
        let parent = (hit.path as NSString).deletingLastPathComponent
        return Button { select(i) } label: {
            HStack(spacing: 12) {
                Image(systemName: "doc.text").foregroundStyle(PelorusTheme.accentText)
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(verbatim: (hit.path as NSString).lastPathComponent).fontWeight(.medium)
                        if let line = hit.line {
                            Text(verbatim: "L\(line)").foregroundStyle(PelorusTheme.accentText).font(.caption.monospaced())
                        }
                        if !parent.isEmpty {
                            Text(verbatim: parent).font(.caption).foregroundStyle(PelorusTheme.subtle).truncationMode(.middle)
                        }
                    }
                    if !hit.snippet.isEmpty { snippet(hit.snippet).font(.callout.monospaced()) }
                }
                .lineLimit(1)
                Spacer(minLength: 0)
                if i == index { Image(systemName: "return").foregroundStyle(PelorusTheme.accentText) }
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(i == index ? PelorusTheme.navSelected : .clear, in: RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityAddTraits(i == index ? .isSelected : [])
    }

    private func snippet(_ text: String) -> Text {
        let needle = search.query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let range = text.range(of: needle, options: search.caseSensitive ? [] : .caseInsensitive) else {
            return Text(verbatim: text)
        }
        return Text(verbatim: String(text[..<range.lowerBound])) +
            Text(verbatim: String(text[range])).bold().foregroundColor(PelorusTheme.accentText) +
            Text(verbatim: String(text[range.upperBound...]))
    }

    private func select(_ i: Int) {
        guard completed == search, results.hits.indices.contains(i) else { return }
        open(results.hits[i])
        dismiss()
    }
}
