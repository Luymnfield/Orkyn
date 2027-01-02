import AppKit
import SwiftUI

/// 自测开关只在自测构建里存在: `./build_app.sh --selftest` (编译条件 TOOLULA_SELFTEST)。
/// 正式版里这些命令行参数全部无效。
enum SelfTest {
    #if TOOLULA_SELFTEST
    static let isActive = CommandLine.arguments.contains("--snapshot")
    #else
    static let isActive = false
    #endif
}

#if TOOLULA_SELFTEST
import Carbon.HIToolbox
import PDFKit
import ToolulaCore

/// 用 CGEvent 模拟按键 (自测用)
enum SelfTestKeys {
    static let named: [String: Int] = ["return": kVK_Return, "down": kVK_DownArrow, "up": kVK_UpArrow, "esc": kVK_Escape,
                                       "tab": kVK_Tab, "space": kVK_Space, "k": kVK_ANSI_K, "n": kVK_ANSI_N, ",": kVK_ANSI_Comma]
    static func post(_ step: String) {
        if step.hasPrefix("text:") {
            for ch in step.dropFirst(5) {
                let u = Array(String(ch).utf16)
                for down in [true, false] {
                    let e = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down)
                    e?.keyboardSetUnicodeString(stringLength: u.count, unicodeString: u)
                    e?.postToPid(getpid())
                }
                usleep(30_000)
            }
            return
        }
        var parts = step.split(separator: "+").map(String.init)
        let key = parts.removeLast()
        var flags: CGEventFlags = []
        for m in parts {
            switch m {
            case "cmd": flags.insert(.maskCommand)
            case "opt": flags.insert(.maskAlternate)
            case "ctrl": flags.insert(.maskControl)
            case "shift": flags.insert(.maskShift)
            default: break
            }
        }
        guard let code = named[key] else { return }
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: down)
            e?.flags = flags
            // Keep shortcuts in the test process even if another app gains focus.
            e?.postToPid(getpid())
        }
    }
}

enum SelfTestAX {
    struct Report { var total = 0; var unnamed: [String] = []; var named: [String] = []; var mixed: [String] = [] }
    static func attr(_ e: AXUIElement, _ k: String) -> String? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, k as CFString, &v) == .success else { return nil }
        if let s = v as? String { return s }
        return nil
    }
    static func audit() -> Report {
        var r = Report()
        let app = AXUIElementCreateApplication(getpid())
        func walk(_ e: AXUIElement, _ depth: Int) {
            guard depth < 40 else { return }
            let role = attr(e, kAXRoleAttribute) ?? ""
            if ["AXButton", "AXMenuButton", "AXPopUpButton", "AXCheckBox", "AXRadioButton"].contains(role) {
                // VoiceOver 没有标题时会读里面的文字
                func texts(_ x: AXUIElement, _ d: Int) -> [String] {
                    guard d < 6 else { return [] }
                    var out: [String] = []
                    if attr(x, kAXRoleAttribute) == "AXStaticText" { var v: CFTypeRef?; if AXUIElementCopyAttributeValue(x, kAXValueAttribute as CFString, &v) == .success, let t = v as? String { out.append(t) } }
                    var kids: CFTypeRef?
                    if AXUIElementCopyAttributeValue(x, kAXChildrenAttribute as CFString, &kids) == .success, let arr = kids as? [AXUIElement] { for k in arr { out += texts(k, d + 1) } }
                    return out
                }
                var titleEl: CFTypeRef?
                var linked: String?
                if AXUIElementCopyAttributeValue(e, kAXTitleUIElementAttribute as CFString, &titleEl) == .success, let t = titleEl {
                    linked = texts(t as! AXUIElement, 0).joined(separator: " ")
                }
                let name = ([attr(e, kAXTitleAttribute), attr(e, kAXDescriptionAttribute), linked].compactMap { $0 } + [texts(e, 0).joined(separator: " ")]).filter { !$0.isEmpty }.first
                let help = attr(e, kAXHelpAttribute) ?? ""
                let sub = attr(e, kAXSubroleAttribute) ?? ""
                // 窗口的红黄绿按钮系统自己会读
                if !sub.contains("CloseButton") && !sub.contains("MinimizeButton") && !sub.contains("ZoomButton") && !sub.contains("FullScreenButton")
                    && !sub.contains("Increment") && !sub.contains("Decrement") {   // 滚动条的箭头, 系统自己处理
                    r.total += 1
                    // An icon's own name gets in the way of the name that was given to its menu.
                    if role == "AXMenuButton", let title = attr(e, kAXTitleAttribute), let own = attr(e, kAXDescriptionAttribute),
                       !title.isEmpty, !own.isEmpty, title != own { r.mixed.append("\(title) / \(own)") }
                    if let name, !name.contains(".") || name.contains(" ") { r.named.append("\(role) \(name)") }
                    else {
                        var pos: CFTypeRef?; var pt = CGPoint.zero
                        if AXUIElementCopyAttributeValue(e, kAXPositionAttribute as CFString, &pos) == .success { AXValueGetValue(pos as! AXValue, .cgPoint, &pt) }
                        var kids: CFTypeRef?; var kr: [String] = []
                        if AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &kids) == .success, let arr = kids as? [AXUIElement] { kr = arr.map { attr($0, kAXRoleAttribute) ?? "?" } }
                        r.unnamed.append("\(role) sub=\(sub) id=\(attr(e, kAXIdentifierAttribute) ?? "-") at=\(Int(pt.x)),\(Int(pt.y)) kids=\(kr) help=\(help)")
                    }
                }
            }
            var kids: CFTypeRef?
            if AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &kids) == .success, let arr = kids as? [AXUIElement] {
                for k in arr { walk(k, depth + 1) }
            }
        }
        walk(app, 0)
        return r
    }
}

extension AppDelegate {
    /// 自测: 模拟一台什么都没装的 Mac (不影响真实文件, 只影响检测结果)
    func applySelfTestFlags() {
        let args = CommandLine.arguments
        if args.contains("--sim-fresh") {
            LocalEngine.simulateMissing = true
            ComfyEngine.simulateMissing = true
            PythonRuntime.simulateMissing = true
        }
        if args.contains("--prefer-managed-comfy") { ComfyEngine.preferManaged = true }
        if args.contains("--no-exiftool") { Exporter.simulateNoExiftool = true }
    }

