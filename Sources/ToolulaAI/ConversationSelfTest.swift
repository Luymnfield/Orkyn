#if TOOLULA_SELFTEST
import SwiftUI
import ToolulaCore

/// Queue, additions to a running turn, questions and plans, inside a test home.
@MainActor
enum ConversationSelfTest {
    static func open(_ provider: NativeAgent = .claude) -> (ToolulaDatabase, WorktreeRecord)? {
        guard let home = ProcessInfo.processInfo.environment["TOOLULA_TEST_HOME"], !home.isEmpty, let db = CoreBridge.shared.database else { return nil }
        let folder = home + "/PhotoShelf"
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        AppDelegate.current?.app?.section = .workspace
        WorkbenchState.shared.showInspector = false
        WorkbenchState.shared.addProject(path: folder, kind: .folder)
        return WorkbenchState.shared.selectedWorktree.map { (db, $0) }
    }

    /// Without a model: this process pretends to run the turn.
    static func shots(out: URL) async {
        guard let (db, tree) = open(), let app = AppDelegate.current?.app else { return }
        let runtime = AgentRuntime(store: db)
        let questions = #"{"questions":[{"question":"Which photos should the import skip?","header":"Import","multiSelect":false,"options":[{"label":"Damaged files","description":"They stay in the folder and appear in a report."},{"label":"Duplicates","description":"Compared by content, not by name."}]},{"question":"Which formats matter to you?","header":"Formats","multiSelect":true,"options":[{"label":"RAW","description":""},{"label":"HEIC","description":""}]}]}"#
        let plan = ###"{"plan":"## Fix the import crash\n\n1. Read the file header before decoding.\n2. Skip damaged files and list them in a report.\n3. Add a test with a truncated JPEG."}"###
        for (name, tool, detail) in [("question", "AskUserQuestion", questions), ("plan", "ExitPlanMode", plan), ("queue", "", ""), ("held", "", "")] {
            guard var session = try? runtime.submit(AgentSession(worktreeId: tree.id, provider: .claude), prompt: "Fix the crash when importing damaged photos.", launch: {}),
                  let turn = session.entries.last?.id.uuidString else { return }
            _ = try? db.db.run("UPDATE agent_turns SET owner_pid=? WHERE turn_id=?", [.int(Int64(getpid())), .text(turn)])
            if !tool.isEmpty {
                _ = try? db.db.run("INSERT INTO agent_reviews(id,session_id,turn_id,provider_key,directory,tool,detail) VALUES (?,?,?,'1',?,?,?)",
                                   [.text(UUID().uuidString), .text(session.id.uuidString), .text(turn), .text(tree.path), .text(tool), .text(detail)])
            }
            if name == "queue" || name == "held" {
                _ = try? runtime.addToQueue(session.id, text: "Then update the release notes.")
                _ = try? runtime.addToQueue(session.id, text: "Use the new logger, not print.", steer: name == "queue")
            }
            WorkbenchState.shared.openAgent(.claude, id: session.id)
            WorkbenchState.shared.reloadReviews()
            if name == "held" {
                session.busy = false
                session.entries.append(AgentEntry(.failure, "Claude Code error"))
                _ = try? db.db.run("DELETE FROM agent_turns WHERE turn_id=?", [.text(turn)])
                try? db.saveAgentSession(session)
                try? runtime.recover()
            } else if name == "queue" {
                (try? AgentWorkspace.shared.controller(id: session.id, worktree: tree))?.draft = "And check the HEIC path too."
            }
            try? await Task.sleep(for: .seconds(2.5))
            OrchestrationSelfTest.shoot(out, name)
            _ = try? db.db.run("DELETE FROM agent_turns WHERE turn_id=?", [.text(turn)])
            _ = try? db.db.run("DELETE FROM agent_queue")
        }
        let host = NSHostingView(rootView: SettingsPage.agents.content.environmentObject(app).frame(width: 800, height: 1200).background(PelorusTheme.canvas))
        let window = NSWindow(contentRect: CGRect(x: -5200, y: -5200, width: 800, height: 1200), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        try? await Task.sleep(for: .seconds(1.5))
        if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
            host.cacheDisplay(in: host.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: out.deletingPathExtension().appendingPathExtension("agents.png"))
        }
        window.orderOut(nil)
    }

