import SwiftUI
import ToolulaCore

private struct EditorSurface: NSViewRepresentable {
    let editor: CodeEditor
    func makeNSView(context: Context) -> NSScrollView { editor.scroll }
    func updateNSView(_ scroll: NSScrollView, context: Context) {}
}

struct FileViewerView: View {
    let focusLine: Int?
    let leaf: UUID
    @ObservedObject var workbench: WorkbenchState
    @ObservedObject var editor: CodeEditor
    @State private var confirmReload = false
    @State private var rendered = false
    private var markdown: Bool { ["md", "markdown", "mdown"].contains(editor.language) }
    private var data: Bool { DataPreview.handles(editor.language) }

    private var navigation: UUID? {
        workbench.fileNavigation?.tab == editor.tab ? workbench.fileNavigation?.token : nil
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "doc.text").foregroundStyle(PelorusTheme.accentText)
                Text(verbatim: editor.path).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
                    .help(Text(verbatim: editor.path))
                Spacer(minLength: 0)
                if editor.file != nil, markdown || data {
                    Picker("显示方式", selection: $rendered) {
                        Text("源码").tag(false)
                        Text("预览").tag(true)
                    }.labelsHidden().pickerStyle(.segmented).fixedSize()
                }
                if editor.file != nil, !rendered {
                    Button { editor.find(replace: false) } label: { Image(systemName: "magnifyingglass") }
                        .help("查找 (⌘F)").accessibilityLabel(Text("查找"))
                    if editor.file?.editable == true {
                        Button { editor.find(replace: true) } label: { Image(systemName: "arrow.triangle.2.circlepath.doc.on.clipboard") }
                            .help("查找与替换").accessibilityLabel(Text("查找与替换"))
                    }
                }
                Button {
                    if editor.dirty { confirmReload = true }
                    else { Task { await editor.read() } }
                } label: { Image(systemName: "arrow.clockwise") }
                    .help("刷新文件").accessibilityLabel(Text("刷新文件"))
                Button { editor.save() } label: {
                    Label("保存", systemImage: "square.and.arrow.down")
                }.buttonStyle(.studioSoft).controlSize(.small).disabled(!editor.dirty).help("保存 (⌘S)")
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 12).frame(height: 38)
            .background(PelorusTheme.sidebar)
            PelorusTheme.border.frame(height: 1)
            if let issue = editor.issue {
                HStack {
                    Label { Text(verbatim: issue) } icon: { Image(systemName: "exclamationmark.triangle") }
                    Spacer()
                    if editor.dirty {
                        Button("复制草稿") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(editor.view.string, forType: .string)
                        }
                    }
                }.font(.callout).foregroundStyle(PelorusTheme.amber).padding(12)
            }
            if let file = editor.file {
                if rendered {
                    if data { DataPreview(text: editor.view.string, language: editor.language) } else { MarkdownPreview(text: editor.view.string) }
                } else {
                    EditorSurface(editor: editor).frame(maxWidth: .infinity, maxHeight: .infinity).clipped()
                }
                PelorusTheme.border.frame(height: 1)
                HStack(spacing: 12) {
                    if !rendered, editor.selection.length > 0 {
                        Menu {
                            ForEach(AgentPreferences.offered, id: \.self) { agent in
                                Button(agent.name) {
                                    guard let snippet = editor.snippet else { return }
                                    workbench.openAgent(agent, inLeaf: leaf, draft: snippet)
                                }
                            }
                        } label: { Label("加入 Agent 草稿", systemImage: "text.quote") }
                            .menuStyle(.borderlessButton).tint(PelorusTheme.ink).fixedSize()
                            .disabled(editor.snippet == nil)
                            .help("在新的编程会话中引用选区，最多 16,384 个 UTF-16 单元。不会自动发送。")
                    }
                    if !rendered, editor.selection.length == 0, CodeEditor.finds(editor.language) {
                        Button { editor.openDefinition() } label: { Label("跳转到定义", systemImage: "arrow.turn.down.right") }
                            .buttonStyle(.borderless).help("按住 ⌘ 点名称，或把光标放在名称上按 F12")
                    }
                    if !file.editable {
                        Text("只读").help("超过 1 MB、混合换行或 Git 元数据仅供预览。")
                    } else if editor.dirty {
                        Label("未保存", systemImage: "circle.fill").foregroundStyle(PelorusTheme.amber)
                    }
                    if !rendered, editor.selection.length == 0, !editor.dirty {
                        LineAuthor(root: editor.root.path, path: editor.path, line: editor.lines.index(editor.selection.location) + 1,
                                   text: file.text, revision: workbench.gitRevision) { workbench.openAllChanges(.commit($0)) }
                    }
                    Spacer(minLength: 0)
                    Text(verbatim: editor.language.uppercased())
                    Text(verbatim: "UTF-8")
                    Text(verbatim: file.mixedEndings ? "MIXED" : file.lineEnding == "\r\n" ? "CRLF" : file.lineEnding == "\r" ? "CR" : "LF")
                    let position = editor.selection.location
                    let row = editor.lines.index(position)
                    Text(verbatim: editor.lines.address(editor.selection) + " · \(position - editor.lines.starts[row] + 1)")
                        .foregroundStyle(PelorusTheme.accentText)
                }
                .font(.caption.monospacedDigit()).foregroundStyle(PelorusTheme.subtle)
                .lineLimit(1).padding(.horizontal, 12).frame(height: 28).background(PelorusTheme.sidebar)
            } else if editor.issue == nil {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else { Spacer() }
        }
        .background(PelorusTheme.canvas)
        .alert("重新载入并丢弃未保存的改动？", isPresented: $confirmReload) {
            Button("取消", role: .cancel) {}
            Button("重新载入", role: .destructive) { Task { await editor.read(discard: true) } }
        }
        .task(id: navigation) {
            if focusLine != nil && navigation != nil { rendered = false } else if data, editor.file == nil { rendered = true }
            await editor.read()
            #if TOOLULA_SELFTEST
            if SelfTest.isActive && CommandLine.arguments.contains("--preview-test") && markdown { rendered = true }
            #endif
            if !Task.isCancelled { editor.navigate(line: focusLine, token: navigation) }
        }
        .onChange(of: workbench.gitRevision) { _, _ in
            if !editor.dirty { Task { await editor.read() } }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if editor.file != nil { Task { await editor.read() } }
        }
    }
}
