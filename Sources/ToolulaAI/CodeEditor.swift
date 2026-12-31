import AppKit
import SwiftUI
import ToolulaCore

/// TextKit reports UTF-16 offsets. Include the blank line after a trailing newline.
struct EditorLines {
    private(set) var starts = [0]

    init(_ text: String) {
        var offset = 0
        for c in text.utf16 {
            offset += 1
            if c == 10 { starts.append(offset) }
        }
    }

    func index(_ offset: Int) -> Int {
        var lo = 0, hi = starts.count
        while hi - lo > 1 {
            let mid = (lo + hi) / 2
            if starts[mid] <= offset { lo = mid } else { hi = mid }
        }
        return lo
    }

    func address(_ range: NSRange) -> String {
        let start = index(range.location) + 1
        let end = index(max(range.location, NSMaxRange(range) - 1)) + 1
        return start == end ? "L\(start)" : "L\(start)–L\(end)"
    }
}

private final class CodeTextView: NSTextView {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self, event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           let editor = delegate as? CodeEditor {
            switch event.charactersIgnoringModifiers {
            case "/" where editor.lineComment != nil: editor.toggleComment(); return true
            case "s": editor.save(); return true
            case "f": editor.find(replace: false); return true
            default: break
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        guard event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command, event.clickCount == 1, let editor = delegate as? CodeEditor, CodeEditor.finds(editor.language) else {
            return super.mouseDown(with: event)
        }
        editor.openDefinition(at: characterIndexForInsertion(at: convert(event.locationInWindow, from: nil)))
    }

    override func keyDown(with event: NSEvent) {
        if event.specialKey == .f12, let editor = delegate as? CodeEditor, CodeEditor.finds(editor.language) { return editor.openDefinition() }
        super.keyDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event)
        guard let menu, let editor = delegate as? CodeEditor else { return menu }
        if editor.lineComment != nil {
            menu.insertItem(MenuItem(String(localized: "切换行注释")) { [weak editor] in editor?.toggleComment() }, at: 0)
        }
        guard CodeEditor.finds(editor.language) else { return menu }
        let place = characterIndexForInsertion(at: convert(event.locationInWindow, from: nil))
        menu.insertItem(MenuItem(String(localized: "跳转到定义")) { [weak editor] in editor?.openDefinition(at: place) }, at: 0)
        menu.insertItem(.separator(), at: 1)
        return menu
    }

    override func insertNewline(_ sender: Any?) {
        guard isEditable, !hasMarkedText() else { super.insertNewline(sender); return }
        let source = string as NSString
        let location = selectedRange().location
        let start = source.lineRange(for: NSRange(location: location, length: 0)).location
        let prefix = source.substring(with: NSRange(location: start, length: location - start))
        insertText("\n" + prefix.prefix { $0 == " " || $0 == "\t" }, replacementRange: selectedRange())
    }
}

/// A menu entry that calls a closure.
private final class MenuItem: NSMenuItem {
    private let work: () -> Void
    init(_ title: String, _ work: @escaping () -> Void) {
        self.work = work
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }
    required init(coder: NSCoder) { fatalError() }
    @objc private func run() { work() }
}

private final class LineRuler: NSRulerView {
    weak var editor: CodeEditor?

    override func drawHashMarksAndLabels(in rect: NSRect) {
        guard let editor, let layout = editor.view.layoutManager, let box = editor.view.textContainer else { return }
        let view = editor.view
        let inset = view.textContainerOrigin
        let visible = view.visibleRect.offsetBy(dx: -inset.x, dy: -inset.y)
        let glyphs = layout.glyphRange(forBoundingRect: visible, in: box)
        let chars = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        let lines = editor.lines
        let current = lines.index(view.selectedRange().location)
        let font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        for i in lines.index(chars.location)...lines.index(NSMaxRange(chars)) {
            let offset = lines.starts[i]
            guard offset <= (layout.textStorage?.length ?? 0) else { break }
            let fragment: NSRect
            if offset == layout.textStorage?.length { fragment = layout.extraLineFragmentRect }
            else {
                let glyph = layout.glyphIndexForCharacter(at: offset)
                fragment = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            }
            let y = convert(NSPoint(x: 0, y: fragment.midY + inset.y), from: view).y
            let label = String(i + 1) as NSString
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font, .foregroundColor: current == i ? NSColor(PelorusTheme.accentText) : NSColor.secondaryLabelColor
            ]
            let size = label.size(withAttributes: attrs)
            label.draw(at: NSPoint(x: ruleThickness - size.width - 10, y: floor(y - size.height / 2)), withAttributes: attrs)
        }
    }
}

