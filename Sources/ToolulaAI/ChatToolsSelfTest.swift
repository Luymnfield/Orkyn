#if TOOLULA_SELFTEST
import SwiftUI
import ToolulaCore

/// `/`, plan first, the water level and going back, on screen. With `real`, one conversation with Claude Code's cheapest model.
@MainActor
enum ChatToolsSelfTest {
    static func run(out: URL, real: Bool) async {
        guard let (db, tree) = ConversationSelfTest.open() else { return }
        var log = ""
        func check(_ name: String, _ ok: Bool, _ detail: String = "") { log += "\(ok ? "ok  " : "FAIL") \(name) \(detail)\n" }
        defer { try? log.write(to: out.deletingPathExtension().appendingPathExtension("chat.txt"), atomically: true, encoding: .utf8) }
        var session = AgentSession(worktreeId: tree.id, provider: .claude)
        if !real {
            session.context = AgentContext(used: 68_000, limit: 200_000)
            session.entries = [AgentEntry(.user, "把导入照片改成可以跳过重复的"), AgentEntry(.assistant, "好的。我先看导入的代码，再改。"),
                               AgentEntry(.tool, AgentEntry.compacted, detail: "168000 23100", succeeded: true),
                               AgentEntry(.tool, AgentEntry.restored, detail: "Sources/Import/PhotoImporter.swift\nREADME.md", succeeded: true),
                               AgentEntry(.user, "重复的照片按内容判断，不看文件名"), AgentEntry(.assistant, "完成了，重复的照片会被跳过。")]
        }
        try? db.saveAgentSession(session)
        WorkbenchState.shared.openAgent(.claude, id: session.id)
        guard let model = try? AgentWorkspace.shared.controller(id: session.id, worktree: tree) else { return }
        if real { model.setModel("haiku") }
        try? await Task.sleep(for: .seconds(2))
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.identifier?.rawValue.contains("main") == true }) else { return check("window", false) }

        func key(_ text: String, _ code: UInt16 = 0, _ flags: NSEvent.ModifierFlags = []) async {
            if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code) {
                NSApp.postEvent(event, atStart: false)
            }
            try? await Task.sleep(for: .milliseconds(80))
        }
        func panel(_ view: some View, _ name: String, _ size: CGSize) async {
            let host = NSHostingView(rootView: view.fixedSize().padding(16).frame(width: size.width, height: size.height).background(PelorusTheme.canvas))
            let window = NSWindow(contentRect: CGRect(x: -5200, y: -5200, width: size.width, height: size.height), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderFrontRegardless()
            try? await Task.sleep(for: .seconds(2.2))
            if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                host.cacheDisplay(in: host.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: out.deletingPathExtension().appendingPathExtension("\(name).png"))
            }
            window.orderOut(nil)
        }

        await key("/")
        try? await Task.sleep(for: .milliseconds(300))
        OrchestrationSelfTest.shoot(out, "slash0")
        try? await Task.sleep(for: .seconds(2.5))
        OrchestrationSelfTest.shoot(out, "slash")
        for c in "comp" { await key(String(c)) }
        try? await Task.sleep(for: .milliseconds(400))
        await key("\r", 36)
        try? await Task.sleep(for: .milliseconds(300))
        check("Return picks the command and does not send", model.draft == "/compact " && !model.session.busy, model.draft)
        model.draft = ""
        try? await Task.sleep(for: .milliseconds(200))
        await key("\u{19}", 48, .shift)
        try? await Task.sleep(for: .milliseconds(400))
        check("Shift-Tab turns planning on", model.session.planning == true)
        OrchestrationSelfTest.shoot(out, "plan")

        let frame = window.frame
        window.setFrame(CGRect(x: frame.minX, y: frame.minY, width: 900, height: 640), display: true)
        try? await Task.sleep(for: .seconds(1))
        OrchestrationSelfTest.shoot(out, "narrow")
        window.setFrame(frame, display: true)

        guard real else {
            if let context = model.session.context {
                await panel(ContextPanel(model: model, directory: tree.path, context: context), "water", CGSize(width: 320, height: 300))
                await panel(ContextPanel(model: model, directory: tree.path, context: AgentContext(used: 176_000, limit: 200_000)), "full", CGSize(width: 320, height: 300))
            }
            return await panel(ReturnSheet(model: model, entry: model.session.entries[4]) { _ in }, "return", CGSize(width: 440, height: 300))
        }

        func wait(_ seconds: Double) async {
            let begin = Date()
            try? await Task.sleep(for: .milliseconds(500))
            while Date().timeIntervalSince(begin) < seconds, model.session.busy {
                try? await Task.sleep(for: .milliseconds(200))
                for request in (try? AgentRuntime(store: db).reviews()) ?? [] {
                    if request.plan != nil { check("asked about the plan", true); check("nothing is written before", !FileManager.default.fileExists(atPath: tree.path + "/note.txt")) }
                    try? AgentRuntime(store: db).decide(request.id, allow: true)
                }
            }
        }
        let note = URL(fileURLWithPath: tree.path + "/note.txt")
        try? FileManager.default.removeItem(at: note)
        model.send("Create note.txt with the single word one. Do not explore anything, a one-line plan is enough.")
        await wait(60)
        check("written after the plan", (try? String(contentsOf: note, encoding: .utf8))?.contains("one") == true)
        check("planning is over", model.session.planning != true)
        check("context is known", model.session.context?.level != nil, "\(String(describing: model.session.context))")
        model.send("Now overwrite note.txt with the single word two. No explanation.")
        await wait(45)
        check("changed", (try? String(contentsOf: note, encoding: .utf8))?.contains("two") == true)
        let original = model.session
        OrchestrationSelfTest.shoot(out, "talk")
        guard let entry = original.entries.last(where: { $0.kind == .user }) else { return check("entry", false) }
        let begin = Date()
        let plan = try? await model.rewindPreview(entry)
        check("the file is offered", plan?.files.count == 1, "\(String(describing: plan)) in \(Date().timeIntervalSince(begin).formatted(.number.precision(.fractionLength(1))))s")
        await panel(ReturnSheet(model: model, entry: entry) { _ in }, "return", CGSize(width: 440, height: 400))
        guard let plan, let branch = await model.branch(before: entry, restoring: plan) else { return check("branch", false, model.warning ?? "") }
        check("file is back", (try? String(contentsOf: note, encoding: .utf8))?.contains("one") == true)
        WorkbenchState.shared.openAgent(.claude, id: branch.id, draft: entry.text)
        guard let next = try? AgentWorkspace.shared.controller(id: branch.id, worktree: tree) else { return check("tab", false) }
        try? await Task.sleep(for: .seconds(1))
        check("message is in the field", next.draft == entry.text)
        OrchestrationSelfTest.shoot(out, "branch")
        next.draft = ""
        next.send("Without tools: how many messages did I send before this one, and which word is in note.txt as far as you know? One short line.")
        let started = Date()
        try? await Task.sleep(for: .milliseconds(500))
        while Date().timeIntervalSince(started) < 45, next.session.busy { try? await Task.sleep(for: .milliseconds(200)) }
        check("branch answered with its own ID", next.session.fork == nil && next.session.remoteID != original.remoteID, next.session.entries.last?.text ?? "")
        check("original is unchanged", (try? db.agentSession(id: original.id, worktreeId: tree.id))?.entries.count == original.entries.count)
        next.send("/compact")
        let compacting = Date()
        try? await Task.sleep(for: .milliseconds(500))
        while Date().timeIntervalSince(compacting) < 60, next.session.busy { try? await Task.sleep(for: .milliseconds(200)) }
        check("compacted", next.session.entries.contains { $0.compaction != nil }, "\(next.session.entries.suffix(2).map { "\($0.kind) \($0.text) \($0.detail)" })")
        try? await Task.sleep(for: .seconds(1))
        OrchestrationSelfTest.shoot(out, "end")
    }
}
#endif
