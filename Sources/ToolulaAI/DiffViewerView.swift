import SwiftUI
import ToolulaCore

struct DiffViewerView: View {
    let worktree: WorktreeRecord
    let filePath: String
    let staged: Bool
    let leaf: UUID
    @ObservedObject var workbench: WorkbenchState
    @AppStorage("diffSides") private var sides = true
    @AppStorage("diffIgnoreSpace") private var ignoreSpace = false
    @State private var wholeFile = false
    @State private var drawn: DrawnPatch?
    @State private var shownStyle: GitDiffStyle?
    @State private var draft: DiffDraft?
    @State private var issue: String?
    @State private var refresh = UUID()
    @State private var stop: Int?
    /// A picture can change while Git still says no more than "binary".
    @State private var stamp = ""

    private var style: GitDiffStyle { GitDiffStyle(wholeFile: wholeFile, ignoreSpace: ignoreSpace) }
    private struct Request: Equatable { let id: UUID; let style: GitDiffStyle }

    var body: some View {
        GeometryReader { proxy in
            let roomy = proxy.size.width >= 680
            ScrollViewReader { scroll in
                VStack(spacing: 0) {
                    header(roomy: roomy, scroll)
                    PelorusTheme.border.frame(height: 1)
                    if let issue { Text(verbatim: issue).font(.callout).foregroundStyle(PelorusTheme.amber).padding(8) }
                    if let drawn {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 0) {
                                diffLines(drawn, sides: sides && roomy, draft: $draft, add: add)
                            }.padding(.bottom, 24)
                        }
                    } else if issue == nil { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
                    else { Spacer() }
                    ReviewNotesBar(tree: worktree, leaf: leaf, workbench: workbench)
                }
            }
        }
        .background(PelorusTheme.canvas)
        .onChange(of: workbench.gitRevision) { _, _ in refresh = UUID() }
        .task(id: Request(id: refresh, style: style)) {
            // An agent may be writing this file right now.
            while !Task.isCancelled {
                if drawn == nil || NSApp.isActive || SelfTest.isActive { await read() }
                try? await Task.sleep(for: .seconds(4))
            }
        }
    }

    private func header(roomy: Bool, _ scroll: ScrollViewProxy) -> some View {
        HStack(spacing: 10) {
            Text(verbatim: (filePath as NSString).lastPathComponent).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                .help(Text(verbatim: filePath)).layoutPriority(1)
            Text(staged ? "将提交" : "未提交").font(.caption).foregroundStyle(PelorusTheme.subtle).fixedSize()
            Spacer(minLength: 0)
            if let stops = drawn?.stops, stops.count > 1 {
                HStack(spacing: 6) {
                    Button { jump(-1, stops, sides: sides && roomy, scroll) } label: { Image(systemName: "chevron.up").frame(width: 16, height: 16) }
                        .help("上一处改动").accessibilityLabel(Text("上一处改动"))
                    Text(verbatim: "\((stop ?? 0) + 1)/\(stops.count)").font(.caption.monospacedDigit()).foregroundStyle(PelorusTheme.subtle)
                    Button { jump(1, stops, sides: sides && roomy, scroll) } label: { Image(systemName: "chevron.down").frame(width: 16, height: 16) }
                        .help("下一处改动").accessibilityLabel(Text("下一处改动"))
                }.buttonStyle(.plain).fixedSize()
            }
            DiffStyleControls(wholeFile: $wholeFile, roomy: roomy) { refresh = UUID() }
            Button("编辑文件") {
                workbench.openFileTab(path: filePath, line: staged ? nil : draft?.row.new, inLeaf: leaf)
            }.controlSize(.small).fixedSize()
        }.padding(.horizontal, 12).frame(height: 38).background(PelorusTheme.sidebar)
    }

    private func jump(_ step: Int, _ stops: [Int], sides: Bool, _ scroll: ScrollViewProxy) {
        let next = min(max((stop ?? 0) + step, 0), stops.count - 1)
        stop = next
        withAnimation(.easeOut(duration: 0.2)) { scroll.scrollTo(DrawnPatch.Place(file: filePath, row: stops[next], sides: sides), anchor: UnitPoint(x: 0, y: 0.25)) }
    }

    private func add(_ patch: GitPatch, _ item: DiffDraft) {
        if workbench.add(item, of: patch, in: worktree.id) { draft = nil }
        refresh = UUID()
    }

    private func read() async {
        let git = GitWorkbench(root: worktree.path), style = style, path = filePath, staged = staged
        do {
            let patch = try await Task.detached { try git.patch(path: path, staged: staged, style: style) }.value
            guard !Task.isCancelled else { return }
            let date = DrawnPatch.stamp(git.root, path)
            if patch != drawn?.patch || style != shownStyle || patch.binary && date != stamp {
                // The line under a half-written note must not move away.
                if let draft, !draft.blank, patch != drawn?.patch, style == shownStyle {
                    issue = String(localized: "文件刚刚又变了。写完这条批注后会显示最新内容。")
                    return
                }
                let fresh = try await DrawnPatch.read({ patch }, versions: {
                    try git.versions(path, original: patch.original, since: staged ? "HEAD" : patch.conflict ? ":2" : "", staged: staged)
                })
                guard !Task.isCancelled else { return }
                if fresh.stops != drawn?.stops { stop = nil }
                if draft?.blank == true, fresh.patch != drawn?.patch { draft = nil }
                drawn = fresh
                shownStyle = style
                stamp = date
            }
            issue = nil
            #if TOOLULA_SELFTEST
            if CommandLine.arguments.contains("--git-test"), draft == nil, let row = patch.rows.first(where: { $0.kind == .added }) {
                draft = DiffDraft(file: path, row: row, text: "test")
            }
            #endif
        } catch {
            guard !Task.isCancelled else { return }
            if draft?.blank != false { drawn = nil; draft = nil }
            issue = error.localizedDescription
        }
    }
}