@MainActor
final class CodeEditor: NSObject, ObservableObject, NSTextViewDelegate {
    let tab: UUID
    let tree: String
    let root: URL
    let path: String
    let scroll = NSScrollView()
    let view: NSTextView = CodeTextView(usingTextLayoutManager: false)
    let history = UndoManager()
    private(set) var lines = EditorLines("")
    private var coloring: Task<Void, Never>?
    private var readID = UUID()
    private var navigation: UUID?
    private var didNavigate = false
    @Published private(set) var file: WorktreeEdit?
    @Published private(set) var dirty = false
    @Published private(set) var issue: String?
    @Published private(set) var selection = NSRange(location: 0, length: 0)
    var language: String { (path as NSString).pathExtension.lowercased() }

    init(tab: UUID, tree: String, root: URL, path: String) {
        self.tab = tab
        self.tree = tree
        self.root = root
        self.path = path
        super.init()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        view.isRichText = false
        view.isEditable = false
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isContinuousSpellCheckingEnabled = false
        view.isAutomaticLinkDetectionEnabled = false
        view.smartInsertDeleteEnabled = false
        view.allowsUndo = true
        view.usesFindBar = true
        view.isIncrementalSearchingEnabled = true
        view.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 3
        view.defaultParagraphStyle = paragraph
        view.textColor = NSColor(PelorusTheme.ink)
        view.insertionPointColor = NSColor(PelorusTheme.accent)
        view.drawsBackground = false
        view.textContainerInset = NSSize(width: 8, height: 12)
        view.isHorizontallyResizable = false
        view.isVerticallyResizable = true
        view.autoresizingMask = .width
        view.minSize = .zero
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        view.textContainer?.widthTracksTextView = true
        scroll.documentView = view
        let ruler = LineRuler(scrollView: scroll, orientation: .verticalRuler)
        ruler.clientView = view
        ruler.editor = self
        ruler.ruleThickness = 52
        scroll.verticalRulerView = ruler
        scroll.hasVerticalRuler = true
        scroll.rulersVisible = true
        view.delegate = self
    }

    var lineComment: String? {
        switch language {
        case "py", "pyi", "rb", "sh", "zsh", "bash", "yaml", "yml", "toml", "pl", "r": return "#"
        case "lua", "sql", "hs": return "--"
        case "swift", "m", "mm", "c", "cc", "cpp", "h", "hpp", "cs", "ts", "tsx", "js", "mjs", "cjs",
             "jsx", "java", "kt", "kts", "dart", "go", "rs", "scala", "php", "jsonc": return "//"
        default: return nil
        }
    }

    /// Replace the selected lines in one edit so Undo restores indentation and line endings together.
    func toggleComment() {
        guard view.isEditable, !view.hasMarkedText(), let marker = lineComment else { return }
        let source = view.string as NSString
        let selection = view.selectedRange()
        let range = source.lineRange(for: selection)
        let block = source.substring(with: range)
        let lines = block.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        let content = lines.map { $0.drop(while: { $0 == " " || $0 == "\t" }) }.filter { !$0.isEmpty }
        guard !content.isEmpty else { return }
        let remove = content.allSatisfy { $0.hasPrefix(marker) }
        var result = ""
        var start = block.startIndex
        for line in lines {
            result += block[start..<line.startIndex]
            let text = line.drop(while: { $0 == " " || $0 == "\t" })
            result += line[..<text.startIndex]
            if !text.isEmpty {
                if remove {
                    let rest = text.dropFirst(marker.count)
                    result += rest.first == " " ? rest.dropFirst() : rest
                } else { result += marker + " " + text }
            }
            start = line.endIndex
        }
        view.insertText(result, replacementRange: range)
        if selection.length == 0 {
            let at = max(range.location, selection.location + result.utf16.count - range.length)
            view.setSelectedRange(NSRange(location: at, length: 0))
        } else {
            view.setSelectedRange(NSRange(location: range.location, length: result.utf16.count))
        }
    }

    func undoManager(for view: NSTextView) -> UndoManager? { history }

    func textViewDidChangeSelection(_ notification: Notification) {
        let range = view.selectedRange()
        if selection != range { selection = range }
        scroll.verticalRulerView?.needsDisplay = true
    }

    func textDidChange(_ notification: Notification) {
        guard let file else { return }
        setDirty(!view.string.utf8.elementsEqual(file.text.utf8))
        refreshStyle()
    }

    private func setDirty(_ changed: Bool) {
        guard dirty != changed else { return }
        dirty = changed
        EditorRegistry.shared.mark(tab, dirty: changed)
    }

