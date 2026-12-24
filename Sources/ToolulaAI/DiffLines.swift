import SwiftUI
import ToolulaCore

/// A patch with everything that drawing it needs, worked out once and off the main thread.
struct DrawnPatch: Sendable {
    /// Row numbers repeat in every file and in both layouts. A lazy list keeps old lines on screen when their names are the same.
    struct Place: Hashable, Sendable { let file: String; let row: Int; let sides: Bool }
    struct Line<Value: Sendable>: Identifiable, Sendable { let id: Place; let value: Value }

    let patch: GitPatch
    let rows: [Line<GitPatch.Row>]
    let pairs: [Line<GitPatch.Pair>]
    let stops: [Int]
    fileprivate let details: [Int: [NSRange]]
    fileprivate let code: [Int: [(NSRange, SyntaxHighlighter.Token)]]
    var pictures: (old: NSImage?, new: NSImage?)?

    init(_ patch: GitPatch) {
        self.patch = patch
        // Nothing is left out before the first line, and the title already says that a file is new or gone.
        var hidden = Set(patch.rows.filter { $0.kind == .info && ($0.text.hasPrefix("new file mode") || $0.text.hasPrefix("deleted file mode")) }.map(\.id))
        if let hunk = patch.rows.first(where: { $0.kind == .hunk }), patch.rows.indices.contains(hunk.id + 1) {
            let next = patch.rows[hunk.id + 1]
            if (next.old ?? 1) == 1, (next.new ?? 1) == 1 { hidden.insert(hunk.id) }
        }
        rows = patch.rows.filter { !hidden.contains($0.id) }.map { Line(id: Place(file: patch.path, row: $0.id, sides: false), value: $0) }
        pairs = patch.pairs().filter { !hidden.contains($0.id) }.map { Line(id: Place(file: patch.path, row: $0.id, sides: true), value: $0) }
        stops = patch.stops
        details = patch.details()
        let language = (patch.path as NSString).pathExtension.lowercased()
        var code: [Int: [(NSRange, SyntaxHighlighter.Token)]] = [:]
        if !SyntaxHighlighter.family(language).isEmpty {
            // Each side is read as one text, so that a comment over several lines stays one.
            for side in [GitPatch.Row.Kind.removed, .added] {
                let rows = patch.rows.filter { $0.kind == side || $0.kind == .context }
                let text = rows.map(\.text).joined(separator: "\n")
                guard text.utf8.count <= 256 * 1024 else { continue }
                var index = 0, start = 0
                for (range, token) in SyntaxHighlighter.tokens(text, lang: language) {
                    var part = NSRange(range, in: text)
                    while index < rows.count, part.length > 0 {
                        let length = rows[index].text.utf16.count
                        if part.location > start + length { start += length + 1; index += 1; continue }
                        let inside = min(part.length, start + length - part.location)
                        if inside > 0, side == .added || rows[index].kind == .removed {
                            code[rows[index].id, default: []].append((NSRange(location: part.location - start, length: inside), token))
                        }
                        guard inside < part.length else { break }
                        part = NSRange(location: start + length + 1, length: part.length - inside - 1)
                        start += length + 1
                        index += 1
                    }
                }
            }
        }
        self.code = code
    }

    @MainActor func text(_ row: GitPatch.Row) -> AttributedString {
        var result = AttributedString(row.text.isEmpty ? " " : row.text)
        func paint(_ range: NSRange, _ change: (Range<AttributedString.Index>) -> Void) {
            guard let part = Range(range, in: row.text), let low = AttributedString.Index(part.lowerBound, within: result),
                  let high = AttributedString.Index(part.upperBound, within: result), low < high else { return }
            change(low..<high)
        }
        for (range, token) in code[row.id] ?? [] {
            if let color = CodeEditor.palette[token] { paint(range) { result[$0].foregroundColor = Color(nsColor: color) } }
        }
        let tint = (row.kind == .added ? PelorusTheme.live : PelorusTheme.removedLine).opacity(0.24)
        for range in details[row.id] ?? [] { paint(range) { result[$0].backgroundColor = tint } }
        return result
    }

    /// Changes whenever the file is written.
    static func stamp(_ root: String, _ path: String) -> String {
        var info = stat()
        guard lstat(root + "/" + path, &info) == 0 else { return "-" }
        return "\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)-\(info.st_size)-\(info.st_ino)"
    }

