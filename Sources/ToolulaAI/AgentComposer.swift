import SwiftUI
import ToolulaCore
import UniformTypeIdentifiers

extension NativeAgent {
    /// DeepSeek Harness takes text only. It gets the path of the file.
    var seesPictures: Bool { self != .deepseek }
}

/// The message field of a coding conversation, with pictures, `@` file references and `#` issues.
struct AgentComposerField: View {
    @ObservedObject var model: AgentController
    let worktree: WorktreeRecord
    var focused: FocusState<Bool>.Binding
    @State private var query: Query?
    @State private var choices: [Choice] = []
    @State private var index = 0
    @State private var files: WorktreeFiles?
    @State private var listed = Date.distantPast
    /// Where the list was closed with Esc. It stays closed for that reference.
    @State private var closed: Int?
    @ObservedObject var keys: ComposerKeys
    var hint: LocalizedStringKey = "描述你想完成的任务…"

    /// Why there is nothing to choose from.
    @State private var note: String?

    private struct Query: Equatable {
        enum Kind { case file, command, issue }
        let text: String, kind: Kind
        var command: Bool { kind == .command }
    }
    private enum Choice: Identifiable {
        case file(ProjectFileSearch.Hit), command(ClaudeControl.Command), issue(IssueMention), skill(Skill)
        var id: String {
            switch self {
            case .file(let hit): hit.id
            case .command(let command): "/" + command.name
            case .skill(let skill): "skill-" + skill.id.uuidString
            case .issue(let issue): issue.id
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if model.session.duty == nil, model.pictures.isEmpty, model.draft.hasPrefix("@") {
                TeamMention(draft: $model.draft)
            }
            if query != nil, !choices.isEmpty { list }
            else if query?.kind == .issue, let note {
                Text(verbatim: note).font(.callout).foregroundStyle(PelorusTheme.subtle).fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 10).padding(.vertical, 8).frame(maxWidth: .infinity, alignment: .leading)
                    .background(PelorusTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: 10))
            }
            if !model.pictures.isEmpty {
                AgentPictureStrip(pictures: model.pictures) { picture in model.pictures.removeAll { $0 == picture } }
                if !model.session.provider.seesPictures {
                    Text("此智能体看不到图片，只会收到文件路径。").font(.caption).foregroundStyle(PelorusTheme.amber)
                }
            }
            TextField(model.session.busy ? "继续写，会在这一轮结束后发送…" : hint, text: $model.draft, axis: .vertical)
                .lineLimit(2...8).textFieldStyle(.plain).font(.system(size: 15)).focused(focused)
                .disabled(!model.installed)
                .background { ComposerKeyView(keys: keys) }
        }
        .onAppear { keys.press = press }
        .onChange(of: model.draft) { _, _ in follow() }
        .onChange(of: focused.wrappedValue) { _, now in if now { follow() } else { query = nil } }
        .task(id: query) { await search() }
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 1) {
            ForEach(Array(choices.enumerated()), id: \.element.id) { i, choice in
                Button { index = i; _ = choose() } label: {
                    HStack(spacing: 8) {
                        switch choice {
                        case .file(let hit):
                            Image(systemName: "doc.text").foregroundStyle(PelorusTheme.accentText)
                            Text(verbatim: (hit.path as NSString).lastPathComponent)
                            Text(verbatim: (hit.path as NSString).deletingLastPathComponent).font(.caption).foregroundStyle(PelorusTheme.subtle).truncationMode(.middle)
                        case .command(let command):
                            Text(verbatim: "/" + command.name).fontWeight(.semibold).foregroundStyle(i == index ? PelorusTheme.accentText : PelorusTheme.ink)
                                .layoutPriority(1)
                            Text(verbatim: command.detail).foregroundStyle(PelorusTheme.subtle).help(Text(verbatim: command.detail))
                        case .skill(let skill): SkillRow(skill: skill, selected: i == index)
                        case .issue(let issue):
                            Text(verbatim: "#\(issue.number)").fontWeight(.semibold).monospacedDigit()
                                .foregroundStyle(i == index ? PelorusTheme.accentText : PelorusTheme.ink).layoutPriority(1)
                            Text(verbatim: issue.title).help(Text(verbatim: issue.title))
                            if let note = issue.note { Text(verbatim: note).font(.caption).foregroundStyle(PelorusTheme.subtle).layoutPriority(1) }
                            if several { Text(verbatim: issue.repository.name).font(.caption).foregroundStyle(PelorusTheme.subtle).truncationMode(.middle) }
                        }
                        Spacer(minLength: 0)
                        if i == index { Image(systemName: "return").font(.caption).foregroundStyle(PelorusTheme.accentText) }
                    }
                    .lineLimit(1).padding(.horizontal, 10).padding(.vertical, 5)
                    .background(i == index ? PelorusTheme.navSelected : .clear, in: RoundedRectangle(cornerRadius: 7))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityAddTraits(i == index ? .isSelected : [])
            }
            Text(query?.command == true ? "继续输入可以查找    ↑↓ 选择    ↩ 使用    esc 关闭" : "↑↓ 选择    ↩ 引用    esc 关闭")
                .font(.caption).foregroundStyle(PelorusTheme.subtle).padding(.horizontal, 10).padding(.top, 5)
        }
        .font(.callout).padding(6)
        .background(PelorusTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .contain).accessibilityLabel(query?.command == true ? Text("命令") : query?.kind == .issue ? Text("引用议题") : Text("引用文件"))
    }

    /// The same number can exist in a fork and where it came from.
    private var several: Bool {
        Set(choices.compactMap { if case .issue(let issue) = $0 { issue.repository.id } else { nil } }).count > 1
    }

    private func token() -> (range: NSRange, query: Query)? {
        guard focused.wrappedValue, let editor = keys.editor, !editor.hasMarkedText(), editor.string == model.draft,
              editor.selectedRange().length == 0 else { return nil }
        let caret = editor.selectedRange().location
        if model.session.duty == nil || model.session.provider == .claude, let name = AgentCommands.query(in: model.draft, caret: caret) {
            return (NSRange(location: 0, length: caret), Query(text: name, kind: .command))
        }
        if let issue = AgentMention.token(in: model.draft, caret: caret, mark: "#") { return (issue.range, Query(text: issue.query, kind: .issue)) }
        return AgentMention.token(in: model.draft, caret: caret).map { ($0.range, Query(text: $0.query, kind: .file)) }
    }

    private func follow() {
        keys.leaveFilesToTheConversation()
        let token = token()
        if token?.range.location != closed { closed = nil }
        let next = closed == nil ? token?.query : nil
        if next == nil || next?.kind != query?.kind { choices = []; note = nil }
        query = next
    }

    private func search() async {
        guard let query else { return }
        if query.command {
            show(model.session.provider == .claude ? ClaudeCommands.known : [], for: query)
            guard model.session.provider == .claude else { return }
            let all = await ClaudeCommands.shared.list(in: worktree.path)
            if !Task.isCancelled { show(all, for: query) }
            return
        }
        if query.kind == .issue { return await searchIssues(query.text) }
        if files == nil || Date().timeIntervalSince(listed) > 10 {
            let root = URL(fileURLWithPath: worktree.path)
            guard let latest = try? await WorktreeFiles(root: root) else { return }
            files = latest
            listed = Date()
        }
        guard let files, !Task.isCancelled, let found = try? await ProjectFileSearch(mode: .name, query: query.text).run(in: files, limit: 7),
              !Task.isCancelled else { return }
        choices = found.hits.map(Choice.file)
        index = 0
    }

    private func searchIssues(_ text: String) async {
        do {
            if choices.isEmpty { note = String(localized: "正在读取议题…") }
            let all = try await ProjectIssues.shared.list(in: worktree.path)
            guard !Task.isCancelled else { return }
            var found = IssueMention.search(text, in: all)
            choices = found.map(Choice.issue)
            index = 0
            note = all.isEmpty && text.isEmpty ? String(localized: "没有未关闭的议题。输入编号可以引用已关闭的议题或 PR。") : nil
            // Closed issues and pull requests are not in the list. Wait until the number is typed out.
            guard let number = Int(text), number > 0, !all.contains(where: { $0.number == number }) else { return }
            try await Task.sleep(for: .milliseconds(350))
            let more = await ProjectIssues.shared.find(number, in: worktree.path)
            guard !Task.isCancelled, !more.isEmpty else { return }
            found = Array((more + found).prefix(7))
            choices = found.map(Choice.issue)
            index = 0
        } catch {
            guard !Task.isCancelled else { return }
            choices = []
            note = error.localizedDescription
        }
    }

    private func show(_ commands: [ClaudeControl.Command], for query: Query) {
        // The user's own skills come first. A command of the same name could not be reached, so it is not offered.
        let skills = model.session.duty == nil ? SkillStore.shared.find(query.text) : []
        let names = Set(SkillStore.shared.skills.filter(\.enabled).map(\.name))
        let found = AgentCommands.search(query.text, in: commands.filter { model.session.duty != nil || !names.contains($0.name) })
        // Both stay in sight before anything is typed.
        let own = skills.prefix(found.isEmpty ? 7 : 4)
        choices = own.map(Choice.skill) + found.prefix(8 - own.count).map(Choice.command)
        index = 0
    }

    private func choose() -> Bool {
        guard choices.indices.contains(index), let editor = keys.editor, let token = token() else { return false }
        let choice = choices[index]
        query = nil
        choices = []
        let text: String
        switch choice {
        case .file(let hit): text = AgentMention.reference(hit.path) + (hit.line.map { ":\($0)" } ?? "")
        case .command(let command): text = "/" + command.name
        case .skill(let skill): text = "/" + skill.name
        case .issue(let issue): text = issue.reference
        }
        // Through the field itself, so that the caret stays behind it and undo works.
        editor.insertText(text + " ", replacementRange: token.range)
        return true
    }

    /// True when the key was used here.
    private func press(_ event: NSEvent) -> Bool {
        guard focused.wrappedValue, let editor = keys.editor, !keys.composing(event) else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if modifiers == .command, event.charactersIgnoringModifiers == "v" { return model.paste(.general, root: worktree.path) }
        if modifiers == .shift, event.keyCode == 48, model.session.provider == .claude, !model.session.busy {
            model.setPlanning(model.session.planning != true)
            return true
        }
        // A command that is typed out is sent, not chosen again.
        let chosen: String? = if query?.command == true, choices.indices.contains(index) {
            switch choices[index] {
            case .command(let command): command.name
            case .skill(let skill): skill.name
            default: nil
            }
        } else { nil }
        let typed = chosen != nil && chosen == query?.text
        if SendKey.isReturn(event), !modifiers.isEmpty || query == nil || choices.isEmpty || typed {
            guard let action = SendKey.current.action(modifiers) else { return false }
            return keys.take(event) {
                switch action {
                case .send: model.send()
                case .steer: if model.canSteer { model.enqueue(now: true) } else { model.send() }
                case .newline: editor.insertNewlineIgnoringFieldEditor(nil)
                }
            }
        }
        guard modifiers.isEmpty, let query, !choices.isEmpty || (event.keyCode == 53 && query.kind == .issue && note != nil) else { return false }
        switch event.keyCode {
        case 125: index = (index + 1) % choices.count
        case 126: index = (index + choices.count - 1) % choices.count
        case 48: return choose()
        case 36, 76: return keys.take(event) { _ = choose() }
        case 53:
            closed = token()?.range.location
            self.query = nil
            choices = []
        default: return false
        }
        return true
    }
}