    /// 开发自测:
    ///   ToolulaAI --snapshot out.png [--section chat|photo|automation|models] [--chat "消息" [--auto-approve]]
    ///             [--ai 风格] [--split] [--export 文件夹] 照片...
    func runSelfTestIfRequested() {
        let args = CommandLine.arguments
        if let j = args.firstIndex(of: "--calib-batch"), j + 1 < args.count {
            runCalibrationBatch(URL(fileURLWithPath: args[j + 1]))
            exit(0)
        }
        guard let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count else { return }
        func val(_ flag: String) -> String? {
            guard let j = args.firstIndex(of: flag), j + 1 < args.count else { return nil }
            return args[j + 1]
        }
        let out = URL(fileURLWithPath: args[i + 1])
        if let r = val("--sim-ram").flatMap(Double.init) { Recommender.simulatedRAM = r }
        if args.contains("--sim-intel") { Recommender.simulateIntel = true }
        if args.contains("--demo-mac") { SystemInfo.demoMac = true; Recommender.simulatedRAM = 128 }
        let values = Set(["--snapshot", "--section", "--chat", "--ai", "--export", "--download", "--gh-import", "--sim-ram", "--settings", "--export-side", "--video", "--video-model", "--video-seconds", "--comfy-warmup", "--dump-prompt", "--bench", "--setup-install", "--setup-model", "--chat-model", "--image", "--image-model", "--local", "--show-mask", "--erase", "--brush", "--link", "--diagnostics", "--quick", "--hotkey-test", "--keys", "--palette-query", "--doc-test", "--doc-ask", "--queue-test", "--assist-test", "--use-chat-model", "--doc-model", "--broker-model", "--portrait", "--portrait-masks", "--angle", "--hdr", "--image-aspect"].compactMap(val))
        let files = args.dropFirst().filter { !values.contains($0) && !$0.hasPrefix("--")
            && Renderer.imageExtensions.contains(($0 as NSString).pathExtension.lowercased()) }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            guard let store = self.store, let chat = self.chat, let app = self.app else { return }
            if let s = val("--section"), let sec = AppSection.allCases.first(where: { "\($0)" == s }) { app.section = sec }
            if args.contains("--git-test") || args.contains("--github-test"),
               let home = ProcessInfo.processInfo.environment["TOOLULA_TEST_HOME"], !home.isEmpty {
                let wb = WorkbenchState.shared
                app.section = .workspace
                wb.showSidebar = true
                wb.showInspector = true
                wb.addProject(path: home + "/PhotoShelf", kind: .git)
                wb.openInspector(.changes)
                if args.contains("--github-test") {
                    wb.openGitHub()
                    try? await Task.sleep(for: .seconds(1))
                } else { wb.openDiffTab(path: "Sources/PhotoIndex.swift") }
            }
            if args.contains("--preview-test"),
               let home = ProcessInfo.processInfo.environment["TOOLULA_TEST_HOME"], !home.isEmpty,
               let filename = val("--preview-test"), ["Notes.md","Guide.pdf","Icon.png"].contains(filename) {
                let wb = WorkbenchState.shared
                app.section = .workspace
                wb.showSidebar = true
                wb.showInspector = true
                wb.addProject(path: home + "/PhotoShelf", kind: .folder)
                wb.openInspector(.files)
                wb.openFileTab(path: filename)
                try? await Task.sleep(for: .seconds(1.5))
            }
            if args.contains("--bot-memory-test") || args.contains("--bot-delegation-test") || args.contains("--github-trigger-test") || args.contains("--chat-trigger-test") || args.contains("--pod-test"),
               let home = ProcessInfo.processInfo.environment["TOOLULA_TEST_HOME"], !home.isEmpty {
                let wb = WorkbenchState.shared
                app.section = .workspace
                wb.showSidebar = true
                wb.showInspector = false
                wb.addProject(path: home + "/PhotoShelf", kind: .folder)
                BotOrchestrator.shared.reload()
                wb.board = .team(.bots)
                try? await Task.sleep(for: .seconds(1))
            }
            if args.contains("--team-test"),
               let home = ProcessInfo.processInfo.environment["TOOLULA_TEST_HOME"], !home.isEmpty,
               let db = CoreBridge.shared.database {
                let wb = WorkbenchState.shared
                wb.showSidebar = true
                wb.showInspector = false
                wb.addProject(path: home + "/PhotoShelf", kind: .folder)
                if args.contains("--team-fixture") {
                    WorkflowCenter.shared.start()
                    let core = Positions(store: db)
                    let job = Position.marketing(wb)
                    _ = try? core.save(job)
                    _ = try? core.assign(job.id, title: "整理下周发布计划")
                    _ = try? core.save(Position.engineer(wb))
                    _ = try? core.save(Position.support(wb))
                    if args.contains("--workflow-plain") {
                        AgentToolHost.shared.start()
                        // On duty without media tools. Only the first one is due today; this copy has no clock for shifts.
                        for var job in (try? core.all()) ?? [] {
                            let first = job.id == (try? core.all())?.first?.id
                            job.makesMedia = false
                            job.active = true
                            job.weekdays = Set(1...7)
                            job.minute = first ? 0 : 1439
                            _ = try? core.save(job)
                            if first { _ = try? db.db.run("UPDATE positions SET data=json_set(data,'$.activatedAt',0) WHERE id=?", [.text(job.id)]) }
                        }
                    }
                    try? db.upsertBot(BotRecord(name: "代码审查 Bot", role: "Reviewer", preamble: "检查新 PR 的改动"))
                    try? db.upsertBot(BotRecord(name: "邮件摘要 Bot", role: "Reader", preamble: "汇总未读邮件", scheduleKind: .cron))
                    _ = try? db.db.run("""
                        INSERT INTO position_proposals(position_id,channel,title,body,reason,status,created_at)
                        VALUES (?,'test','本周发布计划待审','draft','等待确认','pending',?)
                        """, [.text(job.id), .double(Date().timeIntervalSince1970)])
                }
                PositionCenter.shared.reload()
                BotOrchestrator.shared.reload()
                if args.contains("--workflow-resume") { AgentToolHost.shared.start(); WorkflowCenter.shared.start() }
                // Two jobs and a Bot with the real Claude CLI. Costs a little.
                if args.contains("--workflow-live"), let db = CoreBridge.shared.database, let project = wb.projects.first {
                    var bot = BotRecord(name: "文档 Bot", role: "Writer", preamble: "你维护这个项目的文档。", projectId: project.id,
                                        runner: .claudeCode, workspaceMode: .mainCheckout, autoApprove: true)
                    bot.editsFiles = true
                    try? db.upsertBot(bot)
                    BotOrchestrator.shared.reload()
                    let jobs = PositionCenter.shared.positions, worker = jobs[0].id
                    let write = TeamStep(member: "task-" + worker, task: "写一份三行的中文介绍，主题是照片整理软件 PhotoShelf，保存为 intro.md，并把这个文件交出来")
                    let translate = TeamStep(member: "bot-" + bot.id, task: "把前面交来的 intro.md 译成英文，在项目里存为 README.md，并把它交出来", handoff: true)
                    let roster = TeamMember.roster(jobs, BotOrchestrator.shared.bots)
                    // With --workflow-idle the work is handed over by hand.
                    if args.contains("--workflow-idle") { WorkflowCenter.shared.start() }
                    else { do { try WorkflowCenter.shared.launch("LIVE", steps: [write, translate], roster: roster); WorkflowCenter.shared.start() } catch { NSLog("live: \(error)") } }
                }
                if args.contains("--workflow-fixture") {
                    let roster = TeamMember.roster(PositionCenter.shared.positions, BotOrchestrator.shared.bots)
                    let steps: [TeamStep] = roster.prefix(2).map { m in TeamStep(member: m.id, task: "CHECKED", criteria: "price", checker: roster[2].id, handoff: args.contains("--workflow-files")) }
                    if args.contains("--workflow-branches") {
                        var fan = [0, 1, 2, 0].enumerated().map { i, m in TeamStep(member: roster[m].id, task: "STEP-\(i + 1)") }
                        fan[2].after = [fan[0].id]
                        fan[3].after = [fan[1].id, fan[2].id]
                        try? WorkflowCenter.shared.launch("FAN", steps: fan, roster: roster)
                    } else {
                    try? WorkflowCenter.shared.launch("AUTO", steps: steps, roster: roster)
                    }
                }
                app.openTeam()
                if args.contains("--team-tasks") { app.openTasks() }
                if args.contains("--team-jobs") { app.openTeam(.positions) }
                if args.contains("--team-bots") { app.openTeam(.bots) }
                if args.contains("--team-detail"), let job = PositionCenter.shared.positions.first {
                    PositionCenter.shared.selected = job.id
                    wb.board = .member(.job(job.id))
                }
                if args.contains("--team-narrow") {
                    NSApp.windows.first { $0.identifier?.rawValue.contains("main") == true }?.setContentSize(NSSize(width: 885, height: 710))
                }
                try? await Task.sleep(for: .seconds(1))
            }
            if args.contains("--positions-test"),
               let home = ProcessInfo.processInfo.environment["TOOLULA_TEST_HOME"], !home.isEmpty {
                let wb = WorkbenchState.shared
                app.section = .workspace
                wb.showSidebar = true
                wb.showInspector = false
                PositionCenter.shared.reload()
                wb.board = .team(.positions)
                try? await Task.sleep(for: .seconds(1))
            }
            if args.contains("--design-test"),
               let home = ProcessInfo.processInfo.environment["TOOLULA_TEST_HOME"], !home.isEmpty {
                let wb = WorkbenchState.shared
                app.section = .workspace
                wb.showSidebar = true
                wb.showInspector = false
                wb.addProject(path: home + "/PhotoShelf", kind: .folder)
                wb.openBrowserTab(url: "https://example.invalid/")
                try? await Task.sleep(for: .seconds(3))
            }
            if args.contains("--linear-test"),
               let home = ProcessInfo.processInfo.environment["TOOLULA_TEST_HOME"], !home.isEmpty {
                let wb = WorkbenchState.shared
                app.section = .workspace
                wb.showSidebar = true
                wb.showInspector = false
                wb.addProject(path: home + "/PhotoShelf", kind: .folder)
                if let i = args.firstIndex(of: "--task-source"), i + 1 < args.count { UserDefaults.standard.set(args[i + 1], forKey: "tasks.source") }
                wb.openTasks()
                try? await Task.sleep(for: .seconds(1))
                if args.contains("--linear-draft"), let tree = wb.selectedWorktree,
                   let issue = TaskInbox.of(.linear).page?.issues.first {
                    wb.openTaskDraft(issue, provider: .codex, tree: tree, leaf: wb.activeLayout.firstLeafId)
                }
            }
            if args.contains("--terminal-test"),
               let home = ProcessInfo.processInfo.environment["TOOLULA_TEST_HOME"], !home.isEmpty {
                let wb = WorkbenchState.shared
                let folder = home + "/PhotoShelf"
                app.section = .workspace
                wb.showSidebar = true
                wb.showInspector = true
                wb.addProject(path: folder, kind: .folder)
                let script = #"""
                printf '\033[1;36mPhotoShelf\033[0m  \033[2m~/PhotoShelf\033[0m\n\n'
                printf '\033[32m❯\033[0m  swift test --filter PhotoIndexTests\n'
                printf '\033[2mBuilding for debugging…\033[0m\n'
                printf 'Index  20%%\r\033[2KIndex  \033[36m100%%\033[0m   1,280 张照片\n\n'
                printf '\033[?1049h\033[2Jalternate\033[?1049l'
                printf '\033[32m✓\033[0m  Import metadata           0.14 s\n'
                printf '\033[32m✓\033[0m  Find duplicate photos     0.08 s\n'
                printf '\033[32m✓\033[0m  Search by tag             0.02 s\n\n'
                printf '\033[1;32m3 tests passed\033[0m  \033[2m·  0.24 s\033[0m\n\n\033[32m❯\033[0m  '
                read -r line
                """#
                if let tree = wb.selectedWorktree,
                   let session = try? TerminalManager.shared.createSession(worktreeId: tree.id, workDir: folder,
                       title: "zsh", shell: "/bin/zsh", arguments: ["-f", "-c", script]) {
                    wb.openTab(WorkspaceTab(title: "zsh", kind: .terminal(handle: session.handle)))
                }
                if args.contains("--accounts-test"), let db = CoreBridge.shared.database,
                   let window = NSApp.windows.first(where: { $0.isVisible && $0.sheetParent == nil }) {
                    for (label, kind, depleted) in [("Studio", "api", 0), ("Personal", "login", 0), ("Archive", "api", 1)] {
                        try? db.db.run("INSERT OR IGNORE INTO claude_accounts(id,label,kind,depleted) VALUES (?,?,?,?)",
                                       [.text(UUID().uuidString), .text(label), .text(kind), .int(Int64(depleted))])
                    }
                    var policy = ClaudeRouting()
                    policy.automatic = true
                    policy.managed = true
                    try? ClaudeAccounts(db).save(policy)
                    let sheet = NSWindow(contentViewController: NSHostingController(rootView:
                        ClaudeAccountsView(expanded: .constant(.claude)).frame(width: 580, height: 460)))
                    window.beginSheet(sheet, completionHandler: nil)
                }
            }
            if args.contains("--editor-test"),
               let home = ProcessInfo.processInfo.environment["TOOLULA_TEST_HOME"], !home.isEmpty {
                let wb = WorkbenchState.shared
                let folder = home + "/PhotoShelf"
                app.section = .workspace
                wb.showSidebar = true
                wb.showInspector = true
                wb.addProject(path: folder, kind: .folder)
                wb.openFileTab(path: "README.md")
                wb.openFileTab(path: "Sources/PhotoIndex.swift", line: 12)
                wb.openInspector(.files)
                if let tab = wb.focusedLeaf.activeTabId, let tree = wb.selectedWorktree {
                    let editor = EditorRegistry.shared.editor(tab: tab, tree: tree.id,
                        root: URL(fileURLWithPath: tree.path), path: "Sources/PhotoIndex.swift")
                    for _ in 0..<50 {
                        if editor.file != nil && editor.view.window != nil { break }
                        try? await Task.sleep(for: .milliseconds(100))
                    }
                    try? await Task.sleep(for: .milliseconds(250))
                    let range = (editor.view.string as NSString).range(of: "photos.filter { seen.insert($0.id).inserted }")
                    if range.location != NSNotFound {
                        editor.view.window?.makeFirstResponder(editor.view)
                        editor.view.setSelectedRange(range)
                        if args.contains("--editor-agent"), let snippet = editor.snippet {
                            wb.openAgent(.codex, draft: snippet)
                        }
                    }
                }
            }
            if args.contains("--fleet-plan-test"),
               let home = ProcessInfo.processInfo.environment["TOOLULA_TEST_HOME"], !home.isEmpty,
               (args.contains("--project-acceptance") ? NativeAgent.claude.executable == home + "/bin/claude" :
                NativeAgent.codex.executable == home + "/bin/codex"),
               let db = CoreBridge.shared.database {
                let runner: NativeAgent = args.contains("--project-acceptance") ? .claude : .codex
                let wb = WorkbenchState.shared
                let repo = home + "/PhotoShelf"
                app.section = .workspace
                wb.showSidebar = true
                wb.showInspector = false
                wb.addProject(path: repo, kind: .git)
                do {
                    if let tree = try db.worktree(path: repo) {
                        wb.selectedWorktreeId = tree.id
                        if args.contains("--generate-plan"), let provider = ModelManager.shared.providers.first,
                           URL(string: provider.baseURL)?.host == "127.0.0.1" {
                            let goal = args.contains("--live-model-test")
                                ? try String(contentsOfFile: repo + "/README.md", encoding: .utf8)
                                : "开发图片管理系统，支持浏览、搜索和重复图片检测，补齐测试并优化性能。"
                            var plan = try await FleetSupervisor.propose(
                                goal: goal,
                                model: "cloud:\(provider.id.uuidString)/planner", parentId: tree.id, provider: runner)
                            if args.contains("--verify-plan") {
                                plan.budget = FleetBudget(tokens: 100000, usd: 1, usdPerMillion: 5)
                                plan.checks?.test = .python
                                plan.checks?.review = true
                                plan.checks?.repair = true
                            }
                            try db.saveDraft(plan, replacing: nil)
                        }
                        if args.contains("--launch-plan"),
                           let plan = try db.fleetPlan(parentId: tree.id) ?? db.listFleetRuns().first.flatMap({ try db.fleetPlan(runId: $0.id) }),
                           plan.provider == runner, plan.parentId == tree.id {
                            let ready = plan.ready(try db.listFleetWorkers(runId: plan.id))
                            _ = await FleetOrchestrator.shared.launch(plan, tasks: ready.map(\.id))
                        }
                    }
                    if args.contains("--verify-plan") && !args.contains("--generate-plan") {
                        let fleet = FleetOrchestrator.shared
                        for _ in 0..<(args.contains("--live-model-test") ? 800 : 45) {
                            fleet.reload()
                            await fleet.reviewPending()
                            let checks = try db.latestChecks()
                            if !checks.isEmpty && checks.count == fleet.workers.count && checks.values.allSatisfy({ ![.queued,.testing,.awaitingReview,.reviewing,.repairing].contains($0.state) }) { break }
                            try await Task.sleep(for: .milliseconds(300))
                        }
                        fleet.reload()
                    }
                } catch { print(error.localizedDescription) }
                wb.board = .fleet
            }
            // The lifecycle test supplies a private checkout and a local, scripted Codex executable.
            if args.contains("--agent-runtime-test"),
               let home = ProcessInfo.processInfo.environment["TOOLULA_TEST_HOME"], !home.isEmpty,
               NativeAgent.codex.executable == home + "/bin/codex" {
                let wb = WorkbenchState.shared
                let folder = home + "/RuntimeDemo"
                app.section = .workspace
                wb.showSidebar = true
                wb.showInspector = true
                wb.addProject(path: folder, kind: .folder)
                if let wt = wb.selectedWorktree, wt.path == URL(fileURLWithPath: folder).standardizedFileURL.path, let db = CoreBridge.shared.database {
                    let session = AgentSession(worktreeId: wt.id, provider: .codex)
                    try? db.saveAgentSession(session)
                    wb.openAgent(.codex, id: session.id)
                    if let controller = try? AgentWorkspace.shared.controller(id: session.id, worktree: wt) {
                        controller.draft = "检查图片索引的数据库迁移，执行回归测试并汇总结果。"
                        controller.send()
                    }
                }
                try? await Task.sleep(for: .seconds(1.6))
            }
            if args.contains("--task-hub-test"),
               let home = ProcessInfo.processInfo.environment["TOOLULA_TEST_HOME"], !home.isEmpty,
               let db = CoreBridge.shared.database {
                let wb = WorkbenchState.shared
                app.section = .workspace
                wb.showSidebar = !args.contains("--task-hub-monitor") && !args.contains("--task-hub-batch")
                wb.addProject(path: home + "/PhotoShelf", kind: .folder)
                if let tree = wb.selectedWorktree {
                    let runtime = AgentRuntime(store: db)
                    let approval = AgentSession(worktreeId: tree.id, provider: .claude)
                    _ = try? runtime.submit(approval, prompt: "优化重复图片哈希检测", requireApproval: true)
                    var paused = AgentSession(worktreeId: tree.id, provider: .claude)
                    let entry = AgentEntry(.user, "修复导入缩略图缓存")
                    paused.entries.append(entry)
                    paused.busy = true
                    try? db.db.transaction {
                        try db.saveAgentSession(paused)
                        try db.db.run("INSERT INTO agent_turns(session_id,turn_id,waiting_credit) VALUES(?,?,1)",
                                      [.text(paused.id.uuidString), .text(entry.id.uuidString)])
                    }
                    var running = AgentSession(worktreeId: tree.id, provider: .claude)
                    let runEntry = AgentEntry(.user, "补齐 SQLite 索引回归测试")
                    running.entries.append(runEntry)
                    var turn = AgentTurn()
                    let lines = [
                        #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"a","name":"Agent","input":{"description":"验证旧库升级与索引查询"}}]}}"#,
                        #"{"type":"assistant","parent_tool_use_id":"a","message":{"id":"m1","usage":{"input_tokens":1200,"output_tokens":80},"content":[{"type":"tool_use","id":"b","name":"Read","input":{"file_path":"Tests/IndexTests.swift"}}]}}"#,
                        #"{"type":"user","parent_tool_use_id":"a","message":{"content":[{"type":"tool_result","tool_use_id":"b","content":"IndexTests"}]}}"#,
                        #"{"type":"assistant","parent_tool_use_id":"a","message":{"id":"m2","usage":{"input_tokens":340,"output_tokens":50},"content":[{"type":"tool_use","id":"c","name":"Bash","input":{"command":"swift test --filter IndexTests"}}]}}"#,
                        #"{"type":"user","parent_tool_use_id":"a","message":{"content":[{"type":"tool_result","tool_use_id":"c","is_error":true,"content":"no such column: hash"}]}}"#,
                        #"{"type":"assistant","message":{"content":[{"type":"text","text":"旧库升级测试失败，正在检查迁移脚本。"}]}}"#
                    ]
                    for line in lines {
                        for event in NativeAgent.claude.events(line: Data(line.utf8)) { try? turn.apply(event, to: &running) }
                    }
                    running.busy = true
                    try? db.db.transaction {
                        try db.saveAgentSession(running)
                        try db.db.run("INSERT INTO agent_turns(session_id,turn_id,owner_pid) VALUES(?,?,?)",
                                      [.text(running.id.uuidString), .text(runEntry.id.uuidString), .int(Int64(getpid()))])
                    }
                    let proposalJSON = #"""
                    {"title":"图片管理系统","suggestedTokens":60000,"tasks":[
                      {"id":1,"role":"图库界面","task":"实现缩略图网格与搜索","acceptance":"键盘可浏览","dependsOn":[]},
                      {"id":2,"role":"图片索引","task":"按内容哈希去重","acceptance":"重复导入仅一条记录","dependsOn":[]},
                      {"id":3,"role":"集成验收","task":"联调搜索与去重","acceptance":"测试全部通过","dependsOn":[1,2]}
                    ]}
                    """#
                    if let proposal = try? FleetProposal.parse(proposalJSON) {
                        var plan = FleetPlan(parentId: tree.id, goal: "开发图片管理系统", model: "local", proposal: proposal, provider: .codex, autoAdvance: true)
                        plan.setBackupChain([.claude, .gemini])
                        try? db.saveDraft(plan, replacing: nil)
                        let run = FleetRunRecord(id: plan.id, title: proposal.title, prompt: plan.goal, projectId: tree.projectId, parentWorktreeId: tree.id, strategy: .parallelTasks, status: .needsReview)
                        try? db.upsertFleetRun(run)
                        try? db.db.run("UPDATE fleet_plans SET run_id=id WHERE id=?", [.text(plan.id)])
                        let w1 = FleetWorkerRecord(id: plan.workerId(1), runId: run.id, name: "ui", role: "图库界面", runner: .codex, worktreeId: tree.id, branch: "fleet/ui", status: .merged, summary: "网格搜索已采用内容哈希索引接口，并补齐键盘导航测试。", changedFileCount: 4, additions: 112, deletions: 18)
                        let w2 = FleetWorkerRecord(id: plan.workerId(2), runId: run.id, name: "index", role: "图片索引", runner: .gemini, worktreeId: tree.id, branch: "fleet/index", status: .failed, summary: "旧库升级缺少哈希字段")
                        try? db.upsertFleetWorker(w1)
                        try? db.upsertFleetWorker(w2)
                        if args.contains("--task-hub-monitor") {
                            try? db.db.run("INSERT INTO fleet_usage(worker_id,request_id,review,payload) VALUES(?,?,0,?)",
                                           [.text(w1.id), .text("sample"), .text(#"{"tokens":8240,"estimated":false,"reportedUSD":0.042}"#)])
                        }
                        try? db.db.run("INSERT INTO fleet_receipts(worker_id,head,summary) VALUES(?,?,?)",
                                       [.text(w1.id), .text("8d68064d1b59c834910b6b96cdacc5cc2d6b7b87"),
                                        .text("图片去重统一使用 SHA-256 内容哈希。\n移动或重命名后仍保持单条记录。")])
                        let now = Date().timeIntervalSince1970
                        try? db.db.run("""
                            INSERT INTO fleet_recoveries(worker_id,hop,source_session,source_turn,source_provider,target,reason,error,created_at)
                            VALUES(?,1,?,'t1','codex','claude','quota','请先安装并登录所选的命令行 Agent。',?)
                            """, [.text(w2.id), .text(UUID().uuidString), .double(now - 90)])
                        try? db.db.run("""
                            INSERT INTO fleet_recoveries(worker_id,hop,source_session,source_turn,source_provider,target,reason,successor,successor_turn,created_at)
                            VALUES(?,2,?,'t1','codex','gemini','quota',?,'t2',?)
                            """, [.text(w2.id), .text(UUID().uuidString), .text(UUID().uuidString), .double(now - 60)])
                    }
                    wb.reload()
                    FleetOrchestrator.shared.reload()
                }
                try? await Task.sleep(for: .milliseconds(800))
                wb.board = .tasks
            }
            if args.contains("--task-search-test"),
               let home = ProcessInfo.processInfo.environment["TOOLULA_TEST_HOME"], !home.isEmpty,
               let db = CoreBridge.shared.database {
                let wb = WorkbenchState.shared
                app.section = .workspace
                wb.showSidebar = true
                wb.addProject(path: home + "/PhotoShelf", kind: .folder)
                if let tree = wb.selectedWorktree {
                    let runtime = AgentRuntime(store: db)
                    let session = AgentSession(worktreeId: tree.id, provider: .claude)
                    _ = try? runtime.submit(session, prompt: "为照片图库增加增量索引", requireApproval: true)
                    let idle = AgentSession(worktreeId: tree.id, provider: .codex)
                    if let queued = try? runtime.submit(idle, prompt: "检查图片导入性能", requireApproval: true) {
                        try? runtime.cancel(queued.id)
                    }
                    // Publish an inert credit wait atomically, with managed routing disabled in the fixture.
                    try? db.db.transaction {
                        var paused = AgentSession(worktreeId: tree.id, provider: .claude)
                        let entry = AgentEntry(.user, "修复重复导入时的缩略图缓存")
                        paused.entries.append(entry)
                        paused.busy = true
                        try db.saveAgentSession(paused)
                        try db.db.run("INSERT INTO agent_turns(session_id,turn_id,waiting_credit) VALUES(?,?,1)",
                                      [.text(paused.id.uuidString), .text(entry.id.uuidString)])
                    }
                    try? await Task.sleep(for: .seconds(1.3))
                    if !args.contains("--open-requests") {
                        app.taskSearch = true
                        app.showPalette = true
                    }
                }
            }
            if args.contains("--open-requests") { app.showRequests = true }
            if args.contains("--needs-you-test"),
               let home = ProcessInfo.processInfo.environment["TOOLULA_TEST_HOME"], !home.isEmpty,
               NativeAgent.codex.executable == home + "/bin/codex" {
                // Inert examples exercise the same continuation queue as real tool calls.
                for (title, tool, summary) in [
                    ("图片索引", "shell", "swift test --filter ImageIndexTests"),
                    ("数据库迁移", "write_file", "写入 Migrations/003_add_thumbnail_index.sql")
                ] {
                    let conversation = Conversation(title: title, model: "test", workDir: "~/RuntimeDemo")
                    chat.conversations.append(conversation)
                    let call = ToolCall(id: UUID().uuidString, name: tool, arguments: "{}")
                    Task { _ = await chat.askApproval(conversation.id, call, summary) }
                }
                app.showRequests = true
            }
            if args.contains("--orchestration-test") { await OrchestrationSelfTest.run(out: out) }
            if args.contains("--issue-mention-test") { await StartSelfTest.issues(out: out) }
            if args.contains("--start-test") { await StartSelfTest.run(out: out) }
            if args.contains("--conversation-shots") { await ConversationSelfTest.shots(out: out) }
            if args.contains("--chat-tools-test") { await ChatToolsSelfTest.run(out: out, real: args.contains("--real")) }
            if args.contains("--polish-shots") { await ConversationSelfTest.polish(out: out) }
            if args.contains("--engineer-shots") { await ConversationSelfTest.engineer(out: out) }
            if args.contains("--support-shots") { await ConversationSelfTest.support(out: out) }
            if args.contains("--phone-test") { await PhoneSelfTest.run(out: out) }
            if args.contains("--remote-workspace-test") { await PhoneSelfTest.runWorkspace(out: out) }
            if args.contains("--simulator-test") { await SimulatorSelfTest.run(out: out) }
            if args.contains("--bots-test") { await BotsSelfTest.run(out: out) }
            if args.contains("--feishu-test") { await FeishuSelfTest.run(out: out) }
            if args.contains("--team-pictures") { await TeamSelfTest.run(workbench: WorkbenchState.shared, app: app, out: out) }
            if args.contains("--office-test") { await OfficeSelfTest.run(out: out) }
            if args.contains("--updates-test") { await UpdatesSelfTest.run(out: out, app: app) }
            if args.contains("--usage-test") { await UsageSelfTest.run(out: out, app: app) }
            if args.contains("--files-test") { await FilesSelfTest.run(out: out) }
            if args.contains("--agents-test") { await AgentsSelfTest.run(out: out, app: app) }
            if args.contains("--workspace-test") { await WorkspaceSelfTest.run(out: out) }
            if args.contains("--pane-transfer-test"),
               let home = ProcessInfo.processInfo.environment["TOOLULA_TEST_HOME"], !home.isEmpty,
               let db = CoreBridge.shared.database {
                let wb = WorkbenchState.shared
                app.section = .workspace
                wb.showSidebar = false
                wb.showInspector = false
                wb.addProject(path: home + "/PhotoShelf", kind: .folder)
                if let tree = wb.selectedWorktree,
                   URL(fileURLWithPath: tree.path).resolvingSymlinksInPath() == URL(fileURLWithPath: home + "/PhotoShelf").resolvingSymlinksInPath() {
                    let first = wb.activeLayout.firstLeafId
                    let a = WorkspaceTab(title: "Catalog.swift", kind: .file(path: "Catalog.swift", line: nil))
                    let b = WorkspaceTab(title: "Gallery.swift", kind: .file(path: "Gallery.swift", line: nil))
                    let c = WorkspaceTab(title: "Tests.swift", kind: .file(path: "Tests.swift", line: nil))
                    for tab in [a,b,c] { wb.openTab(tab, inLeaf: first) }
                    try? await Task.sleep(for: .milliseconds(500))
                    let initial = Set(NSApp.windows.filter(\.isVisible).map(\.windowNumber))
                    let ref = WorkspaceDrag(tree: tree.id, leaf: first, tab: b.id)
                    let detached = wb.moveTab(ref, to: first, edge: .center, detach: true)
                    try? await Task.sleep(for: .milliseconds(900))
                    let opened = NSApp.windows.contains { $0.isVisible && !initial.contains($0.windowNumber) }
                    if let id = wb.floatingWindows.first,
                       let second = wb.activeLayout.visible(in: id, owners: wb.paneWindows)?.firstLeafId {
                        let cross = wb.moveTab(WorkspaceDrag(tree: tree.id, leaf: first, tab: c.id), to: second, edge: .bottom)
                        let third = wb.focusedLeaf.id
                        let saved = (try? db.loadLayout(forWorktreeId: tree.id)) == wb.activeLayout
                        wb.restorePanes(tree.id)
                        let restored = wb.paneWindows[third] == id && wb.focusedLeafId == third
                        let returned = wb.moveTab(WorkspaceDrag(tree: tree.id, leaf: third, tab: c.id), to: first, edge: .right)
                        let back = wb.moveTab(WorkspaceDrag(tree: tree.id, leaf: second, tab: b.id), to: first, edge: .bottom)
                        try? await Task.sleep(for: .seconds(1))
                        let closed = !NSApp.windows.contains { $0.isVisible && !initial.contains($0.windowNumber) }
                        let flags = [detached, opened, cross, saved, restored, returned, back, closed, wb.floatingWindows.isEmpty, wb.mainLayout.paneIDs.count == 3]
                        try? String(describing: flags).write(to: out.appendingPathExtension("flags"), atomically: true, encoding: .utf8)
                    }
                }
            }
            if args.contains("--composer-test") { await ComposerSelfTest.run(out: out, real: args.contains("--real")) }
            if args.contains("--speed-test") { await SpeedSelfTest.run(out: out) }
            if args.contains("--conversation-test") { await ConversationSelfTest.run(out: out) }
            if args.contains("--orchestration-shots") { await OrchestrationSelfTest.shots(out: out) }
            // README pictures: the newest saved session of an isolated test home.
            if args.contains("--open-latest-agent"),
               !(ProcessInfo.processInfo.environment["TOOLULA_TEST_HOME"] ?? "").isEmpty {
                let wb = WorkbenchState.shared
                app.section = .workspace
                wb.showSidebar = true
                wb.showInspector = args.contains("--with-inspector")
                if !wb.worktrees.contains(where: { $0.path.hasSuffix("/PhotoShelf") }),
                   let home = ProcessInfo.processInfo.environment["TOOLULA_TEST_HOME"] { wb.addProject(path: home + "/PhotoShelf", kind: .git) }
                if let tree = wb.worktrees.first(where: { $0.path.hasSuffix("/PhotoShelf") }) {
                    wb.selectedWorktreeId = tree.id
                    if let item = try? CoreBridge.shared.database?.agentHistory(worktreeId: tree.id).first { wb.openAgent(item.provider, id: item.id) }
                    else {
                        for _ in 0..<50 where wb.localSessions(for: tree).isEmpty { try? await Task.sleep(for: .milliseconds(100)) }
                        if let item = wb.localSessions(for: tree).first { await wb.openLocalSession(item, from: tree) }
                    }
                }
            }
            if args.contains("--demo-workbench") {
                app.section = .workspace
                let wb = WorkbenchState.shared
                let demoBase = FileManager.default.temporaryDirectory.appendingPathComponent("toolula-demo-\(UUID().uuidString.prefix(6))", isDirectory: true)
                let demoRepo = demoBase.appendingPathComponent("ToolulaAI", isDirectory: true)
                let demoPhotos = demoBase.appendingPathComponent("TokyoTrip", isDirectory: true)
                try? FileManager.default.createDirectory(at: demoRepo, withIntermediateDirectories: true)
                try? FileManager.default.createDirectory(at: demoPhotos, withIntermediateDirectories: true)
                func git(_ a: [String], _ dir: URL) {
                    let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
                    p.arguments = a; p.currentDirectoryURL = dir; try? p.run(); p.waitUntilExit()
                }
                git(["init", "-b", "main"], demoRepo)
                git(["config", "user.email", "demo@toolula.com"], demoRepo)
                git(["config", "user.name", "Toolula"], demoRepo)
                try? Data("# Orkyn\n".utf8).write(to: demoRepo.appendingPathComponent("README.md"))
                try? Data("import SwiftUI\n".utf8).write(to: demoRepo.appendingPathComponent("RootView.swift"))
                git(["add", "."], demoRepo)
                git(["commit", "-m", "init"], demoRepo)
                wb.addProject(path: demoPhotos.path, kind: .folder)
                wb.addProject(path: demoRepo.path, kind: .git)
                if let repoMain = wb.worktrees.first(where: { $0.path == demoRepo.standardizedFileURL.path }) {
                    if let made = try? CoreBridge.shared.workspaces?.createWorktree(name: "feat-pelorus-ui", projectSelector: "id:" + repoMain.projectId, parentSelector: "id:" + repoMain.id) { wb.reload(); wb.selectedWorktreeId = made.id }
                }
                if let wt = wb.selectedWorktree {
                    wb.setWorktreeStatus(wt, status: .working)
                    wb.setWorktreeComment(wt, comment: "Orkyn 三栏工作台联调中")
                    try? Data("# Orkyn\n\nOrkyn Agent Workbench.\n".utf8).write(to: URL(fileURLWithPath: wt.path).appendingPathComponent("README.md"))
                    try? Data("新修图预设：胶片高光柔和，保留肤质纹理。\n".utf8).write(to: URL(fileURLWithPath: wt.path).appendingPathComponent("ORKYN.md"))
                    let heroOnly = args.contains("--demo-hero")
                    var conv = Conversation(model: ModelManager.shared.chatModel)
                    conv.title = heroOnly ? "新会话" : "优化 Orkyn 工作台与多 Agent 协同"
                    conv.workDir = wt.path
                    if !heroOnly {
                        conv.messages = [
                            ChatMessage(role: "user", text: "帮我检查 Phase 2 的终端与工作区测试是否全部通过，并列出变更。"),
                            ChatMessage(role: "assistant", text: "已通过 `ToolulaCore` 的 `TerminalManager`（`openpty`）和 `WorkspaceManager` 完成验证：\n\n1. **测试结果**：`ToolulaCoreTests` 7/7 通过，`ToolulaAITests` 99/99 通过。\n2. **工作区状态**：当前处于 `feat-pelorus-ui` 隔离分支，`README.md` 与 `ORKYN.md` 已记录更新。\n3. 右侧栏可直接点击文件查看 Git Diff，或点击顶部标签切换到终端与内置浏览器。")
                        ]
                    }
                    chat.conversations.insert(conv, at: 0)
                    chat.selected = conv.id
                    chat.save()
                    if let session = try? TerminalManager.shared.createSession(
                        worktreeId: wt.id,
                        workDir: wt.path,
                        title: "zsh",
                        command: "echo 'swift test: 106/106 passed (0 failures)' && sleep 5"
                    ) {
                        if !heroOnly {
                            wb.openTab(WorkspaceTab(title: "zsh", kind: .terminal(handle: session.handle)))
                        }
                    }
                    wb.openExistingChat(conv, chat: chat)
                    if args.contains("--demo-fleet") {
                        _ = FleetOrchestrator.shared.dispatch(
                            title: "并行重构设置面板与测试修复",
                            prompt: "重构设置面板视觉层级，并确保全部 106 项单测 0 失败。",
                            parent: wt,
                            strategy: .raceBranches,
                            specs: [
                                FleetWorkerSpec(role: "方案 A", runner: .pelorusLocal),
                                FleetWorkerSpec(role: "Claude CLI", runner: .claudeCode)
                            ],
                            chat: chat,
                            launchExecution: false
                        )
                        if let firstRun = FleetOrchestrator.shared.runs.first,
                           let firstWorker = FleetOrchestrator.shared.workers(for: firstRun.id).first {
                            FleetOrchestrator.shared.postNeedsYou(
                                runId: firstRun.id,
                                workerId: firstWorker.id,
                                worktreeId: firstWorker.worktreeId,
                                from: firstWorker.role,
                                title: "需要确认自动合并前的格式化脚本执行权限",
                                body: "swiftformat Sources/ && swift test"
                            )
                        }
                        wb.board = .fleet
                        wb.inspectorPanel = nil
                    } else if args.contains("--demo-agent") {
                        var session = AgentSession(worktreeId: wt.id, provider: .codex)
                        session.remoteID = UUID()
                        session.entries = [
                            AgentEntry(.user, "检查当前分支的改动，告诉我提交前还要做什么。"),
                            AgentEntry(.assistant, "我会先核对工作区状态，再检查文档差异。"),
                            AgentEntry(.tool, "git status --short", detail: " M README.md\n?? ORKYN.md", succeeded: true),
                            AgentEntry(.tool, "git diff -- README.md", detail: "+ Orkyn Agent Workbench.", succeeded: true),
                            AgentEntry(.assistant, "README.md 新增了工作台介绍，ORKYN.md 还没有加入版本控制。\n\n提交前请确认 ORKYN.md 里的本地预设是否应该与团队共享。")
                        ]
                        try? CoreBridge.shared.database?.saveAgentSession(session)
                        wb.openAgent(.codex, id: session.id)
                        wb.inspectorPanel = .changes
                    } else if args.contains("--demo-bots") {
                        let proj = wb.projects.first { $0.id == wt.projectId }
                        let guardBot = BotOrchestrator.shared.createBot(
                            name: "NightlyGuard",
                            role: "CI & Diff 巡检官",
                            preamble: "每日早 9 点自动创建隔离 Child Worktree 检查单元测试与编译警告，若有异常则提交到 Needs You 邮箱。",
                            project: proj,
                            worktree: wt,
                            runner: .claudeCode,
                            scheduleKind: .cron,
                            cronExpression: "0 9 * * 1-5",
                            workspaceMode: .isolatedChildWorktree
                        )
                        _ = BotOrchestrator.shared.createBot(
                            name: "RepoSentinel",
                            role: "心跳守护者",
                            preamble: "每 5 分钟巡检仓库状态与后台 Fleet 运行进度，发现阻塞或报错即时告警。",
                            project: proj,
                            worktree: wt,
                            runner: .pelorusLocal,
                            scheduleKind: .heartbeat,
                            workspaceMode: .mainCheckout,
                            heartbeatSeconds: 300
                        )
                        _ = BotOrchestrator.shared.triggerBot(
                            guardBot,
                            reason: "cron",
                            chat: chat,
                            launchExecution: false
                        )
                        wb.board = .team(.bots)
                        wb.inspectorPanel = nil
                    } else if args.contains("--demo-usage") {
                        wb.inspectorPanel = .usage
                        ModelUsageBridge.shared.refresh(force: true)
                    } else {
                        if heroOnly { app.section = .chat }
                        wb.inspectorPanel = heroOnly ? nil : .changes
                    }
                    wb.showSidebar = true
                    wb.showInspector = true
                    wb.refreshRuntimeMetrics()
                }
                try? await Task.sleep(for: .seconds(1.5))
                if args.contains("--demo-usage") {
                    for _ in 0..<25 where ModelUsageBridge.shared.isScanning {
                        try? await Task.sleep(for: .milliseconds(200))
                    }
                }
            }
            var log = ""
            if !files.isEmpty {
                store.add(urls: files.map { URL(fileURLWithPath: $0) })
                try? await Task.sleep(for: .seconds(2))
                store.selection = Set(store.photos.map { $0.id })
                store.viewMode = args.contains("--split") ? .split : .after
            }
            if args.contains("--render-bench"), let item = store.current, let base = item.previewBase {
                // 预览渲染速度: 拖滑块时每一帧要多久 (2000 像素预览, 和界面一样做成 NSImage)
                let r = Renderer.shared
                let settings: Settings = ["Exposure2012": 0.4, "Contrast2012": 20, "Shadows2012": 30, "Vibrance": 15, "LuminanceAdjustmentOrange": 10, "PostCropVignetteAmount": -15]
                var pr = PortraitRetouch()
                for (k, v) in [("smooth", 30.0), ("blemish", 60), ("undereye", 30), ("even", 20), ("sculpt", 20), ("eyes", 25)] { pr[k] = v }
                let cache = item.maskCache
                for (label, p) in [("global", PortraitRetouch()), ("portrait", pr)] {
                    _ = await Task.detached { r.makeNSImage(r.renderEdited(base, settings: settings, patches: [], locals: [], portrait: p, cache: cache)) }.value
                    let t0 = Date()
                    for i in 0..<8 {
                        var s2 = settings; s2["Exposure2012"] = 0.3 + Double(i) * 0.02
                        _ = await Task.detached { r.makeNSImage(r.renderEdited(base, settings: s2, patches: [], locals: [], portrait: p, cache: cache)) }.value
                    }
                    log += "render \(label): \(Int(Date().timeIntervalSince(t0) / 8 * 1000)) ms/frame (\(Int(base.extent.width))×\(Int(base.extent.height)))\n"
                }
            }
            if args.contains("--group-match"), let ref = store.current {
                // 整组对齐: 以第一张为代表, 量一下前后每张的亮度和偏色
                @MainActor func stats(_ it: PhotoItem) async -> String {
                    guard let b = it.previewBase else { return "-" }
                    let st = it.settings, pa = it.patches, po = it.portrait, lo = it.locals
                    let s = await Task.detached { Store.groupStats(base: b, settings: st, patches: pa, portrait: po, locals: lo) }.value
                    return s.map { String(format: "p50=%.2f castA=%.1f castB=%.1f", $0.p50, $0.castA, $0.castB) } ?? "-"
                }
                if let v = val("--settings") { _ = v }   // 代表照片可以先用 --settings 调过
                try? await Task.sleep(for: .seconds(3))
                for it in store.photos { log += "before \(it.name): \(await stats(it))\n" }
                store.selection = Set(store.photos.map(\.id))
                try? await Task.sleep(for: .seconds(1))
                _ = ref
                store.matchGroupToCurrent()
                try? await Task.sleep(for: .seconds(1))
                while store.working { try? await Task.sleep(for: .seconds(0.5)) }
                for it in store.photos { log += "after \(it.name): \(await stats(it)) exp=\(String(format: "%.2f", it.value("Exposure2012"))) temp=\(Int(it.value("IncrementalTemperature")))\n" }
            }
            if let dir = val("--hdr") {
                // HDR 合成: 列表里的照片当作一组包围曝光
                let t0 = Date()
                do {
                    let urls = store.photos.map(\.url)
                    let u = try await Task.detached { try HDRMerge.merge(urls, to: URL(fileURLWithPath: dir)) }.value
                    log += "hdr: \(u.path) \(String(format: "%.1f", Date().timeIntervalSince(t0)))s\n"
                } catch { log += "hdr error: \(error.localizedDescription)\n" }
            }
            if args.contains("--recognize-all") {
                // 一张接一张识别, 记下每张的时间 (第二张起系统提示能复用缓存)
                for item in store.photos {
                    store.selection = [item.id]
                    try? await Task.sleep(for: .seconds(1))
                    let t0 = Date()
                    store.recognize()
                    try? await Task.sleep(for: .seconds(1))
                    while item.recognizing { try? await Task.sleep(for: .seconds(0.5)) }
                    log += "recognize \(item.name): \(String(format: "%.1f", Date().timeIntervalSince(t0)))s plans=\(item.plans.count) retouch=\(item.plans.first?.portrait.values.count ?? 0)\n"
                }
            }
            if args.contains("--recognize"), let item = store.current {
                let t0 = Date()
                store.recognize()
                try? await Task.sleep(for: .seconds(1))
                while item.recognizing { try? await Task.sleep(for: .seconds(0.5)) }
                log += "recognize: \(String(format: "%.1f", Date().timeIntervalSince(t0)))s\nscene: \(item.scene)\nissues: \(item.issues)\n"
                for p in item.plans {
                    log += "plan \(p.name): \(p.why) | " + p.changes.map { "\($0.label) \($0.display) (\($0.reason))" }.joined(separator: "; ") + " | settings=\(p.settings.count)\n"
                }
                if item.plans.count > 1 { store.applyPlan(item.plans[1], to: item); try? await Task.sleep(for: .seconds(2)) }
            }
            if let style = val("--ai") {
                if args.contains("--batch-each") { store.batchMode = .each }   // 不相关的照片一张张单独分析 (评测用)
                store.style = style
                store.aiEdit()
                while store.working { try? await Task.sleep(for: .seconds(1)) }
                try? await Task.sleep(for: .seconds(1.5))
            }
            if let spec = val("--settings"), let item = store.current {
                // 例: "Exposure2012=0.4,Contrast2012=18" (和发给 Lightroom 的参数一样, 用来对比两边的效果)
                var st: Settings = [:]
                for p in spec.split(separator: ",") {
                    let x = p.split(separator: "=")
                    if x.count == 2, let v = Double(x[1]) { st[String(x[0])] = v }
                }
                for (k, v) in st { item.setValue(k, v) }
                try? await Task.sleep(for: .seconds(2))
            }
            if let spec = val("--local"), let item = store.current {
                // 例: "sky:Highlights2012=-60,Exposure2012=-0.3;face:Exposure2012=0.5"
                var ls: [LocalAdjustment] = []
                for part in spec.split(separator: ";") {
                    let kv = part.split(separator: ":", maxSplits: 1)
                    guard kv.count == 2, let area = MaskKind(rawValue: String(kv[0])) else { continue }
                    var l = LocalAdjustment(area: area)
                    for p in kv[1].split(separator: ",") {
                        let x = p.split(separator: "=")
                        if x.count == 2, let v = Double(x[1]) { l.settings[String(x[0])] = v }
                    }
                    ls.append(l)
                }
                if let base = item.previewBase {
                    for k in MaskKind.allCases {
                        let t0 = Date()
                        let m = await Task.detached { Masks.compute(k, for: base) }.value
                        log += "mask \(k.rawValue): \(m == nil ? "not found" : "ok") \(String(format: "%.2f", Date().timeIntervalSince(t0)))s\n"
                    }
                }
                item.locals = ls
                if let sm = val("--show-mask").flatMap(MaskKind.init(rawValue:)) { item.showMask = sm }
                try? await Task.sleep(for: .seconds(3))
            }
            if let er = val("--erase"), let item = store.current {
                store.eraseMode = true
                store.eraseBrush = val("--brush").flatMap(Double.init) ?? 0.03
                store.eraseStrokes = er.split(separator: "|").map { s in
                    s.split(separator: ";").compactMap { p -> CGPoint? in
                        let c = p.split(separator: ",").compactMap { Double($0) }
                        return c.count == 2 ? CGPoint(x: c[0], y: c[1]) : nil
                    }
                }
                let t0 = Date()
                store.eraseNow()
                try? await Task.sleep(for: .seconds(1))
                while store.erasing { try? await Task.sleep(for: .seconds(0.5)) }
                log += "erase: patches=\(item.patches.count) \(String(format: "%.1f", Date().timeIntervalSince(t0)))s status=\(store.status) alert=\(store.alert ?? "-")\n"
                try? await Task.sleep(for: .seconds(2))
            }
            if let spec = val("--portrait"), let item = store.current {
                // 例: "smooth=50,blemish=60,undereye=40" (人像精修)
                var pr = PortraitRetouch()
                for p in spec.split(separator: ",") {
                    let x = p.split(separator: "=")
                    if x.count == 2, let v = Double(x[1]) { pr[String(x[0])] = v }
                }
                item.portrait = pr
                try? await Task.sleep(for: .seconds(3))
            }
            if let dirPath = val("--portrait-masks"), let item = store.current, let base = item.previewBase {
                // 把人像分析的各个蒙版画成红色覆盖, 方便检查
                let dir = URL(fileURLWithPath: dirPath)
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let t0 = Date()
                let a = await Task.detached { PortraitAnalysis.compute(for: base) }.value
                log += "portrait: \(a == nil ? "no face" : "faces=\(a!.faceCount) faceW=\(String(format: "%.3f", a!.faceWidth)) spots=\(a!.spots.count)") \(String(format: "%.2f", Date().timeIntervalSince(t0)))s\n"
                if let a {
                    let r = Renderer.shared
                    let all: [(String, CIImage)] = [("skin", a.skin), ("sclera", a.sclera), ("iris", a.iris), ("lips", a.lips), ("teeth", a.teeth),
                                                    ("undereye", a.underEye), ("light", a.light), ("dark", a.dark)]
                    for (name, m) in all {
                        let fitted = PortraitAnalysis.fit(m, from: a.size, to: base.extent)
                        let red = CIImage(color: CIColor(red: 1, green: 0.1, blue: 0.2, alpha: 0.6)).cropped(to: base.extent).composited(over: base)
                        let out = red.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: base, kCIInputMaskImageKey: fitted]).cropped(to: base.extent)
                        try? r.writeJPEG(out, to: dir.appendingPathComponent(name + ".jpg"), quality: 0.85)
                    }
                    // 瑕疵位置画成小圆圈
                    var marked = base
                    for (c, rad) in a.spots {
                        let p = CGPoint(x: base.extent.minX + c.x * base.extent.width, y: base.extent.minY + c.y * base.extent.height)
                        let ring = CIFilter.radialGradient()
                        ring.center = p; ring.radius0 = Float(rad * base.extent.width); ring.radius1 = Float(rad * base.extent.width) + 1.5
                        ring.color0 = CIColor(red: 0, green: 1, blue: 0, alpha: 0); ring.color1 = CIColor(red: 0, green: 1, blue: 0, alpha: 1)
                        let ring2 = CIFilter.radialGradient()
                        ring2.center = p; ring2.radius0 = Float(rad * base.extent.width) + 1.5; ring2.radius1 = Float(rad * base.extent.width) + 2.5
                        ring2.color0 = CIColor(red: 0, green: 1, blue: 0, alpha: 1); ring2.color1 = CIColor(red: 0, green: 1, blue: 0, alpha: 0)
                        let r1 = ring.outputImage!.applyingFilter("CIMinimumCompositing", parameters: [kCIInputBackgroundImageKey: ring2.outputImage!])
                        marked = r1.composited(over: marked)
                    }
                    try? r.writeJPEG(marked.cropped(to: base.extent), to: dir.appendingPathComponent("spots.jpg"), quality: 0.85)
                }
            }
            if args.contains("--straighten"), let item = store.current, let base = item.previewBase {
                let ang = val("--angle").flatMap(Double.init) ?? Renderer.horizonAngle(base)
                log += "straighten: \(ang.map { String(format: "%.2f°", $0) } ?? "none")\n"
                let st0 = item.settings, mc = item.maskCache
                let mm = await Task.detached { store.measureForAI(base: base, settings: st0, patches: [], portrait: PortraitRetouch(), cache: mc) }.value
                log += "measure: \(mm ?? [:])\n"
                if let ang { item.setValue("CropAngle", ang); try? await Task.sleep(for: .seconds(2)) }
            }
            if let dirPath = val("--export") {
                let dir = URL(fileURLWithPath: dirPath)
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                for job in store.jobs(store.photos) {
                    let side = val("--export-side").flatMap(Double.init).map { CGFloat($0) }
                    let e1 = await Task.detached { Exporter.exportJPEG(job, to: dir, maxSide: side) }.value
                    let lr = await Task.detached { Exporter.prepareForLightroom(job, folder: dir.appendingPathComponent("lr")) }.value
                    log += "jpeg: \(e1 ?? "ok")\nlr: \(lr.0?.path ?? "-") \(lr.1 ?? "ok")\n"
                }
            }
            if let repo = val("--download") {
                let dl = ModelDownloader.shared
                dl.download(repo)
                while let j = dl.jobs.first(where: { $0.id == repo }), !j.done && !j.failed { try? await Task.sleep(for: .seconds(1)) }
                let j = dl.jobs.first { $0.id == repo }
                log += "download: \(j?.state ?? "-") \(j?.received ?? 0)/\(j?.total ?? 0) installed=\(ModelDownloader.isInstalled(repo))\n"
            }
            if args.contains("--lut-test") {
                // 1) 空参数 -> 必须是恒等 LUT; 2) 饱和度 -100 -> 每个输出都是灰色
                func parse(_ t: String) -> [[Double]] {
                    t.split(separator: "\n").compactMap { l -> [Double]? in
                        if let f = l.first, f.isLetter || f == "#" { return nil }
                        let v = l.split(separator: " ").compactMap { Double($0) }
                        return v.count == 3 ? v : nil
                    }
                }
                let n = 33
                let id = parse(Integrations.cube(for: [:], title: "id") ?? "")
                var maxErr = 0.0
                for (k, v) in id.enumerated() {
                    let r = Double(k % n) / 32, g = Double((k / n) % n) / 32, b = Double(k / (n * n)) / 32
                    maxErr = max(maxErr, abs(v[0] - r), abs(v[1] - g), abs(v[2] - b))
                }
                let gray = parse(Integrations.cube(for: ["Saturation": -100], title: "bw") ?? "")
                let grayErr = gray.map { max(abs($0[0] - $0[1]), abs($0[1] - $0[2])) }.max() ?? 1
                log += "lut identity entries=\(id.count) maxErr=\(String(format: "%.4f", maxErr)) | bw maxChannelDiff=\(String(format: "%.4f", grayErr))\n"
            }
            if let link = val("--gh-import"), let p = GitHub.parse(link) {
                do {
                    let list = try await GitHub.skills(in: p.repo, branch: p.branch, onlyPath: p.path)
                    log += "gh: repo=\(p.repo) branch=\(p.branch ?? "-") path=\(p.path ?? "-") skills=\(list.map(\.name))\n"
                    if let s = list.first {
                        let risks = GitBrowserRisk.scan(s)
                        log += "gh: files=\(s.files.count) risks=\(risks)\n"
                        let err = await SkillStore.shared.importSkill(s)
                        let saved = SkillStore.shared.skills.first { $0.source == p.repo && $0.name == s.name }
                        log += "gh: import err=\(err ?? "none") folder=\(saved?.folder ?? "-") localFiles=\(saved.map { SkillStore.shared.fileList($0).count } ?? 0)\n"
                        if let saved { log += "gh: update=\((try? await SkillStore.shared.checkUpdate(saved)) == nil ? "up to date" : "update available")\n" }
                    }
                } catch { log += "gh error: \(error.localizedDescription)\n" }
            }
            log += "recommend: RAM=\(Recommender.ramGB) appleSilicon=\(Recommender.appleSilicon) budget=\(String(format: "%.1f", Recommender.budgetGB)) advice=\(Recommender.advice)\n"
            for p in Recommender.picks() {
                log += "  \(p.role): \(p.best.map { "\($0.id.split(separator: "/").last!) \($0.sizeGB)GB" } ?? "-") | alt: \(p.alt.map { "\($0.id.split(separator: "/").last!) \($0.sizeGB)GB" } ?? "-")\n"
            }
            log += "defaults: chat=\(ModelManager.shared.chatModel) photo=\(ModelManager.shared.photoModel)\n"
            // 自测时临时换对话模型 (测完换回来, 不改用户设置)
            let savedChatModel = ModelManager.shared.chatModel
            if let m = val("--use-chat-model") { ModelManager.shared.chatModel = m }
            defer { if val("--use-chat-model") != nil { ModelManager.shared.chatModel = savedChatModel } }
            if let l = val("--link").flatMap(URL.init(string:)) {
                let before = Set(chat.conversations.map(\.id))
                self.handleLink(l)
                try? await Task.sleep(for: .seconds(1))
                log += "link: \(l.absoluteString) -> section=\(app.section) computerPanel=\(ComputerControl.shared.showPanel) conversations=\(chat.conversations.count) quickVisible=\(QuickAsk.shared.isVisible) queue=\(GenQueue.shared.jobs.count)\n"
                // 网址提问: 等回答完, 记下回答, 删掉测试对话
                let added = chat.conversations.filter { !before.contains($0.id) }
                for c in added {
                    while chat.running.contains(c.id) { try? await Task.sleep(for: .seconds(0.5)) }
                    let a = chat.conversations.first { $0.id == c.id }?.messages.last { $0.role == "assistant" }
                    log += "link-answer: \((a?.text ?? a?.error ?? "-").replacingOccurrences(of: "\n", with: " "))\n"
                    chat.delete(c.id)
                }
                GenQueue.shared.cancelAllWaiting()
                QuickAsk.shared.close()
            }
            if let text = val("--assist-test") {
                // 选中文字处理: 直接给文字, 依次翻译和润色
                let t = TextAssist.shared
                t.source = text
                for a in [TextAssist.Action.translate, .polish] {
                    let t0 = Date()
                    t.run(a)
                    try? await Task.sleep(for: .seconds(0.5))
                    while t.running { try? await Task.sleep(for: .seconds(0.3)) }
                    log += "assist \(a.rawValue): \(String(format: "%.1f", Date().timeIntervalSince(t0)))s \(t.error ?? "") \(t.result.replacingOccurrences(of: "\n", with: " "))\n"
                }
            }
            if args.contains("--spotlight-test") {
                // 聚焦搜索: 造一个带特殊词的对话 -> 能搜到 -> 删掉 -> 搜不到
                let word = "Zebrafinch\(Int.random(in: 1000...9999))"
                let id = chat.newConversation()
                chat.update(id) { c in c.title = "聚焦自测"; c.messages = [ChatMessage(role: "user", text: "测试 \(word)"), ChatMessage(role: "assistant", text: "好的")] }
                chat.save()
                func count() async -> Int {
                    let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/mdfind")
                    p.arguments = ["-onlyin", SpotlightIndex.folder.path, word]
                    let pipe = Pipe(); p.standardOutput = pipe; try? p.run(); p.waitUntilExit()
                    return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: "\n").count
                }
                try? await Task.sleep(for: .seconds(6))
                log += "spotlight: indexed found=\(await count())\n"
                chat.delete(id)
                try? await Task.sleep(for: .seconds(6))
                log += "spotlight: after delete found=\(await count())\n"
            }
            if args.contains("--setup") || val("--setup-install") != nil {
                let st = SetupWizardState.shared
                st.detect()
                st.show = true
                try? await Task.sleep(for: .seconds(1))
                log += "setup items: " + st.items.map { "\($0.title) [\(String(format: "%.2f", $0.sizeGB))GB on=\($0.on)]" }.joined(separator: " | ") + "\n"
                log += "setup ready: " + st.ready.map(\.text).joined(separator: " | ") + "\nsetup notes: " + st.notes.joined(separator: " | ") + "\n"
                if let which = val("--setup-install") {
                    let want = Set(which.split(separator: ","))
                    // --setup-model 仓库:量化 换成小模型测试, 不用下载 30GB
                    if let sm = val("--setup-model"), let c = sm.lastIndex(of: ":") {
                        let e = Recommender.Entry(id: String(sm[..<c]), role: .allround, sizeGB: 2, score: 1, note: "test", gguf: String(sm[sm.index(after: c)...]))
                        if let i = st.items.firstIndex(where: { if case .chatModel = $0.kind { return true }; return false }) {
                            st.items[i] = SetupWizardState.Item(kind: .chatModel(e), icon: "eye", title: "test model", detail: "", sizeGB: 2, on: true)
                        } else {
                            st.items.append(SetupWizardState.Item(kind: .chatModel(e), icon: "eye", title: "test model", detail: "", sizeGB: 2, on: true))
                        }
                    }
                    for i in st.items.indices {
                        let k: String
                        switch st.items[i].kind {
                        case .builtinEngine: k = "engine"
                        case .python: k = "python"
                        case .chatModel: k = "model"
                        case .comfy: k = "comfy"
                        case .videoModel: k = "video"
                        case .imageModel: k = "image"
                        }
                        st.items[i].on = want.contains(Substring(k)) || want.contains("all")
                    }
                    let t0 = Date()
                    st.start()
                    try? await Task.sleep(for: .seconds(1))
                    while st.running { try? await Task.sleep(for: .seconds(2)) }
                    log += "setup install (\(Int(Date().timeIntervalSince(t0)))s): " + st.items.map { "\($0.title)=\($0.status)" }.joined(separator: " | ") + "\n"
                    try? await Task.sleep(for: .seconds(3))
                    log += "local models: " + ModelManager.shared.localChatModels.map { "\($0.id)\($0.vision ? "[vision]" : "")" }.joined(separator: ", ") + "\n"
                    log += "python: \(PythonRuntime.path) ready=\(PythonRuntime.ready) | comfy installed=\(ComfyEngine.installed) managed=\(ComfySetup.installed)\n"
                }
            }
            if let cm = val("--chat-model") { ModelManager.shared.chatModel = cm; ModelManager.shared.photoModel = cm }
            if let mid = val("--video-model") {
                VideoModels.shared.scan()
                VideoModels.shared.selectedId = mid
                if args.contains("--video-download") {
                    let vm = VideoModels.shared
                    vm.download(vm.selected)
                    while let j = vm.downloading[mid], !j.done && !j.failed { try? await Task.sleep(for: .seconds(2)) }
                    log += "video-download: \(vm.downloading[mid]?.state ?? "-") ready=\(vm.isReady(vm.selected))\n"
                }
                log += "roots: \(VideoModels.modelRoots.map(\.path)) installed: \(VideoModels.shared.installed)\n"
                log += "video-model: \(VideoModels.shared.selected.name) ready=\(VideoModels.shared.isReady(VideoModels.shared.selected)) recommended=\(VideoModels.shared.recommended?.name ?? "-")\n"
            }
            if let dp = val("--dump-prompt") {
                // 导出实际发给模型的系统提示和工具定义 (操作电脑关 / 开两种), 用来统计 token 和对比工具调用
                let cc = ComputerControl.shared
                let was = cc.enabled
                var out: [String: Any] = [:]
                for on in [false, true] {
                    cc.enabled = on
                    out[on ? "cu" : "base"] = ["system": Agent.systemPrompt(workDir: NSHomeDirectory(), tools: true),
                                               "tools": Tools.definitions(photo: true)]
                }
                cc.enabled = was
                if let d = try? JSONSerialization.data(withJSONObject: out, options: [.sortedKeys, .prettyPrinted]) {
                    try? d.write(to: URL(fileURLWithPath: dp))
                }
                log += "dump-prompt: \(dp)\n"
            }
            if let page = val("--comfy-warmup") {
                if page == "image", let mid = val("--image-model") { ImageModels.shared.scan(); ImageModels.shared.selectedId = mid }
                let t0 = Date()
                ComfyWarmup.enter(page)
                try? await Task.sleep(for: .seconds(1))
                while ComfyWarmup.isWarming { try? await Task.sleep(for: .seconds(1)) }
                log += "comfy-warmup \(page): \(ComfyWarmup.lastResult) (\(Int(Date().timeIntervalSince(t0)))s) patched=\(ComfyEngine.shared.patched)\n"
                if args.contains("--comfy-toggle-test") {
                    // 设置里关掉预热: 已预加载的模型要立刻卸载; 关着时进页面不预热; 再打开又会预热
                    ComfyWarmup.setEnabled(false)
                    try? await Task.sleep(for: .seconds(4))
                    log += "comfy-toggle off: \(ComfyWarmup.lastResult) loaded=\(ImageStore.shared.isLoaded(ImageModels.shared.selectedId))\n"
                    ComfyWarmup.leave(page); ComfyWarmup.enter(page)
                    try? await Task.sleep(for: .seconds(1))
                    log += "comfy-toggle enter while off: warming=\(ComfyWarmup.isWarming)\n"
                    ComfyWarmup.setEnabled(true)
                    try? await Task.sleep(for: .seconds(1))
                    while ComfyWarmup.isWarming { try? await Task.sleep(for: .seconds(1)) }
                    log += "comfy-toggle on: \(ComfyWarmup.lastResult) loaded=\(ImageStore.shared.isLoaded(ImageModels.shared.selectedId))\n"
                }
                if args.contains("--comfy-release-test") {
                    // 离开页面后自动释放: 把等待时间缩短到几秒来测
                    ComfyWarmup.unloadAfter = .seconds(3); ComfyWarmup.stopAfter = .seconds(3)
                    ComfyWarmup.leave("image"); ComfyWarmup.leave("video")
                    try? await Task.sleep(for: .seconds(15))
                    log += "comfy-release: \(ComfyWarmup.lastResult) online=\(ComfyEngine.shared.online)\n"
                }
            }
            if let ip = val("--image") {
                let im = ImageModels.shared
                im.scan()
                if let mid = val("--image-model") { im.selectedId = mid }
                let st = ImageStore.shared
                let t0 = Date()
                var firstPreview: Double?
                let watch = Task { @MainActor in
                    while !Task.isCancelled { if firstPreview == nil, st.livePreview != nil { firstPreview = Date().timeIntervalSince(t0) }; try? await Task.sleep(for: .milliseconds(300)) }
                }
                let made = await st.generate(prompt: ip, aspect: val("--image-aspect") == "square" ? .square : .wide, quality: args.contains("--image-hd") ? .high : .standard, count: 1)
                watch.cancel()
                log += "image: \(im.selected.name) \(made.map { "\($0.path) \($0.width)x\($0.height)" }.joined(separator: ", ")) \(Int(Date().timeIntervalSince(t0)))s est=\(Int(st.estimateSeconds))s first-preview=\(firstPreview.map { String(format: "%.1fs", $0) } ?? "none") err=\(st.error ?? "-")\n"
                // 测试画的图不留在用户的作品里
                if args.contains("--cleanup") { for it in made { st.delete(it) } }
                if args.contains("--image-twice") {
                    let t1 = Date()
                    let m2 = await st.generate(prompt: ip, aspect: .wide, quality: .standard, count: 1)
                    log += "image2 (loaded): \(m2.first?.path ?? "-") \(Int(Date().timeIntervalSince(t1)))s est=\(Int(st.estimateSeconds))s\n"
                }
            }
            if let vp = val("--video") {
                let vs = VideoStore.shared
                vs.autoFree = false
                let secs = val("--video-seconds").flatMap(Double.init) ?? 2
                let t0 = Date()
                var previewAt: Double?
                let watch = Task { @MainActor in
                    while !Task.isCancelled { if previewAt == nil, vs.previewPath != nil { previewAt = Date().timeIntervalSince(t0) }; try? await Task.sleep(for: .milliseconds(500)) }
                }
                let item = await vs.generate(prompt: vp, seconds: secs, quality: .p480, aspect: .wide)
                watch.cancel()
                log += "video: \(item.map { "\($0.path) \($0.width)x\($0.height) \(Int($0.elapsed))s" } ?? "failed: \(vs.error ?? "-")") preview=\(previewAt.map { "\(Int($0))s" } ?? "-") est=\(String(format: "%.1f", vs.estimateMinutes))min patched=\(ComfyEngine.shared.patched)\n"
                vs.autoFree = true
            }
            if let dd = val("--diagnostics") {
                do {
                    let zip = try await Diagnostics.export(to: URL(fileURLWithPath: dd))
                    log += "diagnostics: \(zip.path)\n"
                } catch { log += "diagnostics error: \(error.localizedDescription)\n" }
            }
            if let pq = val("--palette-query") { CommandPalette.seed = pq }
            if args.contains("--markdown-demo") {
                // 显示一条包含各种 Markdown 的回答, 截图后删掉
                app.section = .chat
                let id = chat.newConversation()
                let md = """
                # 一级标题
                ## 二级标题：对比 **MLX** 和 *GGUF*
                普通段落，带 `行内代码`、[链接](https://example.com) 和公式 $E=mc^2$、\\(\\alpha + \\beta \\leq \\frac{1}{2}\\)。价格 $5 和 $10 不是公式。

                | 格式 | 速度 | 内存 | 说明 |
                |:---|:---:|---:|---|
                | MLX | 快 | 16 GB | Apple 芯片原生 |
                | GGUF | 中 | 18 GB | 通用，`llama.cpp` |

                - 第一项
                - 第二项，**加粗**
                  - 子项目
                1. 有序一
                2. 有序二
                - [x] 已完成的任务
                - [ ] 未完成的任务

                > 引用：本地模型不联网，数据留在自己的 Mac 上。

                ---

                ```swift
                // 计算平方
                func square(_ x: Int) -> Int {
                    let s = "结果"
                    return x * x  // 42
                }
                ```

                ```json
                {"model": "qwen3.8-27b", "ctx": 262144, "mtp": true}
                ```

                $$
                \\sum_{i=1}^{n} x_i^2 = \\sqrt{\\frac{a}{b}} \\times \\pi
                $$
                """
                chat.update(id) { c in
                    c.title = "Markdown 自测"
                    c.messages = [ChatMessage(role: "user", text: "展示一下 Markdown"), ChatMessage(role: "assistant", text: md)]
                }
                try? await Task.sleep(for: .seconds(2))
                if let w = NSApp.windows.first(where: { $0.identifier?.rawValue.contains("main") == true }), let v = w.contentView,
                   let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
                    v.cacheDisplay(in: v.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: out.deletingPathExtension().appendingPathExtension("markdown.png"))
                }
                log += "markdown blocks: \(MarkdownParser.parse(md).map { "\($0)".prefix(20) })\n"
                chat.delete(id)
            }
            if let spec = val("--queue-test") {
                // 自测: 竖线分隔的几个提示词一起加入绘图队列, 第一个开始后打开任务中心截图, 全部做完后记下结果并删掉测试图片
                app.section = .image
                let q = GenQueue.shared
                if let m = val("--image-model") { ImageModels.shared.scan(); ImageModels.shared.selectedId = m }
                let t0 = Date()
                q.addImages(spec.split(separator: "|").map(String.init))
                log += "queue: added=\(q.jobs.count) waiting=\(q.waiting.count) busy=\(q.busy)\n"
                while q.running == nil || ImageStore.shared.steps == 0 { try? await Task.sleep(for: .seconds(1)); if Date().timeIntervalSince(t0) > 300 { break } }
                let previous = app.section
                app.openTasks()
                try? await Task.sleep(for: .seconds(2))
                OrchestrationSelfTest.shoot(out, "tasks0")
                app.section = previous
                while q.busy || !q.waiting.isEmpty { try? await Task.sleep(for: .seconds(1)) }
                for j in q.jobs {
                    log += "queue-job: \(j.prompt) state=\(j.state) started=+\(Int(j.started?.timeIntervalSince(t0) ?? -1))s finished=+\(Int(j.finished?.timeIntervalSince(t0) ?? -1))s results=\(j.results.count)\n"
                    for r in j.results { if let it = ImageStore.shared.items.first(where: { $0.id == r }) { ImageStore.shared.delete(it) } }
                }
            }
            if args.contains("--broker-test") {
                // 内存调度: 先加载一个对话模型 -> 小需求不卸 -> 正在用时大需求也不卸 -> 不在用时大需求按最久没用让位
                let b = MemoryBroker.shared
                let model = val("--broker-model") ?? "qwen/qwen3.8-27b"
                @MainActor func state(_ tag: String) async {
                    await b.refresh(); SystemInfo.shared.updateMemory()
                    log += "broker \(tag): avail=\(Int(b.availableGB))GB residents=\(b.residents.map { "\($0.name)=\(Int($0.gb))GB busy=\($0.busy)" })\n"
                }
                await ModelManager.shared.ensureLoaded(model)
                await state("loaded")
                let small = await b.makeRoom(20, for: .comfy)
                await state("after small(20GB) ok=\(small)")
                b.begin(.lmstudio(model))
                let bigBusy = await b.makeRoom(200, for: .comfy)
                await state("after big while busy ok=\(bigBusy)")
                b.end(.lmstudio(model))
                let big = await b.makeRoom(200, for: .comfy)
                await state("after big idle ok=\(big) event=\(b.lastEvent ?? "-")")
                // 面板截图 (重新加载模型让面板里有内容)
                await ModelManager.shared.ensureLoaded(model)
                let host = NSHostingView(rootView: MemoryUsageView())
                let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.borderless], backing: .buffered, defer: false)
                w.contentView = host
                w.orderFront(nil)
                try? await Task.sleep(for: .seconds(3))
                host.layoutSubtreeIfNeeded()
                if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                    host.cacheDisplay(in: host.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: out.deletingPathExtension().appendingPathExtension("memory.png"))
                }
                w.orderOut(nil)
                await b.evict(.lmstudio(model))
            }
            if let spec = val("--doc-test") {
                // 自测: 读文档 (竖线分隔的路径), 可选 --doc-ask 把它们发给 AI 提问, 记录回答后删掉测试对话
                var docs: [DocAttachment] = []
                for p in spec.split(separator: "|").map(String.init) {
                    let t0 = Date()
                    do {
                        let d = try await Task.detached { try DocReader.load(URL(fileURLWithPath: p)) }.value
                        docs.append(d)
                        log += "doc: \(d.name) chars=\(d.chars) pages=\(d.pages.map(String.init) ?? "-") tokens=\(d.tokens) long=\(d.isLong) note=\(d.note ?? "-") \(String(format: "%.1f", Date().timeIntervalSince(t0)))s head=\(d.text.prefix(60).replacingOccurrences(of: "\n", with: " "))\n"
                    } catch { log += "doc: \((p as NSString).lastPathComponent) error=\(error.localizedDescription)\n" }
                }
                if args.contains("--doc-show"), !docs.isEmpty {
                    // 截图: 带文档的消息怎么显示
                    app.section = .chat
                    let id = chat.newConversation()
                    chat.update(id) { c in
                        c.title = "文档自测"
                        var u = ChatMessage(role: "user", text: "这几份文件分别讲了什么？"); u.docs = docs
                        c.messages = [u, ChatMessage(role: "assistant", text: "第一份是会议纪要，第二份是销售表，第三份是发布计划。")]
                    }
                    try? await Task.sleep(for: .seconds(2))
                    if let w = NSApp.windows.first(where: { $0.identifier?.rawValue.contains("main") == true }), let v = w.contentView,
                       let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
                        v.cacheDisplay(in: v.bounds, to: rep)
                        try? rep.representation(using: .png, properties: [:])?.write(to: out.deletingPathExtension().appendingPathExtension("docs.png"))
                    }
                    chat.delete(id)
                }
                if let q = val("--doc-ask"), !docs.isEmpty {
                    app.section = .chat
                    let id = chat.newConversation()
                    if let m = val("--doc-model") { chat.update(id) { $0.model = m } }
                    let t0 = Date()
                    chat.send(q, docs: docs, to: id)
                    try? await Task.sleep(for: .seconds(1))
                    while chat.running.contains(id) {
                        // 要执行命令等需要确认的操作: 记下来并拒绝 (自测不替用户批准)
                        if let a = chat.approval(for: id) {
                            log += "doc-approval: \(a.call.name) \(a.summary)\n"
                            chat.answerApproval(a.id, false)
                        }
                        try? await Task.sleep(for: .seconds(0.5))
                    }
                    if let c = chat.conversations.first(where: { $0.id == id }) {
                        for m in c.messages where m.role != "user" {
                            if m.role == "assistant" { log += "doc-answer: \(m.text.replacingOccurrences(of: "\n", with: " ⏎ "))\n" }
                            for t in m.toolCalls { log += "doc-tool: \(t.name) \(t.arguments)\n" }
                        }
                        log += "doc-digest: \((c.messages.first?.docs ?? []).map { ($0.digest ?? "-").prefix(300).replacingOccurrences(of: "\n", with: " ") })\n"
                        log += "doc-time: \(Int(Date().timeIntervalSince(t0)))s stats=\(String(describing: c.lastStats))\n"
                    }
                    chat.delete(id)
                }
            }
            if args.contains("--settings-shots") {
                // 在主窗口里打开设置 (和用户一样按 ⌘,), 每一页截一张
                NSApp.activate(ignoringOtherApps: true)
                try? await Task.sleep(for: .seconds(0.5))
                SelfTestKeys.post("cmd+,")
                try? await Task.sleep(for: .seconds(1.5))
                let app = AppDelegate.current?.app
                for page in SettingsPage.allCases {
                    app?.settingsPage = page
                    try? await Task.sleep(for: .seconds(1.2))
                    if let w = NSApp.windows.first(where: { $0.isVisible && $0.identifier?.rawValue.contains("main") == true }), let v = w.contentView?.superview ?? w.contentView,
                       let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
                        v.cacheDisplay(in: v.bounds, to: rep)
                        try? rep.representation(using: .png, properties: [:])?.write(to: out.deletingPathExtension().appendingPathExtension("settings-\(page.rawValue).png"))
                    }
                }
                log += "settings pages: \(SettingsPage.allCases.count)\n"
                app?.closeSettings()
            }
            if args.contains("--ax-dump") {
                // 和 VoiceOver 读到的一样: 遍历自己的辅助功能树, 找没有名字的按钮
                try? await Task.sleep(for: .seconds(1))
                let report = SelfTestAX.audit()
                log += "ax: buttons=\(report.total) unnamed=\(report.unnamed.count) mixed=\(report.mixed.count)\n" + report.mixed.map { "  ax mixed: \($0)\n" }.joined() + report.unnamed.map { "  ax unnamed: \($0)\n" }.joined()
                log += report.named.prefix(200).map { "  ax: \($0)\n" }.joined()
            }
            if let spec = val("--keys") {
                // 模拟键盘操作 (需要辅助功能权限), 例: "cmd+k|text:模型|down|return"
                NSApp.activate(ignoringOtherApps: true)
                try? await Task.sleep(for: .seconds(0.5))
                for step in spec.split(separator: "|").map(String.init) {
                    SelfTestKeys.post(step)
                    try? await Task.sleep(for: .seconds(0.6))
                }
                try? await Task.sleep(for: .seconds(1))
                log += "keys: section=\(app.section) palette=\(app.showPalette) chatModel=\(ModelManager.shared.chatModel) selected=\(chat.current?.title ?? "-")\n"
            }
            if args.contains("--hotkey-check") {
                log += "hotkey check: \(HotKeyCenter.shared.quickAsk.display) error=\(HotKeyCenter.shared.error ?? "-") conflict(⌘Space)=\(HotKey(keyCode: 49, modifiers: 256).systemConflict ?? "-")\n"
                if args.contains("--hotkey-press") {
                    // 模拟在别的程序里按下快捷键 (需要辅助功能权限)
                    let k = HotKeyCenter.shared.quickAsk
                    var flags: CGEventFlags = []
                    if k.modifiers & 2048 != 0 { flags.insert(.maskAlternate) }
                    if k.modifiers & 256 != 0 { flags.insert(.maskCommand) }
                    if k.modifiers & 4096 != 0 { flags.insert(.maskControl) }
                    if k.modifiers & 512 != 0 { flags.insert(.maskShift) }
                    for down in [true, false] {
                        let e = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(k.keyCode), keyDown: down)
                        e?.flags = flags
                        e?.post(tap: .cghidEventTap)
                    }
                    try? await Task.sleep(for: .seconds(1))
                    log += "hotkey press: trusted=\(AXIsProcessTrusted()) panelVisible=\(QuickAsk.shared.isVisible)\n"
                    QuickAsk.shared.close()
                }
            }
            if let q = val("--quick") {
                // 快速提问小窗: 显示, 提问, 等回答完, 单独截一张小窗的图
                log += "hotkey: \(HotKeyCenter.shared.quickAsk.display) error=\(HotKeyCenter.shared.error ?? "-")\n"
                if let k = val("--hotkey-test") {
                    // 例: "49:2048" (Space + ⌥)
                    let p = k.split(separator: ":").compactMap { UInt32($0) }
                    if p.count == 2 { log += "hotkey set \(HotKey(keyCode: p[0], modifiers: p[1]).display): \(HotKeyCenter.shared.set(HotKey(keyCode: p[0], modifiers: p[1])) ?? "ok")\n" }
                }
                let qa = QuickAsk.shared
                qa.show()
                qa.text = q
                try? await Task.sleep(for: .seconds(0.5))
                qa.ask()
                let qid = qa.conversationId
                try? await Task.sleep(for: .seconds(1))
                while let qid, chat.running.contains(qid) { try? await Task.sleep(for: .seconds(0.5)) }
                try? await Task.sleep(for: .seconds(1.5))
                if let w = NSApp.windows.first(where: { $0.identifier?.rawValue == "quick-ask" }), let v = w.contentView,
                   let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
                    v.cacheDisplay(in: v.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: out.deletingPathExtension().appendingPathExtension("quick.png"))
                }
                let c = chat.conversations.first { $0.id == qid }
                log += "quick: selectedUnchanged=\(chat.selected != qid) agent=\(c?.agent ?? true) answer=\(c?.messages.last?.text.prefix(200) ?? "-") error=\(c?.messages.last?.error ?? "-")\n"
                if args.contains("--quick-continue") {
                    qa.continueInAssistant()
                    try? await Task.sleep(for: .seconds(1))
                    log += "quick continue: section=\(app.section) selected=\(chat.selected == qid) panelVisible=\(qa.isVisible)\n"
                }
                qa.close()
                if let qid { chat.delete(qid) }
            }
            if args.contains("--wait") { try? await Task.sleep(for: .seconds(4)) }
            if args.contains("--hold") { try? await Task.sleep(for: .seconds(args.contains("--workflow-idle") ? 5400 : 90)) }
            log += "scroller style: \(NSScroller.preferredScrollerStyle == .overlay ? "overlay" : "legacy")\n"
            log += "apps: " + EditorApp.allCases.map { "\($0.rawValue)=\($0.url?.path ?? "not installed")" }.joined(separator: " | ") + "\n"
            log += "windows: " + NSApp.windows.map { $0.identifier?.rawValue ?? "nil" }.joined(separator: ", ") + "\n"
            if args.contains("--mtp-install") {
                let p = MTPPair.qwen38_27b
                let t0 = Date()
                await MLXEngine.shared.install(p)
                log += "mtp install: ready=\(MLXEngine.shared.ready(p)) \(String(format: "%.0f", Date().timeIntervalSince(t0)))s error=\(MLXEngine.shared.error ?? "-") target=\(p.target?.path ?? "-")\n"
                ModelManager.shared.refresh(); try? await Task.sleep(for: .seconds(2))
                log += "models: \(ModelManager.shared.localChatModels.map(\.displayName))\n"
            }
            if let bm = val("--bench") {
                let e = await ModelManager.shared.benchmark(bm)
                log += "bench \(bm): \(e ?? "ok") \(ModelManager.shared.bench[bm] ?? [:])\n"
            }
            if args.contains("--route-test") {
                let mm = ModelManager.shared
                let (oldFast, oldAuto) = (mm.fastModel, mm.autoRoute)
                mm.fastModel = mm.localChatModels.first { $0.id != mm.chatModel }?.id ?? ""
                mm.autoRoute = true
                for q in ["你好", "把这句话翻译成英文：今天天气很好", "帮我整理一下下载文件夹", "写一个 Python 脚本批量改名", "MLX 和 GGUF 有什么区别？", "打开 Chrome 搜索天气", "讲个笑话"] {
                    var c = Conversation(model: mm.chatModel)
                    c.messages = [ChatMessage(role: "user", text: q)]
                    log += "route \(q) -> \(chat.routeModel(c) == c.model ? "主模型" : "快模型")\n"
                }
                mm.fastModel = oldFast; mm.autoRoute = oldAuto
            }
            if args.contains("--warm-test") {
                // 自测: 先预热再发第一句话, 看开始回答前等了多久
                app.section = .chat
                let id = chat.newConversation()
                if !args.contains("--no-warm") {
                    // 和真实使用一样: 打开新对话后, 对话页会自动预热当前对话
                    let t0 = Date()
                    try? await Task.sleep(for: .seconds(2))
                    log += "warm task: \(chat.warming == nil ? "none" : "started")\n"
                    await chat.warming?.value
                    log += "warm error: \(ChatStore.lastWarmError ?? "-")\n"
                    log += "warm-up took \(String(format: "%.1f", Date().timeIntervalSince(t0)))s\n"
                    try? await Task.sleep(for: .seconds(3))
                }
                chat.send("你好，用一句话介绍你自己。不要调用工具。")
                try? await Task.sleep(for: .seconds(1))
                while chat.running.contains(id) { try? await Task.sleep(for: .seconds(0.5)) }
                if let c = chat.conversations.first(where: { $0.id == id }) {
                    log += "warm-test: \(String(describing: c.lastStats))\n"
                }
                chat.delete(id)
            }
            if args.contains("--compress-test") {
                // 自测: 造一个较长的对话 (含很长的工具结果), 压缩, 再问早期的细节, 看摘要有没有保住关键信息
                app.section = .chat
                let id = chat.newConversation()
                var listing = ""
                for i in 0..<120 { listing += "/Users/demo/QingShan/Sources/Feature\(i)/View\(i).swift  \(1000 + i * 37) bytes\n" }
                listing += "/Users/demo/QingShan/Sources/Map/MapView.swift  48211 bytes\n"
                let call = ToolCall(id: "call_t1", name: "run_shell", arguments: "{\"command\":\"find ~/QingShan -name '*.swift' -size +1k\"}")
                chat.update(id) { c in
                    c.title = "压缩自测"
                    c.messages = [
                        ChatMessage(role: "user", text: "我叫小林，在用 SwiftUI 做一个叫「青山」的旅行 App，项目在 ~/QingShan。"),
                        ChatMessage(role: "assistant", text: "你好小林！「青山」听起来不错，需要我帮你看哪部分？"),
                        ChatMessage(role: "user", text: "帮我看看项目里有哪些 Swift 文件。"),
                        ChatMessage(role: "assistant", text: "", toolCalls: [call]),
                        ChatMessage(role: "tool", text: listing, toolCallId: "call_t1", toolName: "run_shell"),
                        ChatMessage(role: "assistant", text: "项目里有 121 个 Swift 文件，最大的是 Sources/Map/MapView.swift（48 KB）。"),
                        ChatMessage(role: "user", text: "地图页加载很慢，可能是什么原因？"),
                        ChatMessage(role: "assistant", text: "MapView 每次出现都会重新请求全部 POI（大约 3000 个），而且在主线程解析 JSON。建议：1）把 POI 缓存到本地；2）改成按可见区域分页加载；3）JSON 解析放到后台。"),
                        ChatMessage(role: "user", text: "好，先做缓存。用什么存比较好？"),
                        ChatMessage(role: "assistant", text: "3000 个 POI 不算多，用 SwiftData 存就行，每条记 id、坐标、名称和更新时间，启动时先读缓存再后台刷新。"),
                        ChatMessage(role: "user", text: "明白了，谢谢。"),
                        ChatMessage(role: "assistant", text: "不客气，有需要再叫我。"),
                    ]
                }
                let t0 = Date()
                let ok = await chat.compress(id)
                let c1 = chat.conversations.first { $0.id == id }
                log += "compress ok=\(ok) \(String(format: "%.1f", Date().timeIntervalSince(t0)))s tokens=\(c1?.compressedTokens ?? [])\nsummary:\n\(c1?.summary ?? "-")\n"
                chat.send("我叫什么？项目叫什么、在哪个文件夹？地图页慢的原因是什么，我们决定先做什么、用什么存？请简短回答。不要调用工具。")
                try? await Task.sleep(for: .seconds(1))
                while chat.running.contains(id) { try? await Task.sleep(for: .seconds(1)) }
                if let c = chat.conversations.first(where: { $0.id == id }) {
                    log += "answer: \(c.messages.last?.text ?? "-")\nstats: \(String(describing: c.lastStats))\nused: \(chat.usedTokens(c))\n"
                }
                if !args.contains("--keep-test-chat") { chat.delete(id) }
            }
            if let spec = val("--eval-task") {
                log += await EvalTask.run(spec: URL(fileURLWithPath: spec), chat: chat, app: app)
            }
            if let msg = val("--chat") {
                app.section = .chat
                let id = chat.newConversation()
                if args.contains("--auto-approve") { chat.update(id) { $0.autoApprove = true } }
                chat.send(msg)
                try? await Task.sleep(for: .seconds(1))
                while chat.running.contains(id) { try? await Task.sleep(for: .seconds(1)) }
                try? await Task.sleep(for: .seconds(1))
                for m in chat.current?.messages ?? [] {
                    log += "[\(m.role)] \(m.text.prefix(300)) \(m.toolCalls.map { "\($0.name)(\($0.arguments))" }.joined(separator: ", ")) \(m.error ?? "")\n"
                }
            }
            try? await Task.sleep(for: .seconds(1))
            if let w0 = NSApp.windows.first(where: { $0.isVisible && $0.sheetParent == nil }),
               let w = Optional(w0.attachedSheet ?? w0),
               let v = w.contentView?.superview ?? w.contentView,
               let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
                v.cacheDisplay(in: v.bounds, to: rep)
                if val("--preview-test") == "Guide.pdf" {
                    // PDFKit uses a tiled layer which may not appear in cacheDisplay.
                    func pdfView(in view: NSView) -> PDFView? {
                        if let pdf = view as? PDFView { return pdf }
                        for child in view.subviews {
                            if let pdf = pdfView(in: child) { return pdf }
                        }
                        return nil
                    }
                    if let pdf = pdfView(in: v), pdf.window === w, pdf.visiblePages.contains(where: {
                        $0.string?.contains("PhotoShelf") == true
                    }) { log += "preview: visible PDF fixture, pages=\(pdf.document?.pageCount ?? 0)\n" }
                }
                // cacheDisplay omits the Core Animation layer that paints the PTY background.
                if args.contains("--terminal-test"), let context = NSGraphicsContext(bitmapImageRep: rep) {
                    NSGraphicsContext.saveGraphicsState()
                    NSGraphicsContext.current = context
                    v.effectiveAppearance.performAsCurrentDrawingAppearance {
                        NSColor(PelorusTheme.canvas).setFill()
                        NSRect(origin: .zero, size: rep.size).fill(using: .destinationOver)
                    }
                    NSGraphicsContext.restoreGraphicsState()
                }
                try? rep.representation(using: .png, properties: [:])?.write(to: out)
                if let zb = w.standardWindowButton(.zoomButton) {
                    log += "trafficLights maxX=\(zb.frame.maxX) midY=\(zb.frame.midY) windowH=\(w.frame.height)\n"
                }
            }
            log += store.photos.map { "\($0.name)\t\($0.status)\t\($0.analysis.prefix(120))\t\($0.settings.count) params" }.joined(separator: "\n")
            // 自动检查 / 口味这类说明 (以【开头的段落) 单独列出来, 测试时好查
            for p in store.photos {
                for para in p.analysis.components(separatedBy: "\n\n") where para.hasPrefix("【") { log += "\nnote: \(p.name)\t\(para.replacingOccurrences(of: "\n", with: " "))" }
            }
            log += "\nmachine: \(SystemInfo.shared.summary)\nalert: \(store.alert ?? "-")\ntaste: \(store.tasteSummary)\n"
            try? log.write(to: out.deletingPathExtension().appendingPathExtension("txt"), atomically: true, encoding: .utf8)
            SetupWizardState.shared.show = false   // 打开着的窗口会挡住退出
            app.showPalette = false
            if args.contains("--open-requests") { app.showRequests = false }
            if args.contains("--needs-you-test") {
                app.showRequests = false
                for request in chat.approvals { chat.answerApproval(request.id, false) }
            }
            QuickAsk.shared.close()
            for w in NSApp.windows { w.attachedSheet.map { w.endSheet($0) } }
            try? await Task.sleep(for: .seconds(0.5))
            if args.contains("--keep-test-chat") == false, val("--chat") != nil, let id = chat.selected { chat.delete(id) }
            NSApp.terminate(nil)
            // 万一有什么挡住了正常退出, 5 秒后强制退出 (自测不能留在后台)
            try? await Task.sleep(for: .seconds(5))
            chat.save(); chat.storage.flush()
            exit(0)
        }
    }
}
#endif

#if TOOLULA_SELFTEST
/// 校准用: 一次解码 RAW, 按清单渲染很多张 (长边 1560, sRGB JPEG), 和 Lightroom 渲染的参考图对比.
/// 清单 JSON: {"raw": 路径, "renders": [{"out": 路径, "settings": {...}, "gains": {"Contrast2012+": 0.8},
///             "look": {"boost": 1, "saturation": 1, "exposure": 0}}]}
extension AppDelegate {
    func runCalibrationBatch(_ spec: URL) {
        guard let d = try? Data(contentsOf: spec), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let raw = j["raw"] as? String, let renders = j["renders"] as? [[String: Any]] else { print("bad spec"); return }
        let r = Renderer.shared
        // 可选: 临时替换色调表和系数, 不用重新编译就能试不同的校准
        if let t = j["tables"] as? [String: [Double]] { for (k, v) in t { LUT.lightroomToneTable[k] = v } }
        if let t = j["tune"] as? [String: Double] { LUT.tune = t }
        var bases: [String: CIImage] = [:]
        for item in renders {
            let lk = item["look"] as? [String: Double] ?? [:]
            let look = Renderer.RawLook(boost: lk["boost"] ?? 1, saturation: lk["saturation"] ?? 1, exposure: lk["exposure"] ?? 0)
            let key = "\(look.boost)/\(look.saturation)/\(look.exposure)"
            if bases[key] == nil {
                Renderer.RawLook.override = look
                bases[key] = r.loadPreviewBase(URL(fileURLWithPath: raw), maxSide: 1560)
            }
            guard let base = bases[key], let out = item["out"] as? String else { continue }
            SliderCalibration.overrides = item["gains"] as? [String: Double] ?? [:]
            let settings = item["settings"] as? [String: Double] ?? [:]
            let img = r.renderEdited(base, settings: settings, patches: [], locals: [])
            try? r.writeJPEG(img, to: URL(fileURLWithPath: out))
        }
        Renderer.RawLook.override = nil
        SliderCalibration.overrides = [:]
        print("rendered \(renders.count)")
    }
}
#endif

#if TOOLULA_SELFTEST
extension SelfTest {
    /// Sample shots for the manta: two bursts, one exact copy and a few singles, inside the test home.
    static func albumFolder() -> URL? {
        guard let home = ProcessInfo.processInfo.environment["TOOLULA_TEST_HOME"], !home.isEmpty else { return nil }
        let folder = URL(fileURLWithPath: home).appendingPathComponent("Album", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder.appendingPathComponent("Trip"), withIntermediateDirectories: true)
        func scene(_ seed: UInt64, blur: Double = 0, shift: CGFloat = 0) -> CGImage? {
            var rng = seed
            func next() -> CGFloat { rng = rng &* 6364136223846793005 &+ 1442695040888963407; return CGFloat(rng >> 33) / CGFloat(1 << 31) }
            guard let ctx = CGContext(data: nil, width: 900, height: 600, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return nil }
            ctx.setFillColor(CGColor(red: next(), green: next(), blue: next(), alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: 900, height: 600))
            for _ in 0..<40 {
                ctx.setFillColor(CGColor(red: next(), green: next(), blue: next(), alpha: 1))
                let rect = CGRect(x: next() * 900 + shift, y: next() * 600, width: next() * 220 + 20, height: next() * 160 + 20)
                next() > 0.5 ? ctx.fillEllipse(in: rect) : ctx.fill(rect)
            }
            guard let image = ctx.makeImage(), blur > 0 else { return ctx.makeImage() }
            let blurred = CIImage(cgImage: image).clampedToExtent().applyingFilter("CIGaussianBlur", parameters: ["inputRadius": blur])
            return CIContext().createCGImage(blurred, from: CIImage(cgImage: image).extent)
        }
        let shots: [(String, UInt64, Double, CGFloat, String)] = [
            ("IMG_2101.jpg", 11, 0, 0, "2026:08:02 09:12:00"), ("IMG_2102.jpg", 11, 0.5, 5, "2026:08:02 09:12:02"),
            ("IMG_2103.jpg", 11, 0.4, 3, "2026:08:02 09:12:03"), ("IMG_2110.jpg", 12, 0, 0, "2026:08:02 11:40:00"),
            ("IMG_2120.jpg", 13, 0.5, 4, "2026:08:03 18:05:00"), ("IMG_2121.jpg", 13, 0, 0, "2026:08:03 18:05:01"),
            ("IMG_2130.jpg", 14, 0, 0, "2026:08:04 07:30:00"),
        ]
        for (name, seed, blur, shift, taken) in shots {
            let url = folder.appendingPathComponent(name)
            guard !FileManager.default.fileExists(atPath: url.path), let image = scene(seed, blur: blur, shift: shift),
                  let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil) else { continue }
            CGImageDestinationAddImage(dest, image, [kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: taken]] as CFDictionary)
            CGImageDestinationFinalize(dest)
        }
        let copy = folder.appendingPathComponent("Trip/IMG_2130 copy.jpg")
        if !FileManager.default.fileExists(atPath: copy.path) {
            try? FileManager.default.copyItem(at: folder.appendingPathComponent("IMG_2130.jpg"), to: copy)
        }
        return folder
    }
}
#endif