    /// An engineer with pull requests in several states, and its form. Without a model or GitHub.
    static func engineer(out: URL) async {
        guard let home = ProcessInfo.processInfo.environment["TOOLULA_TEST_HOME"], !home.isEmpty else { return }
        let folder = home + "/PhotoShelf"
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try? "// swift-tools-version:5.9\n".write(toFile: folder + "/Package.swift", atomically: true, encoding: .utf8)
        _ = Exporter.shell("/bin/zsh", ["-fc", "cd \"$1\" && git init -qb main && git add . && git -c user.name=Test -c user.email=test@example.invalid commit -qm Start", "zsh", folder])
        guard let (db, _) = open() else { return }
        let workbench = WorkbenchState.shared, core = Positions(store: db)
        do {
            let position = try core.save(.engineer(workbench))
            let shift = try core.start(position.id, launch: {})
            _ = try? AgentRuntime(store: db).cancel(shift.session)
            let pulls = [("Skip damaged photos during import", "pending", ""), ("Keep the album order after a restart", "published", "passed"),
                         ("Read the HEIC rotation", "published", "failed"), ("Save large albums faster", "published", "conflict"),
                         ("Close the export file after an error", "published", "merged"), ("Remove the old cache", "published", "closed")]
            for (index, pull) in pulls.enumerated() {
                try db.db.run("INSERT INTO position_proposals(position_id,channel,title,body,reason,file_hash,status,url,stats,created_at) VALUES (?,?,?,?,?,?,?,?,?,?)",
                              [.text(position.id), .text(Positions.pullRequest), .text(pull.0), .text("The import stopped at the first damaged file. It now skips the file and lists it in the report. A new test covers a truncated JPEG."),
                               .text("orkyn/fix-\(index + 1)"), .text(position.testCommand), .text(pull.1), .text(pull.1 == "published" ? "https://example.invalid/pull/\(index + 1)" : ""), .text(pull.2), .double(Date().timeIntervalSince1970)])
            }
            let saved = try core.position(position.id)
            print("engineer workspace:", try saved.flatMap { try core.workspace($0)?.path } ?? "missing")
            _ = try core.sync()
            PositionCenter.shared.reload()
            workbench.reload()
            workbench.board = .team(.positions)
            try? await Task.sleep(for: .seconds(2))
            OrchestrationSelfTest.shoot(out, "engineer")
            var writer = Position.marketing(workbench)
            writer.autonomous = true
            for (item, name, height, advanced) in [(position, "editor", 1750.0, true), (writer, "editor-own", 1500.0, false), (Position.marketing(workbench), "editor-first", 720.0, false), (Position(name: "", mission: ""), "wish", 470.0, false)] {
                await picture(PositionEditor(position: item, projects: workbench.projects, open: workbench.selectedWorktree, height: height, advanced: advanced),
                              CGSize(width: name == "wish" ? 560 : 640, height: height), out, name)
            }
            let project = workbench.projects.first { $0.kind == .git }
            var night = BotRecord(name: "Night watch", role: "Reviewer", preamble: "Read what changed since yesterday and look for mistakes.\nWrite a short report.",
                                  projectId: project?.id, runner: .claudeCode, scheduleKind: .cron, cronExpression: "30 2 * * *",
                                  connectors: [.init(kind: .github, target: "studio/shelf"), .init(kind: .slack, target: "https://hooks.example.com/x")])
            await picture(BotEditor(existing: night, projects: workbench.projects, project: nil, model: "", installed: [.claudeCode, .codex], height: 1250, advanced: true),
                          CGSize(width: 640, height: 1250), out, "bot")
            night.runner = .pelorusLocal; night.scheduleKind = .heartbeat; night.heartbeatSeconds = 90; night.autoApprove = true
            await picture(BotEditor(existing: night, projects: workbench.projects, project: nil, model: "", installed: [], height: 860), CGSize(width: 640, height: 860), out, "bot-own")
            await picture(BotEditor(existing: nil, projects: workbench.projects, project: project?.id, model: "", installed: [.codex]), CGSize(width: 640, height: 720), out, "bot-new")
            BotOrchestrator.shared.reload()
            night.runner = .claudeCode; night.scheduleKind = .cron; night.autoApprove = false
            _ = BotOrchestrator.shared.saveBot(night)
            try db.upsertBotRun(BotRunRecord(botId: night.id, triggerReason: "cron", status: .queued, summary: night.preamble))
            BotOrchestrator.shared.reload()
            workbench.board = .team(.bots)
            try? await Task.sleep(for: .seconds(1))
            OrchestrationSelfTest.shoot(out, "bots")
        } catch { print("engineer shots:", error.localizedDescription) }
    }