    static func read(_ load: @escaping @Sendable () throws -> GitPatch, versions: @escaping @Sendable () throws -> (old: Data?, new: Data?)) async throws -> DrawnPatch {
        try await Task.detached(priority: .userInitiated) {
            var drawn = DrawnPatch(try load())
            if drawn.patch.binary, WorkspacePreview.handles(drawn.patch.path), !drawn.patch.path.lowercased().hasSuffix(".pdf") {
                let data = try versions()
                drawn.pictures = (data.old.flatMap(WorkspacePreview.thumbnail), data.new.flatMap(WorkspacePreview.thumbnail))
            }
            return drawn
        }.value
    }
}

/// The note being written, and the line it belongs to.
struct DiffDraft: Equatable {
    let file: String
    let row: GitPatch.Row
    var text = ""
    var blank: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}

/// The lines of one file, for a lazy stack. Side by side needs room for two columns.
@MainActor @ViewBuilder
func diffLines(_ drawn: DrawnPatch, sides: Bool, draft: Binding<DiffDraft?>, add: @escaping (GitPatch, DiffDraft) -> Void) -> some View {
    let patch = drawn.patch
    if let pictures = drawn.pictures {
        DiffPictures(old: pictures.old, new: pictures.new, sides: sides)
    } else if patch.binary {
        Text("这不是文本文件，无法逐行显示。").foregroundStyle(.secondary).padding(16)
    } else if patch.rows.isEmpty {
        Text("没有文本差异。").foregroundStyle(.secondary).padding(16)
    } else if sides {
        ForEach(drawn.pairs) { line in
            let pair = line.value
            VStack(spacing: 0) {
                if pair.wide, let row = pair.left { DiffHeading(row: row) }
                else {
                    HStack(alignment: .top, spacing: 0) {
                        DiffCell(drawn: drawn, row: pair.left, number: pair.left?.old, draft: draft)
                        PelorusTheme.border.frame(width: 1)
                        DiffCell(drawn: drawn, row: pair.right, number: pair.right?.new, draft: draft)
                    }.fixedSize(horizontal: false, vertical: true)
                }
                DiffNoteField(patch: patch, rows: [pair.left, pair.right].compactMap { $0 }, draft: draft, add: add)
            }
        }
    } else {
        ForEach(drawn.rows) { line in
            let row = line.value
            VStack(spacing: 0) {
                if row.kind == .hunk || row.kind == .info { DiffHeading(row: row) }
                else { DiffCell(drawn: drawn, row: row, number: row.old, other: .some(row.new), draft: draft) }
                DiffNoteField(patch: patch, rows: [row], draft: draft, add: add)
            }
        }
    }
}

/// Between two places of a file. Git's own "@@ -1,7 +1,9 @@" says nothing to most people.
private struct DiffHeading: View {
    let row: GitPatch.Row
    private var words: String {
        guard row.kind == .hunk else { return row.text }
        let parts = row.text.components(separatedBy: " @@")
        return parts.count > 1 ? parts[1...].joined(separator: " @@").trimmingCharacters(in: .whitespaces) : ""
    }
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "ellipsis")
            Text(verbatim: words).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 0)
        }
        .font(.system(size: 11, design: .monospaced)).foregroundStyle(PelorusTheme.subtle)
        .padding(.horizontal, 12).frame(minHeight: 22).background(PelorusTheme.surfaceMuted)
    }
}

private struct DiffCell: View {
    let drawn: DrawnPatch
    let row: GitPatch.Row?
    let number: Int?
    /// The second number of the one-column view.
    var other: Int??
    @Binding var draft: DiffDraft?
    @State private var hover = false

