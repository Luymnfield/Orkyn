#if TOOLULA_SELFTEST
import SwiftUI
import ToolulaCore

/// OpenCode, Copilot and Grok as the user meets them, and keys that the user changed. Needs the CLIs on PATH and a HOME of its own.
@MainActor
enum AgentsSelfTest {
    static func run(out: URL, app: AppState) async {
        guard let (db, tree) = ConversationSelfTest.open() else { return }
        let talks = !CommandLine.arguments.contains("--keys-only")
        var log = ""
        func check(_ name: String, _ ok: Bool, _ detail: String = "") { log += "\(ok ? "ok  " : "FAIL") \(name) \(detail)\n" }
        defer { try? log.write(to: out.deletingPathExtension().appendingPathExtension("agents.txt"), atomically: true, encoding: .utf8) }
        func wait(_ limit: Double, _ ready: () -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(limit)
            while !ready(), Date() < end { try? await Task.sleep(for: .milliseconds(100)) }
            return ready()
        }
        func open(_ provider: NativeAgent) -> AgentController? {
            let session = AgentSession(worktreeId: tree.id, provider: provider)
            try? db.saveAgentSession(session)
            WorkbenchState.shared.openAgent(provider, id: session.id)
            return try? AgentWorkspace.shared.controller(id: session.id, worktree: tree)
        }
        check("menus list what is installed", AgentPreferences.offered.contains(.opencode) && AgentPreferences.offered.contains(.copilot) && AgentPreferences.offered.contains(.grok),
              AgentPreferences.offered.map(\.rawValue).joined(separator: " "))

        for provider in [NativeAgent.opencode, .grok] { AgentModels.shared.refresh(provider) }

        // Not signed in: one plain sentence and a button.
        for provider in talks ? [NativeAgent.copilot, .grok] : [] {
            guard let model = open(provider) else { check("open \(provider)", false); continue }
            model.send("hi")
            _ = await wait(25) { !model.session.busy && model.session.entries.count > 1 }
            check("\(provider) says how to sign in", model.session.entries.last?.text.contains(provider.signInCommand ?? "-") == true, model.session.entries.last?.text ?? "")
            try? await Task.sleep(for: .milliseconds(500))
            OrchestrationSelfTest.shoot(out, provider.rawValue)
        }

        for provider in [NativeAgent.opencode, .grok] {
            _ = await wait(15) { !AgentModels.shared.list(provider).isEmpty }
            let list = AgentModels.shared.list(provider)
            check("\(provider) models", !list.isEmpty, list.prefix(3).map { "\($0.id) \($0.efforts)" }.joined(separator: ", "))
        }

        // A real conversation with one of OpenCode's free models.
        if talks, let model = open(.opencode) {
            let note = tree.path + "/note-\(UUID().uuidString.prefix(4)).txt", name = (note as NSString).lastPathComponent
            var asked = 0
            func talk(_ text: String, allow: Bool) async {
                model.send(text)
                try? await Task.sleep(for: .milliseconds(300))
                _ = await wait(60) {
                    for request in (try? AgentRuntime(store: db).reviews()) ?? [] {
                        if asked == 0 { OrchestrationSelfTest.shoot(out, "ask") }
                        asked += 1
                        check("nothing happens before the answer", !FileManager.default.fileExists(atPath: note))
                        try? AgentRuntime(store: db).decide(request.id, allow: allow)
                    }
                    return !model.session.busy
                }
            }
            await talk("Run exactly this shell command once with your bash tool, then stop: echo hello > \(name)", allow: false)
            check("a refused command does not run", asked > 0 && !FileManager.default.fileExists(atPath: note), "asked \(asked)")
            let first = model.session.remoteName
            check("the session has its own name", first?.hasPrefix("ses_") == true, first ?? "")
            await talk("Now it is fine. Run it again: echo hello > \(name)", allow: true)
            check("an allowed command runs", FileManager.default.fileExists(atPath: note), model.session.entries.last?.text ?? "")
            check("the conversation goes on", model.session.remoteName == first)
            check("context is known", model.session.context?.level != nil)
            model.coolDown()
            _ = await wait(5) { false }
            await talk("Without tools: which word did the command write? One word.", allow: false)
            check("it remembers after a restart of the CLI", model.session.entries.last?.text.lowercased().contains("hello") == true, model.session.entries.last?.text ?? "")
            OrchestrationSelfTest.shoot(out, "opencode")
        }

        // Keys in the menu bar follow at once.
        func keys(_ title: String, in menu: NSMenu? = NSApp.mainMenu) -> (String, NSEvent.ModifierFlags)? {
            for item in menu?.items ?? [] {
                if item.title == title { return (item.keyEquivalent, item.keyEquivalentModifierMask) }
                if let found = keys(title, in: item.submenu) { return found }
            }
            return nil
        }
        let store = ShortcutStore.shared, title = MenuAction.openFile.title
        check("standard keys in the menu", keys(title)?.0 == "p", "\(String(describing: keys(title)))")
        store.set(.openFile, "⌃⌘L")
        _ = await wait(3) { keys(title)?.0 == "l" }
        check("changed keys in the menu", keys(title).map { $0.0 == "l" && $0.1.contains([.control, .command]) } == true, "\(String(describing: keys(title)))")
        store.set(.palette, "⌃⌘L")
        _ = await wait(3) { keys(title)?.0 == "" }
        check("keys that moved away", keys(title)?.0 == "", "\(String(describing: keys(title)))")

        func press(_ character: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags) -> Bool {
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0,
                                               context: nil, characters: character, charactersIgnoringModifiers: character, isARepeat: false, keyCode: code) else { return false }
            return NSApp.mainMenu?.performKeyEquivalent(with: event) == true
        }
        app.showPalette = false
        let new = press("l", 37, [.control, .command])
        _ = await wait(2) { app.showPalette }
        check("the new keys open the palette", new && app.showPalette)
        app.showPalette = false

        app.openSettings(.shortcuts)
        try? await Task.sleep(for: .seconds(1.5))
        OrchestrationSelfTest.shoot(out, "keys")
        func page(_ view: some View, _ name: String, _ height: CGFloat) async {
            let host = NSHostingView(rootView: view.environmentObject(app).padding(20).frame(width: 760, height: height, alignment: .top).background(PelorusTheme.canvas))
            let window = NSWindow(contentRect: CGRect(x: -5200, y: -5200, width: 760, height: height), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderFrontRegardless()
            try? await Task.sleep(for: .seconds(1.5))
            if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                host.cacheDisplay(in: host.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: out.deletingPathExtension().appendingPathExtension("\(name).png"))
            }
            window.orderOut(nil)
        }
        await page(ShortcutSettings(), "keys-all", 1750)
        store.reset()
        await page(AgentSettingsPage(), "installed", 1500)
        await page(ShortcutRecordingSample(), "recording", 260)
    }
}

/// The row while it waits for keys.
private struct ShortcutRecordingSample: View {
    @State private var recording: MenuAction?
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ShortcutRow(item: .palette, recording: $recording)
            ShortcutRow(item: .openFile, recording: $recording)
            ShortcutRow(item: .inspector, recording: $recording)
        }.onAppear { recording = .palette }
    }
}
#endif
