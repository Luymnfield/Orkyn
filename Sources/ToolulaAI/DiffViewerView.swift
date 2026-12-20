import SwiftUI
import ToolulaCore

struct DiffViewerView: View {
    let worktree: WorktreeRecord
    let filePath: String
    let staged: Bool
    let leaf: UUID
    @ObservedObject var workbench: WorkbenchState
    @EnvironmentObject var chat: ChatStore
    @State private var patch: GitPatch?
    @State private var selected: GitPatch.Row?
    @State private var note = ""
    @State private var issue: String?
    @State private var refresh = UUID()
    @State private var checking = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "doc.text.magnifyingglass").foregroundStyle(PelorusTheme.accentText)
                Text(verbatim: filePath).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
                Text(staged ? "已暂存" : "工作区").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("编辑文件") {
                    workbench.openFileTab(path: filePath, line: staged ? nil : selected?.new, inLeaf: leaf)
                }.controlSize(.small)
                Button { refresh = UUID() } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.plain).accessibilityLabel(Text("刷新差异"))
            }.padding(.horizontal, 12).frame(height: 38).background(PelorusTheme.sidebar)
            Divider()
            if let issue {
                Text(verbatim: issue).foregroundStyle(PelorusTheme.amber).padding(8)
            }
            Group {
                if let patch {
                    if patch.binary { Text("二进制文件无法逐行批注。").foregroundStyle(.secondary) }
                    else if patch.rows.isEmpty { Text("没有文本差异。").foregroundStyle(.secondary) }
                    else {
                        GeometryReader { proxy in
                            ScrollView([.vertical, .horizontal]) {
                                LazyVStack(alignment: .leading, spacing: 0) {
                                    ForEach(patch.rows) { row in
                                        line(row, width: proxy.size.width)
                                    }
                                }.padding(.vertical, 8)
                            }
                        }
                    }
                } else if issue == nil { ProgressView() }
                else { Color.clear }
            }.frame(maxWidth: .infinity, maxHeight: .infinity).background(PelorusTheme.canvas)

            if let selected, let address = selected.address, let patch {
                Divider()
                HStack {
                    Text(verbatim: address).font(.caption.monospaced().bold()).foregroundStyle(PelorusTheme.accentText)
                    TextField("针对这一行写下批注或修改要求…", text: $note).textFieldStyle(.roundedBorder)
                    Menu("加入 Agent 草稿") {
                        ForEach(NativeAgent.allCases, id: \.self) { agent in
                            Button { deliver(patch, selected) { workbench.openAgent(agent, inLeaf: leaf, draft: $0) } }
                                label: { Text(verbatim: agent.name) }
                        }
                        Divider()
                        if let id = chat.current?.id {
                            Button("发送至当前对话") { deliver(patch, selected) { chat.send($0, to: id) } }
                        }
                        Button("复制批注") {
                            if let text = patch.annotation(row: selected.id, note: note) {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(text, forType: .string)
                            }
                        }
                    }.fixedSize().disabled(note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button { self.selected = nil; note = ""; refresh = UUID() } label: { Image(systemName: "xmark") }
                        .buttonStyle(.plain).accessibilityLabel(Text("取消批注"))
                }.controlSize(.small).padding(12).background(PelorusTheme.sidebar)
            }
        }
        .disabled(checking)
        .onChange(of: workbench.gitRevision) { _, _ in refresh = UUID() }
        .task(id: refresh) {
            do {
                let fresh = try await read()
                guard !Task.isCancelled else { return }
                if !note.isEmpty, patch != fresh { issue = GitIssue.stale.localizedDescription; return }
                if patch != fresh { selected = nil }
                patch = fresh
                issue = nil
                #if TOOLULA_SELFTEST
                if ProcessInfo.processInfo.arguments.contains("--git-test") {
                    selected = fresh.rows.first { $0.kind == .added }
                }
                #endif
            } catch {
                guard !Task.isCancelled else { return }
                if note.isEmpty { patch = nil; selected = nil }
                issue = error.localizedDescription
            }
        }
    }

    private func line(_ row: GitPatch.Row, width: CGFloat) -> some View {
        let active = row.id == selected?.id
        let color: Color = row.kind == .added ? PelorusTheme.live : row.kind == .removed ? PelorusTheme.removedLine :
            row.kind == .hunk ? PelorusTheme.accentText : .primary
        let mark = row.kind == .added ? "+" : row.kind == .removed ? "−" : " "
        return HStack(spacing: 8) {
            Text(verbatim: row.old.map(String.init) ?? "").frame(width: 46, alignment: .trailing).foregroundStyle(.secondary)
            Text(verbatim: row.new.map(String.init) ?? "").frame(width: 46, alignment: .trailing).foregroundStyle(.secondary)
            Button { selected = row } label: {
                Image(systemName: active ? "bubble.left.fill" : "plus.bubble")
                    .foregroundStyle(active ? PelorusTheme.accentText : .secondary)
            }.buttonStyle(.plain).opacity(row.address == nil ? 0 : 1)
                .disabled(row.address == nil || (!active && !note.isEmpty))
                .accessibilityLabel(Text("批注第 \(row.new ?? row.old ?? 0) 行"))
            Text(verbatim: mark).foregroundStyle(color)
            Text(verbatim: row.text).foregroundStyle(color).fixedSize().textSelection(.enabled)
        }
        .font(.system(size: 13, design: .monospaced))
        .padding(.trailing, 12).frame(minWidth: width, maxWidth: .infinity, minHeight: 23, alignment: .leading)
        .background(active ? PelorusTheme.accent.opacity(0.16) : color.opacity(row.kind == .context || row.kind == .info ? 0 : 0.075))
    }

    private func read() async throws -> GitPatch {
        let git = GitWorkbench(root: worktree.path)
        return try await Task.detached { [filePath, staged] in try git.patch(path: filePath, staged: staged) }.value
    }

    private func deliver(_ source: GitPatch, _ row: GitPatch.Row, using action: @escaping (String) -> Void) {
        guard let payload = source.annotation(row: row.id, note: note) else { return }
        checking = true
        Task {
            defer { checking = false }
            do {
                guard try await read() == source, workbench.selectedWorktreeId == worktree.id,
                      selected == row, patch == source else { throw GitIssue.stale }
                action(payload)
                note = ""
                selected = nil
                issue = nil
            } catch { issue = error.localizedDescription }
        }
    }
}
