#if TOOLULA_SELFTEST
import SwiftUI
import ToolulaCore

/// Types, pastes and drops into the real message field. The user's clipboard is not touched.
@MainActor
enum ComposerSelfTest {
    static func run(out: URL, real: Bool) async {
        guard let (db, tree) = ConversationSelfTest.open() else { return }
        var log = ""
        func check(_ name: String, _ ok: Bool, _ detail: String = "") { log += "\(ok ? "ok  " : "FAIL") \(name) \(detail)\n" }
        defer { try? log.write(to: out.deletingPathExtension().appendingPathExtension("composer.txt"), atomically: true, encoding: .utf8) }
        let root = URL(fileURLWithPath: tree.path)
        for (name, text) in [("Sources/Import/PhotoImporter.swift", "// secret word: walrus\n"), ("Sources/Import/PhotoDecoder.swift", ""),
                             ("Sources/Library/PhotoStore.swift", ""), ("Tests/PhotoImporterTests.swift", ""), ("Notes on photos.md", ""), ("README.md", "")] {
            let file = root.appendingPathComponent(name)
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? text.write(to: file, atomically: true, encoding: .utf8)
        }
        let session = AgentSession(worktreeId: tree.id, provider: .claude)
        try? db.saveAgentSession(session)
        WorkbenchState.shared.openAgent(.claude, id: session.id)
        guard let model = try? AgentWorkspace.shared.controller(id: session.id, worktree: tree) else { return }
        if real { model.setModel("haiku") }
        try? await Task.sleep(for: .seconds(2))
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.identifier?.rawValue.contains("main") == true }) else { return check("window", false) }

        func key(_ text: String, _ code: UInt16 = 0) async {
            if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code) {
                NSApp.postEvent(event, atStart: false)
            }
            try? await Task.sleep(for: .milliseconds(60))
        }
        func type(_ text: String) async { for c in text { await key(String(c)) }; try? await Task.sleep(for: .milliseconds(400)) }
        let editor = window.firstResponder as? NSTextView
        check("field has the focus", editor != nil, "\(String(describing: window.firstResponder.map { Swift.type(of: $0) })) key=\(window.isKeyWindow)")

        await type("Fix @photoi")
        check("typed", model.draft == "Fix @photoi", model.draft)
        OrchestrationSelfTest.shoot(out, "mention")
        await key("\u{F701}", 125)
        await key("\u{F700}", 126)
        await key("\r", 36)
        try? await Task.sleep(for: .milliseconds(300))
        check("Return picks the file and does not send", model.draft == "Fix @Sources/Import/PhotoImporter.swift " && !model.session.busy, model.draft)
        check("caret is behind it", editor?.selectedRange().location == (model.draft as NSString).length)
        await type("and @notes")
        await key("\t", 48)
        try? await Task.sleep(for: .milliseconds(300))
        check("Tab picks, quotes around spaces", model.draft.hasSuffix("and @\"Notes on photos.md\" "), model.draft)
        await type("@read")
        await key("\u{1B}", 53)
        await type("m")
        await key("\u{F701}", 125)
        check("Esc closes for this reference", model.draft.hasSuffix("@readm"), model.draft)
        check("dropped files are left to the conversation", editor?.registeredDraggedTypes.contains(.fileURL) == false, "\(editor?.registeredDraggedTypes.count ?? -1) types")

        // A picture as another app would copy it, on a private pasteboard.
        func picture(_ color: NSColor, _ side: CGFloat) -> Data {
            let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in color.setFill(); rect.fill(); return true }
            return image.tiffRepresentation ?? Data()
        }
        let board = NSPasteboard(name: .init("orkyn-selftest"))
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setData(picture(.red, 300), forType: .tiff)
        check("paste a picture", model.paste(board, root: tree.path))
        board.clearContents()
        board.setString("plain", forType: .string)
        board.setData(picture(.red, 30), forType: .tiff)
        check("text with its own picture pastes as text", !model.paste(board, root: tree.path))
        let file = out.deletingLastPathComponent().appendingPathComponent("blue sky.tiff")
        try? picture(.blue, 4_000).write(to: file)
        model.drop([NSItemProvider(object: file as NSURL), NSItemProvider(object: root.appendingPathComponent("README.md") as NSURL)], root: tree.path)
        for _ in 0..<50 where model.pictures.count < 2 { try? await Task.sleep(for: .milliseconds(100)) }
        try? await Task.sleep(for: .milliseconds(700))
        check("two pictures", model.pictures.count == 2, "\(model.pictures.map(\.name))")
        check("dropped file becomes a reference", model.draft.hasSuffix("@README.md "), model.draft)
        OrchestrationSelfTest.shoot(out, "attached")

        if real {
            model.draft = "Which secret word is in @Sources/Import/PhotoImporter.swift, and which colours do the two pictures have, in order? One short line."
            model.send()
            try? await Task.sleep(for: .milliseconds(300))
            check("field is empty after sending", model.draft.isEmpty && model.pictures.isEmpty)
            let begin = Date()
            var added = false
            while Date().timeIntervalSince(begin) < 70, model.session.busy || !model.queue.isEmpty {
                try? await Task.sleep(for: .seconds(0.3))
                for request in (try? AgentRuntime(store: db).reviews()) ?? [] { try? AgentRuntime(store: db).decide(request.id, allow: true) }
                if !added, model.session.entries.contains(where: { $0.kind == .tool }) {
                    added = true
                    model.add(picture(.green, 200), name: "third.png")
                    model.draft = "Which colour has this third picture? One word."
                    model.enqueue(now: true) // the copy may still be running
                }
            }
            for entry in model.session.entries { log += "  [\(entry.kind)\(entry.isSteered ? " added" : "")] \(AgentAttachments.readable(entry.text).prefix(300))\n" }
        } else {
            // Shown as sent and as queued, without a model.
            let runtime = AgentRuntime(store: db)
            guard let sent = try? runtime.submit(model.session, prompt: model.message, launch: {}), let turn = sent.entries.last?.id.uuidString else { return check("submit", false) }
            _ = try? db.db.run("UPDATE agent_turns SET owner_pid=? WHERE turn_id=?", [.int(Int64(getpid())), .text(turn)])
            model.refreshExternalTurn()
            model.draft = "This one too"
            model.enqueue()
            check("queued with its pictures", model.queue.first.map { AgentAttachments.split($0.text).pictures.count } == 2 && model.pictures.isEmpty)
            check("title is readable", !sent.title.contains("/Attachments/"), sent.title)
            try? await Task.sleep(for: .seconds(1.5))
            OrchestrationSelfTest.shoot(out, "sent")
            if let item = model.queue.first { model.edit(item) }
            check("back into the field", model.draft == "This one too" && model.pictures.count == 2 && model.queue.isEmpty)
            _ = try? db.db.run("DELETE FROM agent_turns WHERE turn_id=?", [.text(turn)])
        }
        try? await Task.sleep(for: .seconds(1))
        OrchestrationSelfTest.shoot(out, "end")
    }
}
#endif