    private var active: Bool { row != nil && draft?.file == drawn.patch.path && draft?.row == row }
    private var color: Color? { row?.kind == .added ? PelorusTheme.live : row?.kind == .removed ? PelorusTheme.removedLine : nil }

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Text(verbatim: number.map(String.init) ?? "").frame(width: 38, alignment: .trailing).foregroundStyle(PelorusTheme.tertiary)
            if let other { Text(verbatim: other.map(String.init) ?? "").frame(width: 38, alignment: .trailing).foregroundStyle(PelorusTheme.tertiary) }
            ZStack {
                if let row, hover || active {
                    Button { draft = active ? nil : DiffDraft(file: drawn.patch.path, row: row) } label: {
                        Image(systemName: active ? "bubble.left.fill" : "plus.bubble").foregroundStyle(active ? PelorusTheme.accentText : PelorusTheme.subtle)
                    }.buttonStyle(.plain).disabled(!active && draft?.blank == false).help("给这一行写批注")
                } else {
                    Text(verbatim: row?.kind == .added ? "+" : row?.kind == .removed ? "−" : " ").foregroundStyle(color ?? .clear)
                }
            }.frame(width: 16, height: 18)
            if let row {
                Text(drawn.text(row)).foregroundStyle(PelorusTheme.ink).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
            } else { Spacer(minLength: 0) }
        }
        .font(.system(size: 12.5, design: .monospaced)).lineSpacing(2)
        .padding(.vertical, 2).padding(.trailing, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(active ? PelorusTheme.accent.opacity(0.14) : color?.opacity(0.10) ?? (row == nil ? PelorusTheme.surfaceMuted.opacity(0.6) : .clear))
        .contentShape(Rectangle()).onHover { hover = $0 }
        .accessibilityAction(named: Text("给这一行写批注")) { if let row, draft?.blank != false { draft = DiffDraft(file: drawn.patch.path, row: row) } }
    }
}

private struct DiffNoteField: View {
    let patch: GitPatch
    let rows: [GitPatch.Row]
    @Binding var draft: DiffDraft?
    let add: (GitPatch, DiffDraft) -> Void
    @FocusState private var focused: Bool

    var body: some View {
        if let current = draft, current.file == patch.path, rows.contains(current.row) {
            HStack(alignment: .bottom, spacing: 8) {
                TextField("这里要改什么？", text: Binding(get: { draft?.text ?? "" }, set: { draft?.text = $0 }), axis: .vertical)
                    .textFieldStyle(.plain).lineLimit(1...8).focused($focused)
                    .onSubmit { if !current.blank { add(patch, current) } }
                Button("取消") { draft = nil }.buttonStyle(.plain).foregroundStyle(PelorusTheme.subtle)
                Button("加入批注") { add(patch, current) }.buttonStyle(.pelorusPrimary).controlSize(.small).disabled(current.blank)
            }
            .padding(10).pelorusCard().padding(.horizontal, 12).padding(.vertical, 6)
            .background(PelorusTheme.canvas).onAppear { focused = true }
        }
    }
}

private struct DiffPictures: View {
    let old: NSImage?
    let new: NSImage?
    let sides: Bool

    var body: some View {
        let layout = sides ? AnyLayout(HStackLayout(alignment: .top, spacing: 16)) : AnyLayout(VStackLayout(spacing: 16))
        layout {
            picture(old, "之前", missing: "之前没有这张图")
            picture(new, "现在", missing: "这张图已删除")
        }.padding(16)
    }

    private func picture(_ image: NSImage?, _ title: LocalizedStringKey, missing: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.caption).foregroundStyle(PelorusTheme.subtle)
            if let image {
                Image(nsImage: image).resizable().scaledToFit()
                    .frame(maxWidth: min(image.size.width, 720), maxHeight: 420).pelorusCard(cornerRadius: 6)
            } else { Text(missing).font(.callout).foregroundStyle(PelorusTheme.subtle).frame(height: 80) }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// How differences are shown. The choice holds for every file.
struct DiffStyleControls: View {
    @AppStorage("diffSides") private var sides = true
    @AppStorage("diffIgnoreSpace") private var ignoreSpace = false
    @Binding var wholeFile: Bool
    let roomy: Bool
    let refresh: () -> Void