    static let palette: [SyntaxHighlighter.Token: NSColor] = [
        .keyword: NSColor(PelorusTheme.adaptive(0x894174, 0xDFA3D4)),
        .type: NSColor(PelorusTheme.accentText),
        .number: NSColor(PelorusTheme.adaptive(0x315EA2, 0x91BBF4)),
        .string: NSColor(PelorusTheme.adaptive(0x905026, 0xE6B689)),
        .key: NSColor(PelorusTheme.adaptive(0x6251A3, 0xB9AFE8)),
        .comment: NSColor(PelorusTheme.subtle)
    ]

    private func refreshStyle() {
        let code = view.string
        lines = EditorLines(code)
        scroll.verticalRulerView?.needsDisplay = true
        coloring?.cancel()
        let lang = language
        guard let layout = view.layoutManager else { return }
        let all = NSRange(location: 0, length: code.utf16.count)
        layout.removeTemporaryAttribute(.foregroundColor, forCharacterRange: all)
        guard code.utf8.count <= 256 * 1024, !SyntaxHighlighter.family(lang).isEmpty else { return }
        coloring = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled else { return }
            let spans = await Task.detached(priority: .userInitiated) {
                SyntaxHighlighter.tokens(code, lang: lang).map { (NSRange($0.0, in: code), $0.1) }
            }.value
            guard !Task.isCancelled, let self, !self.view.hasMarkedText(),
                  self.view.string.utf8.elementsEqual(code.utf8) else { return }
            for (range, token) in spans {
                layout.addTemporaryAttribute(.foregroundColor, value: Self.palette[token] ?? NSColor.labelColor, forCharacterRange: range)
            }
        }
    }

    func read(discard: Bool = false) async {
        let request = UUID()
        readID = request
        let before = view.string
        do {
            let snapshot = try await Task.detached(priority: .userInitiated) { [root, path] in
                try WorktreeEdit(root: root, path: path)
            }.value
            guard request == readID, !Task.isCancelled else { return }
            if view.hasMarkedText() || (dirty && (!discard || !before.utf8.elementsEqual(view.string.utf8))) {
                if file?.matches(snapshot) != true { issue = Self.conflict }
                return
            }
            issue = nil
            if !dirty && file?.matches(snapshot) == true { return }
            let position = view.selectedRange().location
            file = snapshot
            view.isEditable = snapshot.editable
            view.string = snapshot.text
            history.removeAllActions()
            setDirty(false)
            view.setSelectedRange(NSRange(location: min(position, snapshot.text.utf16.count), length: 0))
            refreshStyle()
        } catch {
            if request == readID && !Task.isCancelled { issue = Self.message(error) }
        }
    }

    func navigate(line: Int?, token: UUID?) {
        guard file != nil, !didNavigate || (token != nil && navigation != token) else { return }
        navigation = token
        didNavigate = true
        guard let line else { return }
        let i = min(max(1, line), lines.starts.count) - 1
        let range = NSRange(location: lines.starts[i], length: 0)
        view.setSelectedRange(range)
        view.scrollRangeToVisible(range)
        view.showFindIndicator(for: (view.string as NSString).lineRange(for: range))
    }

    @discardableResult
    func save() -> Bool {
        view.unmarkText()
        guard dirty, let file else { return true }
        readID = UUID()
        do {
            let saved = try file.saving(view.string)
            self.file = saved
            if !saved.text.utf8.elementsEqual(view.string.utf8) {
                let position = view.selectedRange().location
                view.string = saved.text
                view.setSelectedRange(NSRange(location: min(position, saved.text.utf16.count), length: 0))
                history.removeAllActions()
                refreshStyle()
            }
            setDirty(false)
            issue = nil
            return true
        } catch {
            issue = Self.message(error)
            return false
        }
    }

    var snippet: String? {
        guard selection.length > 0, selection.length <= 16_384, NSMaxRange(selection) <= view.string.utf16.count else { return nil }
        let source = (view.string as NSString).substring(with: selection)
        return "\(path)#\(lines.address(selection))\n" + source + "\n\n"
    }

    func find(replace: Bool) {
        view.window?.makeFirstResponder(view)
        let item = NSMenuItem()
        item.tag = (replace ? NSTextFinder.Action.showReplaceInterface : .showFindInterface).rawValue
        view.performFindPanelAction(item)
    }

    // MARK: Definitions

    private var looking: Task<Void, Never>?
    static func finds(_ language: String) -> Bool { !SyntaxHighlighter.family(language).isEmpty && !["json", "jsonc", "json5"].contains(language) || ["mm", "m", "kt", "rb", "php", "dart", "lua", "cc"].contains(language) }

    /// Goes to the declaration of the name at this place, or asks when there are several.
    func openDefinition(at place: Int? = nil) {
        let place = place ?? view.selectedRange().location, text = view.string
        guard file != nil, let name = CodeDefinitions.name(in: text, at: place) else { return NSSound.beep() }
        let line = lines.index(place) + 1
        looking?.cancel()
        looking = Task { [weak self, root, path] in
            let search = Task.detached(priority: .userInitiated) {
                try CodeDefinitions.find(name, from: path, line: line, text: text, in: try await WorktreeFiles(root: root))
            }
            let found = await withTaskCancellationHandler { try? await search.value } onCancel: { search.cancel() }
            guard !Task.isCancelled, let self else { return }
            let others = (found ?? []).filter { $0.path != path || $0.line != line }
            if others.count == 1 { return self.show(others[0]) }
            let menu = NSMenu()
            for item in others {
                let place = "\(item.path):\(item.line)"
                let entry = MenuItem({ if #available(macOS 14.4, *) { return item.text } else { return "\(item.text)  \(place)" } }()) { [weak self] in self?.show(item) }
                if #available(macOS 14.4, *) { entry.subtitle = place }
                menu.addItem(entry)
            }
            if others.isEmpty {
                menu.autoenablesItems = false
                let none = NSMenuItem(title: String(localized: "没有找到 \(name) 的其他定义"), action: nil, keyEquivalent: "")
                none.isEnabled = false
                menu.addItem(none)
            }
            guard self.view.window != nil, place <= self.view.string.utf16.count else { return }
            let box = self.view.firstRect(forCharacterRange: NSRange(location: place, length: 0), actualRange: nil)
            menu.popUp(positioning: nil, at: NSPoint(x: box.minX, y: box.minY - 4), in: nil)
        }
    }

    private func show(_ item: CodeDefinitions.Place) {
        WorkbenchState.shared.openFileTab(path: item.path, line: item.line)
    }

    private static let conflict = String(localized: "磁盘文件已变化。已保留草稿，请先复制改动或重新载入。")

    private static func message(_ error: Error) -> String {
        switch error {
        case WorktreeEdit.Failure.changed: return conflict
        case WorktreeEdit.Failure.unsupported: return String(localized: "无法安全替换文件，请检查权限和硬链接。")
        case WorktreeEdit.Failure.invalidText, WorktreeFiles.ReadError.notText: return String(localized: "仅支持预览 UTF-8 文本文件")
        case WorktreeFiles.ReadError.tooLarge: return String(localized: "编辑上限为 1 MB，预览上限为 8 MB。")
        default: return error.localizedDescription
        }
    }
}

/// Retain the native editor, its undo stack and selection across pane and project switches.
@MainActor
final class EditorRegistry: ObservableObject {
    static let shared = EditorRegistry()
    @Published private(set) var dirty = Set<UUID>()
    private var sessions: [UUID: CodeEditor] = [:]

    func editor(tab: UUID, tree: String, root: URL, path: String) -> CodeEditor {
        if let existing = sessions[tab] { return existing }
        let editor = CodeEditor(tab: tab, tree: tree, root: root, path: path)
        sessions[tab] = editor
        return editor
    }

    fileprivate func mark(_ tab: UUID, dirty changed: Bool) {
        guard sessions[tab] != nil else { return }
        if changed { dirty.insert(tab) } else { dirty.remove(tab) }
    }

    func hasDraft(in tree: String) -> Bool { dirty.contains { sessions[$0]?.tree == tree } }

    /// A file, or anything inside a folder.
    func hasDraft(in tree: String, at path: String) -> Bool {
        dirty.contains { sessions[$0].map { $0.tree == tree && ($0.path == path || $0.path.hasPrefix(path + "/")) } ?? false }
    }

    func closeTree(_ tree: String) -> Bool {
        guard !hasDraft(in: tree) else { return false }
        return close(sessions.values.filter { $0.tree == tree }.map(\.tab))
    }

    func close(_ ids: [UUID]? = nil) -> Bool {
        let closing = (ids ?? Array(sessions.keys)).compactMap { sessions[$0] }
        for item in closing where item.dirty {
            let alert = NSAlert()
            alert.messageText = String(localized: "关闭前保存改动？")
            alert.informativeText = item.path
            alert.addButton(withTitle: String(localized: "保存"))
            alert.addButton(withTitle: String(localized: "取消"))
            alert.addButton(withTitle: String(localized: "不保存"))
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                if !item.save() {
                    let failure = NSAlert()
                    failure.messageText = item.issue ?? item.path
                    failure.runModal()
                    return false
                }
            case .alertThirdButtonReturn: break
            default: return false
            }
        }
        for item in closing {
            dirty.remove(item.tab)
            sessions.removeValue(forKey: item.tab)
        }
        return true
    }
}
