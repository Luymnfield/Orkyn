#if TOOLULA_SELFTEST
import SwiftUI
import ToolulaCore

/// Runs one real delegation with Claude Code inside a test home:
/// start a worker, it asks, the coordinator answers, it reports, the coordinator hears of it.
@MainActor
enum OrchestrationSelfTest {
    static func run(out: URL) async {
        try? await report(out: out).write(to: out.deletingPathExtension().appendingPathExtension("orchestration.txt"), atomically: true, encoding: .utf8)
    }

    private static func report(out: URL) async -> String {
        guard let home = ProcessInfo.processInfo.environment["TOOLULA_TEST_HOME"], !home.isEmpty, let db = CoreBridge.shared.database else { return "orchestration: no test home\n" }
        let folder = URL(fileURLWithPath: home).appendingPathComponent("PhotoShelf")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? Data("# PhotoShelf\n".utf8).write(to: folder.appendingPathComponent("README.md"))
        for arguments in [["init", "-b", "main"], ["config", "user.email", "test@example.com"], ["config", "user.name", "Test"], ["add", "."], ["commit", "-m", "init"]] {
            let git = Process()
            git.executableURL = URL(fileURLWithPath: "/usr/bin/git"); git.arguments = arguments; git.currentDirectoryURL = folder
            try? git.run(); git.waitUntilExit()
        }
        AppDelegate.current?.app?.section = .workspace
        AgentToolHost.shared.start()
        let workbench = WorkbenchState.shared
        workbench.showInspector = false
        workbench.addProject(path: folder.path, kind: .git)
        guard let tree = workbench.selectedWorktree else { return "orchestration: no workspace\n" }
        let session = AgentSession(worktreeId: tree.id, provider: .claude)
        try? db.saveAgentSession(session)
        workbench.openAgent(.claude, id: session.id)
        guard let controller = try? AgentWorkspace.shared.controller(id: session.id, worktree: tree) else { return "orchestration: no conversation\n" }
        controller.setModel("haiku")
        controller.draft = """
        Use the orkyn tools. Start exactly one Claude Code worker with model haiku in a new workspace, titled "Write the word", with this task: \
        "Ask your coordinator which word to use, with ask_coordinator, and end your turn. After the answer, write that word to answer.txt, commit it, and call report_result." \
        Then end your turn. When it asks, answer "indigo". When it has finished, tell me the word in one short sentence. Do nothing else.
        """
        controller.send()

        let team = Orchestration(store: db), begin = Date()
        var log = "", last = "", shots = Set<String>()
        func note(_ text: String) { log += "orchestration \(Int(Date().timeIntervalSince(begin)))s: \(text)\n" }
        while Date().timeIntervalSince(begin) < 420 {
            try? await Task.sleep(for: .seconds(0.5))
            // The user's part: allow what the worker wants to do.
            for request in (try? AgentRuntime(store: db).reviews()) ?? [] {
                note("user allows \(request.tool): \(request.detail.prefix(80))")
                try? AgentRuntime(store: db).decide(request.id, allow: true)
            }
            let workers = (try? team.workers(of: session.id)) ?? []
            let boss = try? db.agentSession(id: session.id, worktreeId: tree.id)
            let state = workers.map { "\($0.state)" }.joined(separator: ",") + " coordinator busy=\(boss?.busy == true)"
            if state != last {
                note(state); last = state
                try? await Task.sleep(for: .seconds(1.2))
                if let name = workers.first.map({ "\($0.state)" }), shots.insert(name).inserted { shoot(out, name) }
            }
            if workers.first?.state == .done, boss?.busy == false, let n = boss?.entries.lastIndex(where: { $0.kind == .user }), let entries = boss?.entries,
               entries[n].text.contains("news=\"result\""), entries[n...].contains(where: { $0.kind == .assistant }) { break }
        }
        for worker in (try? team.workers(of: session.id)) ?? [] {
            note("worker \(worker.title) \(worker.state) result=\(worker.result.prefix(200))")
            shoot(out, "final")
            OrchestrationCenter.shared.open(worker.session, provider: worker.provider, in: worker.worktreeId, workbench: workbench)
            try? await Task.sleep(for: .seconds(2.5))
            shoot(out, "worker")
            for entry in (try? db.agentSession(id: worker.session, worktreeId: worker.worktreeId ?? ""))?.entries ?? [] { log += "  worker [\(entry.kind)] \(entry.text.prefix(300))\n" }
        }
        for entry in (try? db.agentSession(id: session.id, worktreeId: tree.id))?.entries ?? [] { log += "  coordinator [\(entry.kind)] \(entry.text.prefix(500))\n" }
        AgentToolHost.shared.stop()
        return log
    }