    static func picture(_ view: some View, _ size: CGSize, _ out: URL, _ name: String) async {
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -5200, y: -5200), size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        try? await Task.sleep(for: .seconds(1))
        if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
            host.cacheDisplay(in: host.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: out.deletingPathExtension().appendingPathExtension("\(name).png"))
        }
        window.orderOut(nil)
    }

    /// Support with questions, drafts and a handover, next to an engineer. Without a model or GitHub.
    static func support(out: URL) async {
        guard let home = ProcessInfo.processInfo.environment["TOOLULA_TEST_HOME"], !home.isEmpty else { return }
        let folder = home + "/PhotoShelf"
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        _ = Exporter.shell("/bin/zsh", ["-fc", "cd \"$1\" && git init -qb main && git -c user.name=Test -c user.email=test@example.invalid commit -q --allow-empty -m Start", "zsh", folder])
        guard let (db, _) = open() else { return }
        let workbench = WorkbenchState.shared, core = Positions(store: db)
        do {
            let engineer = try core.save(.engineer(workbench)), position = try core.save(.support(workbench))
            let asked = [("mira-k", "Import stops at photo 212\n\nThe import stops without a message when I add my old camera folder. Version 2.1, macOS 14.6."), ("jonas", "Can I move the library to an external disk?\n\nMy MacBook is nearly full."),
                         ("lee", "Dark mode for the export window\n\nIt is very bright at night."), ("ana_p", "Where are the keyboard shortcuts?\n\nI could not find a list.")]
            for (index, item) in asked.enumerated() {
                try db.db.run("INSERT INTO position_comments(position_id,proposal_id,channel,remote,author,text,url,at) VALUES (?,0,?,?,?,?,?,?)",
                              [.text(position.id), .text(Positions.issueAnswer), .text("\(index + 1)/a"), .text(item.0), .text(item.1), .text("https://example.invalid/issues/\(index + 1)"), .double(Date().timeIntervalSince1970 - Double(index + 1) * 7000)])
            }
            func add(_ channel: String, _ title: String, _ body: String, _ reason: String, _ reply: Int64, _ status: String, _ by: String = "", _ feedback: String = "") throws {
                try db.db.run("INSERT INTO position_proposals(position_id,channel,title,body,reason,reply_to,status,decided_by,feedback,created_at) VALUES (?,?,?,?,?,?,?,?,?,?)",
                              [.text(position.id), .text(channel), .text(title), .text(body), .text(reason), .int(reply), .text(status), .text(by), .text(feedback), .double(Date().timeIntervalSince1970)])
            }
            try add(Positions.issueAnswer, "Import stops at photo 212", "Thanks for the report. Version 2.1 stops at the first damaged photo instead of skipping it.\n\nUntil this is fixed: choose Import, then Check files. The list shows the damaged photo; move it out of the folder and import again.", "Found in Import.swift: the loop ends at the first file that cannot be read.", 1, "pending")
            try add(Positions.issueAnswer, "Library on an external disk", "Yes. Open Settings, Library and choose Move. The photos stay where they are until the copy is complete.", "Described in docs/library.md.", 2, "failed", "user", "The network connection was lost.")
            try add(Positions.handover, "Skip damaged photos during import", "Issue 1: the import ends at the first unreadable file. To see it, put an empty file called a.jpg into a folder and import that folder. Import.swift returns from the loop instead of continuing.", engineer.id, 0, "pending")
            try db.db.run("INSERT INTO position_tasks(position_id,title,detail,status,sender,updated_at) VALUES (?,'Keep the album order after a restart','Issue 9: two users lose the order they set.','todo',?,1)", [.text(engineer.id), .text(position.id)])
            workbench.reload()
            workbench.board = .team(.positions)
            for (item, name) in [(position, "support"), (engineer, "colleague")] {
                PositionCenter.shared.selected = item.id
                PositionCenter.shared.reload()
                try? await Task.sleep(for: .seconds(2))
                OrchestrationSelfTest.shoot(out, name)
            }
        } catch { print("support shots:", error.localizedDescription) }
    }

    /// Tool rows of several agents, the browser panel and the side pages, without a model.
    static func polish(out: URL) async {
        guard let (db, tree) = open() else { return }
        let workbench = WorkbenchState.shared
        var session = AgentSession(worktreeId: tree.id, provider: .claude)
        session.entries = [AgentEntry(.user, "Skip damaged photos during import."),
                           AgentEntry(.tool, "Read", detail: tree.path + "/Sources/Importer.swift", succeeded: true),
                           AgentEntry(.tool, "Grep", detail: "func importPhotos", succeeded: true),
                           AgentEntry(.tool, "Diff", detail: "#1  UPDATE  \"Sources/Importer.swift\"", succeeded: true),
                           AgentEntry(.tool, "/bin/zsh -lc 'swift test --filter ImporterTests'", detail: "ok", succeeded: false),
                           AgentEntry(.tool, "TodoWrite", succeeded: true),
                           AgentEntry(.tool, "Orkyn · computer", succeeded: true),
                           AgentEntry(.tool, "mcp__linear__get_issue", detail: "ABC-1", succeeded: true),
                           AgentEntry(.assistant, "Damaged photos are now skipped and listed in a report.")]
        try? db.saveAgentSession(session)
        workbench.openAgent(.claude, id: session.id)
        workbench.showInspector = true
        for tab in [WorkbenchState.InspectorTab.usage, .runtime, .fleet] {
            workbench.openInspector(tab)
            try? await Task.sleep(for: .seconds(1.5))
            OrchestrationSelfTest.shoot(out, tab == .usage ? "usage" : tab == .runtime ? "runtime" : "fleet")
        }
        workbench.showInspector = false
        workbench.openBrowserTab(url: "about:blank")
        try? await Task.sleep(for: .seconds(1))
        NotificationCenter.default.post(name: EmbeddedBrowserView.testNotes, object: nil)
        try? await Task.sleep(for: .seconds(1))
        OrchestrationSelfTest.shoot(out, "browser")
    }

    /// One real conversation with Claude Code on its cheapest model.
    static func run(out: URL) async {
        guard let (db, tree) = open() else { return }
        let session = AgentSession(worktreeId: tree.id, provider: .claude), runtime = AgentRuntime(store: db)
        try? db.saveAgentSession(session)
        WorkbenchState.shared.openAgent(.claude, id: session.id)
        guard let model = try? AgentWorkspace.shared.controller(id: session.id, worktree: tree) else { return }
        model.setModel("haiku")
        model.draft = "First ask me with AskUserQuestion which colour I like, options Red and Blue. Then run `sleep 6; echo ok` with Bash. Then reply with my colour in one short line."
        model.send()
        var log = "", steered = false, awake = "", waiting = ""
        let begin = Date()
        func note(_ text: String) { log += "\(Int(Date().timeIntervalSince(begin)))s \(text)\n" }
        func assertions() -> String {
            Exporter.shell("/usr/bin/pmset", ["-g", "assertions"]).1.split(separator: "\n").filter { $0.contains("Orkyn agent task") }.joined(separator: " | ")
        }
        while Date().timeIntervalSince(begin) < 90 {
            try? await Task.sleep(for: .seconds(0.3))
            for request in (try? runtime.reviews()) ?? [] {
                if let question = request.questions?.first {
                    try? await Task.sleep(for: .seconds(1.6))
                    waiting = assertions()
                    note("question: \(question.question) \(question.options.map(\.label))")
                    WorkbenchState.shared.reloadReviews()
                    WorkbenchState.shared.decide(request, allow: true, answer: AgentQuestion.encode([question.question: "Teal"]))
                } else {
                    note("allow \(request.tool)")
                    try? runtime.decide(request.id, allow: true)
                }
            }
            if !steered, model.session.entries.contains(where: { $0.kind == .tool && $0.text == "Bash" }), !((try? runtime.reviews()) ?? []).contains(where: { _ in true }) {
                steered = true
                model.draft = "Also end that line with the word PINEAPPLE."
                model.enqueue(now: true)
                model.draft = "Reply with the single word DONE."
                model.send()
                note("added one, queued one: \(model.queue.map { "\($0.text) steer=\($0.steer)" })")
                try? await Task.sleep(for: .seconds(1.5))
                awake = assertions()
            }
            if steered, model.queue.isEmpty, !model.session.busy { break }
        }
        note("awake while working: \(awake.isEmpty ? "NO" : awake)")
        note("awake while waiting for the user: \(waiting.isEmpty ? "no" : waiting)")
        for entry in model.session.entries { log += "  [\(entry.kind)\(entry.isSteered ? " added" : "")] \(entry.text.prefix(300))\n" }
        OrchestrationSelfTest.shoot(out, "real")
        try? log.write(to: out.deletingPathExtension().appendingPathExtension("conversation.txt"), atomically: true, encoding: .utf8)
    }
}
#endif