    var body: some View {
        Picker("显示方式", selection: $sides) {
            Text("左右对照").tag(true)
            Text("上下显示").tag(false)
        }.labelsHidden().pickerStyle(.segmented).fixedSize().controlSize(.small)
            .disabled(!roomy).help(roomy ? "左边是之前，右边是现在" : "窗口太窄，放不下两列")
        Menu {
            Toggle("显示整个文件", isOn: $wholeFile)
            Toggle("忽略只改了空格的行", isOn: $ignoreSpace)
            Divider()
            Button("刷新", action: refresh)
        } label: { Image(systemName: "ellipsis") }
            .menuStyle(.borderlessButton).tint(PelorusTheme.ink).menuIndicator(.hidden).fixedSize().accessibilityLabel(Text("更多"))
    }
}

/// A note that waits to be handed to an agent together with the others.
struct ReviewNote: Identifiable, Equatable {
    let id = UUID()
    let file: String
    let place: String
    let text: String
    /// Names the file and the line and quotes it, so the note stays clear when the file changes.
    let message: String
}

extension WorkbenchState {
    func add(_ draft: DiffDraft, of patch: GitPatch, in tree: String) -> Bool {
        guard let message = patch.annotation(row: draft.row.id, note: draft.text), let place = draft.row.address else { return false }
        reviewNotes[tree, default: []].append(ReviewNote(file: patch.path, place: place, text: draft.text.trimmingCharacters(in: .whitespacesAndNewlines), message: message))
        return true
    }
}

/// Collected notes and the one next step: hand them over.
struct ReviewNotesBar: View {
    let tree: WorktreeRecord
    let leaf: UUID
    @ObservedObject var workbench: WorkbenchState
    @EnvironmentObject var chat: ChatStore
    @State private var open = false

    private var notes: [ReviewNote] { workbench.reviewNotes[tree.id] ?? [] }
    private var message: String { notes.map(\.message).joined(separator: "\n") }

    var body: some View {
        if !notes.isEmpty {
            HStack(spacing: 12) {
                Button { open.toggle() } label: {
                    Label("\(notes.count) 条批注", systemImage: "text.bubble").contentShape(Rectangle())
                }.buttonStyle(.plain).popover(isPresented: $open, arrowEdge: .top) { list }
                Spacer()
                Menu {
                    let sessions = openSessions
                    if !sessions.isEmpty {
                        Section("放进正在进行的对话") {
                            ForEach(sessions) { session in
                                Button { hand { workbench.openAgent(session.provider, id: session.id, draft: $0) } } label: { Text(verbatim: session.provider.name + " · " + session.title) }
                            }
                        }
                    }
                    Section("新开对话") {
                        ForEach(AgentPreferences.offered, id: \.self) { agent in
                            Button { hand { workbench.openAgent(agent, inLeaf: leaf, draft: $0) } } label: { Text(verbatim: agent.name) }
                                .disabled(agent.executable == nil)
                        }
                    }
                    Divider()
                    if let id = chat.current?.id { Button("发送至当前聊天") { hand { chat.send($0, to: id) } } }
                    Button("复制批注") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(message, forType: .string)
                    }
                } label: {
                    Text("交给 AI 修改")
                }.menuStyle(.button).buttonStyle(.pelorusPrimary).controlSize(.small).fixedSize()
                    .help("批注会放进输入框，由你检查后发送")
            }
            .font(.callout).padding(.horizontal, 12).padding(.vertical, 8)
            .background(PelorusTheme.sidebar).overlay(alignment: .top) { PelorusTheme.border.frame(height: 1) }
        }
    }

    private var openSessions: [AgentSession] {
        AgentWorkspace.shared.openSessionIDs.filter(workbench.hasAgentTab)
            .compactMap { try? AgentWorkspace.shared.controller(id: $0, worktree: tree)?.session }
            .sorted { $0.title < $1.title }
    }

    private func hand(_ action: (String) -> Void) {
        action(message)
        workbench.reviewNotes[tree.id] = nil
    }

    private var list: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(notes) { note in
                    HStack(alignment: .top, spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: (note.file as NSString).lastPathComponent + " · " + note.place).font(.caption.monospaced()).foregroundStyle(PelorusTheme.subtle)
                            Text(verbatim: note.text).font(.callout).fixedSize(horizontal: false, vertical: true)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                        Button { workbench.reviewNotes[tree.id]?.removeAll { $0.id == note.id } } label: { Image(systemName: "xmark") }
                            .buttonStyle(.plain).foregroundStyle(PelorusTheme.subtle).accessibilityLabel(Text("删除批注"))
                    }
                }
            }.padding(14)
        }.frame(width: 320).frame(maxHeight: 320)
    }
}
