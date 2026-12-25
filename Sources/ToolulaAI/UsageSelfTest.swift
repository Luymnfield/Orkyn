#if TOOLULA_SELFTEST
import SwiftUI
import ToolulaCore

/// The usage page with invented logs, and the send key with real key events in both message fields. No model runs.
@MainActor
enum UsageSelfTest {
    static func run(out: URL, app: AppState) async {
        guard let home = ProcessInfo.processInfo.environment["TOOLULA_TEST_HOME"], !home.isEmpty, let (db, tree) = ConversationSelfTest.open() else { return }
        var log = ""
        func check(_ name: String, _ ok: Bool, _ detail: String = "") { log += "\(ok ? "ok  " : "FAIL") \(name) \(detail)\n" }
        defer { try? log.write(to: out.deletingPathExtension().appendingPathExtension("usage.txt"), atomically: true, encoding: .utf8) }
        func wait(_ limit: Double = 10, _ ready: () -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(limit)
            while !ready(), Date() < end { try? await Task.sleep(for: .milliseconds(100)) }
            return ready()
        }

        logs(home)
        UsageHistoryStore.shared.load()
        app.openSettings(.usage)
        ModelUsageBridge.shared.refresh(force: true)
        check("usage is read", await wait { UsageHistoryStore.shared.cells?.isEmpty == false && !ModelUsageBridge.shared.isScanning })
        try? await Task.sleep(for: .seconds(1.2))
        OrchestrationSelfTest.shoot(out, "week")
        NotificationCenter.default.post(name: UsageHistoryPage.testStep, object: "month")
        try? await Task.sleep(for: .seconds(1.2))
        OrchestrationSelfTest.shoot(out, "month")
        app.openSettings(.shortcuts)
        try? await Task.sleep(for: .seconds(1))
        OrchestrationSelfTest.shoot(out, "sendkey")
        app.closeSettings()

        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.identifier?.rawValue.contains("main") == true }) else { return check("window", false) }
        func key(_ text: String, _ code: UInt16 = 0, _ flags: NSEvent.ModifierFlags = []) async {
            if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code) {
                NSApp.postEvent(event, atStart: false)
            }
            try? await Task.sleep(for: .milliseconds(150))
        }
        // Letters go past the input method that happens to be active; Return goes through it.
        func type(_ text: String) { (window.firstResponder as? NSTextView)?.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0)) }
        func choose(_ value: SendKey) { UserDefaults.standard.set(value.rawValue, forKey: SendKey.key) }
        defer { UserDefaults.standard.removeObject(forKey: SendKey.key) }

        // A coding conversation at work: what is sent waits in the queue.
        let session = AgentSession(worktreeId: tree.id, provider: .claude)
        try? db.saveAgentSession(session)
        app.section = .workspace
        WorkbenchState.shared.openAgent(.claude, id: session.id)
        guard let model = try? AgentWorkspace.shared.controller(id: session.id, worktree: tree),
              let sent = try? AgentRuntime(store: db).submit(model.session, prompt: "Start", launch: {}), let turn = sent.entries.last?.id.uuidString else { return check("conversation", false) }
        _ = try? db.db.run("UPDATE agent_turns SET owner_pid=? WHERE turn_id=?", [.int(Int64(getpid())), .text(turn)])
        model.refreshExternalTurn()
        try? await Task.sleep(for: .seconds(2))
        for mode in SendKey.allCases {
            choose(mode)
            let before = model.queue.count, other: NSEvent.ModifierFlags = mode == .enter ? .shift : []
            type("a")
            await key("\r", 36, other)
            type("b")
            check("agent \(mode): the other key starts a line", model.draft == "a\nb" && model.queue.count == before, model.draft.debugDescription)
            if mode == .command { OrchestrationSelfTest.shoot(out, "lines") }
            await key("\r", 36, mode == .enter ? [] : mode == .shift ? .shift : .command)
            check("agent \(mode): sends", model.draft.isEmpty && model.queue.count == before + 1 && model.queue.last?.text == "a\nb", "\(model.draft.debugDescription) \(model.queue.count)")
        }
        choose(.enter)
        let queued = model.queue.count
        (window.firstResponder as? NSTextView)?.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        await key("\r", 36)
        check("Return while composing confirms and does not send", model.queue.count == queued && model.draft == "ni", "\(model.queue.count) \(model.draft.debugDescription)")
        _ = try? db.db.run("DELETE FROM agent_turns WHERE turn_id=?", [.text(turn)])

        // The assistant, with a model that does not exist.
        guard let chat = AppDelegate.current?.chat else { return check("assistant", false) }
        func texts() -> [String] { chat.current?.messages.filter { $0.role == "user" }.map(\.text) ?? [] }
        app.section = .chat
        for mode in SendKey.allCases {
            choose(mode)
            let id = chat.newConversation()
            chat.update(id) { $0.model = "missing-model:test" }
            try? await Task.sleep(for: .seconds(1))
            func find(_ view: NSView?) -> NSTextView? {
                guard let view else { return nil }
                if let text = view as? NSTextView, text.isEditable, !text.isFieldEditor { return text }
                return view.subviews.lazy.compactMap(find).first
            }
            guard let editor = find(window.contentView) else { check("assistant field", false); continue }
            window.makeFirstResponder(editor)
            try? await Task.sleep(for: .milliseconds(300))
            type("a")
            await key("\r", 36, mode == .enter ? .shift : [])
            type("b")
            check("assistant \(mode): the other key starts a line", editor.string == "a\nb" && texts().isEmpty, editor.string.debugDescription)
            await key("\r", 36, mode == .enter ? [] : mode == .shift ? .shift : .command)
            check("assistant \(mode): sends once", await wait(3) { texts() == ["a\nb"] }, "\(texts())")
            _ = await wait(5) { !chat.running.contains(id) }
            chat.stop(id)
        }
    }

    private static func logs(_ home: String) {
        let formatter = ISO8601DateFormatter()
        func write(_ path: String, _ lines: [String]) {
            let file = URL(fileURLWithPath: home + "/" + path)
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data((lines.joined(separator: "\n") + "\n").utf8).write(to: file)
        }
        var claude: [String] = [], codex = [#"{"type":"session_meta","payload":{"id":"c","cwd":"/work/PhotoShelf"}}"#, #"{"type":"turn_context","payload":{"model":"gpt-example-codex"}}"#]
        let folders = ["/work/PhotoShelf", "/work/website", "/work/PhotoShelf", "/work/notes-app"]
        for day in 0..<29 {
            let at = formatter.string(from: Date().addingTimeInterval(-Double(day) * 86_400 - 60)), size = [9, 6, 11, 2, 0, 7, 12, 8, 5, 10][day % 10]
            for index in 0..<size {
                let name = index % 4 == 3 ? "claude-haiku-example" : "claude-opus-example"
                claude.append(#"{"type":"assistant","timestamp":"\#(at)","sessionId":"s","cwd":"\#(folders[index % 4])","message":{"id":"\#(day)-\#(index)","model":"\#(name)","usage":{"input_tokens":1200,"output_tokens":4100,"cache_creation_input_tokens":21000,"cache_read_input_tokens":410000}}}"#)
            }
            if day % 3 != 1 {
                codex.append(#"{"timestamp":"\#(at)","type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":1900000,"cached_input_tokens":1700000,"output_tokens":22000},"total_token_usage":{"total_tokens":\#(day + 1)}}}}"#)
            }
        }
        let now = Date().timeIntervalSince1970
        codex.append(#"{"timestamp":"\#(formatter.string(from: Date()))","type":"event_msg","payload":{"type":"token_count","rate_limits":{"primary":{"used_percent":37,"window_minutes":300,"resets_at":\#(Int(now) + 5400)},"secondary":{"used_percent":84,"window_minutes":10080,"resets_at":\#(Int(now) + 200_000)}}}}"#)
        write(".claude/projects/a/log.jsonl", claude)
        write(".codex/sessions/2027/01/rollout.jsonl", codex)
    }
}
#endif
