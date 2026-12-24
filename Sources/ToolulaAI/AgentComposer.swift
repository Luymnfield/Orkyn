import SwiftUI
import ToolulaCore
import UniformTypeIdentifiers

extension NativeAgent {
    /// DeepSeek Harness takes text only. It gets the path of the file.
    var seesPictures: Bool { self != .deepseek }
}

/// The message field of a coding conversation, with pictures and `@` file references.
struct AgentComposerField: View {
    @ObservedObject var model: AgentController
    let worktree: WorktreeRecord
    var focused: FocusState<Bool>.Binding
    @State private var query: String?
    @State private var hits: [ProjectFileSearch.Hit] = []
    @State private var index = 0
    @State private var files: WorktreeFiles?
    @State private var listed = Date.distantPast
    /// Where the list was closed with Esc. It stays closed for that reference.
    @State private var closed: Int?
    @State private var keys = ComposerKeys()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if query != nil, !hits.isEmpty { list }
            if !model.pictures.isEmpty {
                AgentPictureStrip(pictures: model.pictures) { picture in model.pictures.removeAll { $0 == picture } }
                if !model.session.provider.seesPictures {
                    Text("此智能体看不到图片，只会收到文件路径。").font(.caption).foregroundStyle(PelorusTheme.amber)
                }
            }
            TextField(model.session.busy ? "继续写，会在这一轮结束后发送…" : "描述你想完成的任务…", text: $model.draft, axis: .vertical)
                .lineLimit(2...8).textFieldStyle(.plain).font(.system(size: 15)).focused(focused)
                .disabled(!model.installed)
                .onSubmit { model.send() }
                .background {
                    Button("") { model.enqueue(now: true) }.keyboardShortcut(.return, modifiers: .command).opacity(0)
                        .disabled(!focused.wrappedValue || !model.canSteer).accessibilityHidden(true)
                    ComposerKeyView(keys: keys)
                }
        }
        .onAppear { keys.press = press }
        .onChange(of: model.draft) { _, _ in follow() }
        .onChange(of: focused.wrappedValue) { _, now in if now { follow() } else { query = nil } }
        .task(id: query) { await search() }
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 1) {
            ForEach(Array(hits.enumerated()), id: \.element.id) { i, hit in
                let parent = (hit.path as NSString).deletingLastPathComponent
                Button { index = i; _ = choose() } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "doc.text").foregroundStyle(PelorusTheme.accentText)
                        Text(verbatim: (hit.path as NSString).lastPathComponent)
                        Text(verbatim: parent).font(.caption).foregroundStyle(PelorusTheme.subtle).truncationMode(.middle)
                        Spacer(minLength: 0)
                        if i == index { Image(systemName: "return").font(.caption).foregroundStyle(PelorusTheme.accentText) }
                    }
                    .lineLimit(1).padding(.horizontal, 10).padding(.vertical, 5)
                    .background(i == index ? PelorusTheme.navSelected : .clear, in: RoundedRectangle(cornerRadius: 7))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityAddTraits(i == index ? .isSelected : [])
            }
            Text("↑↓ 选择    ↩ 引用    esc 关闭").font(.caption).foregroundStyle(PelorusTheme.subtle)
                .padding(.horizontal, 10).padding(.top, 5)
        }
        .font(.callout).padding(6)
        .background(PelorusTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .contain).accessibilityLabel(Text("引用文件"))
    }

    private func token() -> (range: NSRange, query: String)? {
        guard focused.wrappedValue, let editor = keys.editor, !editor.hasMarkedText(), editor.string == model.draft,
              editor.selectedRange().length == 0 else { return nil }
        return AgentMention.token(in: model.draft, caret: editor.selectedRange().location)
    }

    private func follow() {
        keys.leaveFilesToTheConversation()
        let token = token()
        if token?.range.location != closed { closed = nil }
        query = closed == nil ? token?.query : nil
        if query == nil { hits = [] }
    }

    private func search() async {
        guard let query else { return }
        if files == nil || Date().timeIntervalSince(listed) > 10 {
            let root = URL(fileURLWithPath: worktree.path)
            guard let latest = try? await WorktreeFiles(root: root) else { return }
            files = latest
            listed = Date()
        }
        guard let files, !Task.isCancelled, let found = try? await ProjectFileSearch(mode: .name, query: query).run(in: files, limit: 7),
              !Task.isCancelled else { return }
        hits = found.hits
        index = 0
    }

    private func choose() -> Bool {
        guard hits.indices.contains(index), let editor = keys.editor, let token = token() else { return false }
        let hit = hits[index]
        query = nil
        hits = []
        // Through the field itself, so that the caret stays behind it and undo works.
        editor.insertText(AgentMention.reference(hit.path) + (hit.line.map { ":\($0)" } ?? "") + " ", replacementRange: token.range)
        return true
    }

    /// True when the key was used here.
    private func press(_ event: NSEvent) -> Bool {
        guard focused.wrappedValue, let editor = keys.editor, !editor.hasMarkedText() else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if modifiers == .command, event.charactersIgnoringModifiers == "v" { return model.paste(.general, root: worktree.path) }
        guard modifiers.isEmpty, query != nil, !hits.isEmpty else { return false }
        switch event.keyCode {
        case 125: index = (index + 1) % hits.count
        case 126: index = (index + hits.count - 1) % hits.count
        case 36, 48, 76: return choose()
        case 53:
            closed = token()?.range.location
            query = nil
            hits = []
        default: return false
        }
        return true
    }
}