    /// Every worker state, the settings pages at full height and the terminal mode, without using a model.
    static func shots(out: URL) async {
        guard let home = ProcessInfo.processInfo.environment["TOOLULA_TEST_HOME"], !home.isEmpty, let db = CoreBridge.shared.database,
              let app = AppDelegate.current?.app else { return }
        let folder = home + "/PhotoShelf"
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        app.section = .workspace
        let workbench = WorkbenchState.shared
        workbench.showInspector = false
        workbench.addProject(path: folder, kind: .folder)
        guard let tree = workbench.selectedWorktree else { return }
        var session = AgentSession(worktreeId: tree.id, provider: .claude)
        session.entries = [AgentEntry(.user, "Fix the import crash and the slow gallery in parallel."),
                           AgentEntry(.assistant, "Two workers are on it, each in its own workspace.")]
        try? db.saveAgentSession(session)
        let now = Date().timeIntervalSince1970
        let rows: [(NativeAgent, String, String, String?, String, Bool, Bool)] = [
            (.claude, "Fix the import crash", "active", "Should damaged photos be skipped or shown with a warning?", "", true, false),
            (.kimi, "Speed up the gallery", "done", nil, "## Gallery scrolls at 60 fps\nThumbnails are decoded off the main thread.", true, false),
            (.antigravity, "Check the release notes", "failed", nil, "The CLI stopped before it reported a result.", false, false),
            (.deepseek, "Translate the strings", "stopped", nil, "Stopped by the user.", false, false),
            (.claude, "Continue the settings page", "handoff", nil, "", false, false),
            (.claude, "Read the crash log", "done", nil, "The log names ImageImporter.swift:88.", false, true),
        ]
        for (n, row) in rows.enumerated() {
            var worker = AgentSession(worktreeId: tree.id, provider: row.0)
            worker.entries = [AgentEntry(.user, row.1)]
            try? db.saveAgentSession(worker)
            let id = SQLValue.text("shot\(n)")
            _ = try? db.db.run("""
                INSERT INTO orchestration_workers(id,session_id,parent,root,depth,provider,title,task,workspace,own_worktree,state,question,question_turn,result,created_at,finished_at,closed_at)
                VALUES (?,?,?,?,1,?,?,'','PhotoShelf',?,?,?,?,?,?,?,?)
                """, [id, .text(worker.id.uuidString), .text(session.id.uuidString), .text(session.id.uuidString), .text(row.0.rawValue), .text(row.1),
                      .int(row.5 ? 1 : 0), .text(row.2), row.3.map { .text($0) } ?? .null, .text(worker.entries[0].id.uuidString), .text(row.4), .double(now), .double(now), row.6 ? .double(now) : .null])
            if n == 1 {
                _ = try? db.db.run("INSERT INTO orchestration_messages(worker,recipient,kind,body,created_at,delivered_at) VALUES (?,?,'approval','Allowed Bash: swift test',?,?)",
                                   [id, .text(session.id.uuidString), .double(now), .double(now)])
            }
        }
        workbench.openAgent(.claude, id: session.id)
        try? await Task.sleep(for: .seconds(2.5))
        shoot(out, "states")
        for page in [SettingsPage.orchestration, .agents, .computer] {
            let host = NSHostingView(rootView: page.content.environmentObject(app).frame(width: 800, height: 1500).background(PelorusTheme.canvas))
            let window = NSWindow(contentRect: CGRect(x: -5200, y: -5200, width: 800, height: 1500), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderFrontRegardless()
            try? await Task.sleep(for: .seconds(1.5))
            if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                host.cacheDisplay(in: host.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: out.deletingPathExtension().appendingPathExtension("tall-\(page.rawValue).png"))
            }
            window.orderOut(nil)
        }
        if CommandLine.arguments.contains("-agentOpenMode") {
            workbench.startAgent(.claude)
            try? await Task.sleep(for: .seconds(6))
            shoot(out, "terminal")
            for terminal in TerminalManager.shared.list() { TerminalManager.shared.closeSession(handle: terminal.handle) }
        }
    }

    static func shoot(_ out: URL, _ name: String) {
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.identifier?.rawValue.contains("main") == true }),
              let view = window.contentView?.superview ?? window.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            return print("no picture of \(name): hidden \(NSApp.isHidden),", NSApp.windows.map { "\($0.identifier?.rawValue ?? "-") \($0.isVisible) \($0.isMiniaturized)" })
        }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: out.deletingPathExtension().appendingPathExtension("\(name).png"))
    }
}
#endif