/// Sees keys before the field does. Input methods come first: nothing is taken while they compose.
@MainActor
final class ComposerKeys: ObservableObject {
    private(set) weak var view: NSView?
    var press: (NSEvent) -> Bool = { _ in false }
    var editor: NSTextView? { view?.window?.firstResponder as? NSTextView }

    func attach(_ view: NSView) { self.view = view }

    /// True while a word is being composed. Return then confirms it and does nothing else.
    func composing(_ event: NSEvent) -> Bool {
        guard let editor, editor.hasMarkedText() else { return false }
        if SendKey.isReturn(event) { editor.whenReturnIsFree { editor.unmarkText() } }
        return true
    }

    /// Runs the action for Return, but only once the input method has left the key alone: it may be choosing or confirming a word,
    /// and not every input method says so with marked text. No input method uses ⌘, so those keys act at once.
    func take(_ event: NSEvent, _ action: @escaping () -> Void) -> Bool {
        guard let editor else { return false }
        if event.modifierFlags.contains(.command) { action(); return true }
        editor.whenReturnIsFree(action)
        return false
    }

    /// Puts a slash in front, with the caret behind it. What is already written becomes its argument.
    func beginCommand() {
        guard let editor, !editor.hasMarkedText(), !editor.string.hasPrefix("/") else { return }
        editor.insertText(editor.string.isEmpty ? "/" : "/ ", replacementRange: NSRange(location: 0, length: 0))
        editor.setSelectedRange(NSRange(location: 1, length: 0))
    }