/// Sees keys before the field does. Input methods come first: nothing is taken while they compose.
@MainActor
final class ComposerKeys {
    fileprivate(set) weak var view: NSView?
    var press: (NSEvent) -> Bool = { _ in false }
    var editor: NSTextView? { view?.window?.firstResponder as? NSTextView }

    /// The field would insert the path of a dropped file as text.
    func leaveFilesToTheConversation() {
        guard let editor, editor.registeredDraggedTypes != [.string] else { return }
        editor.unregisterDraggedTypes()
        editor.registerForDraggedTypes([.string])
    }
}

private struct ComposerKeyView: NSViewRepresentable {
    let keys: ComposerKeys

    final class View: NSView {
        var keys: ComposerKeys?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = window == nil ? nil : NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, event.window === self.window, self.keys?.press(event) == true else { return event }
                return nil
            }
        }
    }

    func makeNSView(context: Context) -> View {
        let view = View()
        view.keys = keys
        keys.view = view
        return view
    }

    func updateNSView(_ view: View, context: Context) {}
}

/// Small previews. A click opens the picture.
struct AgentPictureStrip: View {
    let pictures: [AgentAttachments.Picture]
    var size: CGFloat = 56
    var remove: ((AgentAttachments.Picture) -> Void)?

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: size, maximum: size), spacing: 8)], alignment: .leading, spacing: 8) {
            ForEach(pictures) { picture in
                Button { NSWorkspace.shared.open(URL(fileURLWithPath: picture.path)) } label: { Preview(path: picture.path, size: size) }
                    .buttonStyle(.plain).help(Text(verbatim: picture.name)).accessibilityLabel(Text(verbatim: picture.name))
                    .overlay(alignment: .topTrailing) {
                        if let remove {
                            Button { remove(picture) } label: {
                                Image(systemName: "xmark.circle.fill").symbolRenderingMode(.palette).foregroundStyle(.white, .black.opacity(0.65))
                            }.buttonStyle(.plain).padding(3).accessibilityLabel(Text("移除图片"))
                        }
                    }
            }
        }
    }

    private struct Preview: View {
        let path: String
        let size: CGFloat
        @State private var image: CGImage?

        var body: some View {
            ZStack {
                PelorusTheme.surfaceMuted
                if let image { Image(decorative: image, scale: 2).resizable().scaledToFill() }
                else { Image(systemName: "photo").foregroundStyle(PelorusTheme.subtle) }
            }
            .frame(width: size, height: size).clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(PelorusTheme.border))
            .task(id: path) {
                let path = path, side = size * 3
                image = await Task.detached {
                    CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil).flatMap {
                        CGImageSourceCreateThumbnailAtIndex($0, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: side] as CFDictionary)
                    }
                }.value
            }
        }
    }
}

extension AgentController {
    /// Everything that will be sent.
    var message: String { AgentAttachments.join(draft.trimmingCharacters(in: .whitespacesAndNewlines), pictures) }

    /// Puts an earlier or prepared message into the field. What is already there stays.
    func load(_ text: String) {
        let (words, found) = AgentAttachments.split(text)
        if !words.isEmpty { draft = draft.isEmpty ? words : draft + "\n" + words }
        pictures += found.filter { !pictures.contains($0) }
    }

    /// Pictures are attached. Other files and folders become references.
    func add(_ files: [URL], root: String) {
        attach { folder in
            var pictures: [AgentAttachments.Picture] = [], references: [String] = []
            for file in files where file.isFileURL {
                let type = (try? file.resourceValues(forKeys: [.contentTypeKey]))?.contentType
                if type?.conforms(to: .image) == true, type?.conforms(to: .svg) != true,
                   let picture = try AgentAttachments.store(contentsOf: file, in: folder) { pictures.append(picture) }
                else { references.append(AgentMention.reference(file.path, root: root)) }
            }
            return (pictures, references)
        }
    }

    func add(_ picture: Data, name: String) {
        attach { folder in (try AgentAttachments.store(picture, name: name, in: folder).map { [$0] } ?? [], []) }
    }

    /// False when the field should paste as usual.
    func paste(_ board: NSPasteboard, root: String) -> Bool {
        let files = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        if !files.isEmpty { add(files, root: root); return true }
        // Tables and formatted text offer a picture of themselves too. A browser adds the address of a picture.
        let text = board.string(forType: .string) ?? ""
        guard text.isEmpty || (text.hasPrefix("http") && !text.contains(where: \.isWhitespace) && board.string(forType: .URL) != nil),
              let data = board.data(forType: .png) ?? board.data(forType: .tiff) else { return false }
        add(data, name: String(localized: "粘贴的图片"))
        return true
    }

    func drop(_ providers: [NSItemProvider], root: String) {
        Task {
            var files: [URL] = []
            for provider in providers {
                if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                    let data = await provider.data(.fileURL)
                    if let file = data.flatMap({ URL(dataRepresentation: $0, relativeTo: nil) }) { files.append(file) }
                } else if let data = await provider.data(.image) {
                    add(data, name: provider.suggestedName ?? String(localized: "拖入的图片"))
                }
            }
            if !files.isEmpty { add(files, root: root) }
        }
    }

    func choose(root: String) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.directoryURL = URL(fileURLWithPath: root)
        if panel.runModal() == .OK { add(panel.urls, root: root) }
    }
}

private extension NSItemProvider {
    func data(_ type: UTType) async -> Data? {
        await withCheckedContinuation { done in
            _ = loadDataRepresentation(for: type) { data, _ in done.resume(returning: data) }
        }
    }
}