    /// The field would insert the path of a dropped file as text.
    func leaveFilesToTheConversation() {
        guard let editor, editor.registeredDraggedTypes != [.string] else { return }
        editor.unregisterDraggedTypes()
        editor.registerForDraggedTypes([.string])
    }
}

extension NSTextView {
    @MainActor private static var waiting: (editor: ObjectIdentifier, action: () -> Void)?
    /// The text system sends a command for Return only when the input method did not use the key.
    @MainActor private static let listens: Void = {
        guard let old = class_getInstanceMethod(NSTextView.self, #selector(NSTextView.doCommand(by:))),
              let new = class_getInstanceMethod(NSTextView.self, #selector(NSTextView.composerCommand(by:))) else { return }
        method_exchangeImplementations(old, new)
    }()

    @MainActor fileprivate func whenReturnIsFree(_ action: @escaping () -> Void) {
        _ = Self.listens
        Self.waiting = (ObjectIdentifier(self), action)
    }
    @MainActor fileprivate static func forgetReturn() { waiting = nil }

    @objc private func composerCommand(by selector: Selector) {
        let names = [#selector(insertNewline(_:)), #selector(insertLineBreak(_:)), #selector(insertNewlineIgnoringFieldEditor(_:))]
        if let waiting = Self.waiting, waiting.editor == ObjectIdentifier(self), names.contains(selector) {
            Self.waiting = nil
            return waiting.action()
        }
        composerCommand(by: selector) // The original: the two are exchanged.
    }
}

struct ComposerKeyView: NSViewRepresentable {
    let keys: ComposerKeys

    final class View: NSView {
        var keys: ComposerKeys?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = window == nil ? nil : NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                NSTextView.forgetReturn()
                guard let self, event.window === self.window, self.keys?.press(event) == true else { return event }
                return nil
            }
        }
    }

    func makeNSView(context: Context) -> View {
        let view = View()
        view.keys = keys
        keys.attach(view)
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

extension NSItemProvider {
    func data(_ type: UTType) async -> Data? {
        await withCheckedContinuation { done in
            _ = loadDataRepresentation(for: type) { data, _ in done.resume(returning: data) }
        }
    }
}
