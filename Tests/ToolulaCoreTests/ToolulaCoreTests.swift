import XCTest
@testable import ToolulaCore

final class ToolulaCoreTests: XCTestCase {
    var tempRoot: URL!
    var layout: CorePathLayout!
    var db: ToolulaDatabase!
    var manager: WorkspaceManager!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("toolula-core-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        layout = CorePathLayout(root: tempRoot.appendingPathComponent("Toolula", isDirectory: true))
        db = try ToolulaDatabase(layout: layout)
        manager = WorkspaceManager(store: db, layout: layout)
    }

    override func tearDownWithError() throws {
        db = nil
        manager = nil
        try? FileManager.default.removeItem(at: tempRoot)
    }

    // MARK: - Search & Legacy Import

    func testIndexAndSearchEnglishAndCJK() throws {
        let convId = UUID()
        let conv = ConversationIndexRecord(
            id: convId,
            title: "Lightroom 预设调试",
            model: "qwen3",
            workDir: "/tmp/demo",
            messageCount: 2,
            createdAt: Date(),
            updatedAt: Date()
        )
        let msgs = [
            IndexedMessage(id: UUID(), conversationId: convId, seq: 0, role: "user", text: "帮我检查 portrait retouch 的高光恢复"),
            IndexedMessage(id: UUID(), conversationId: convId, seq: 1, role: "assistant", text: "可以在修图面板调整高光和阴影参数")
        ]
        try db.upsertConversation(conv, messages: msgs)

        let englishHits = try db.searchMessages(query: "retouch")
        XCTAssertEqual(englishHits.count, 1)
        XCTAssertEqual(englishHits.first?.conversationId, convId)

        let cjkLongHits = try db.searchMessages(query: "高光恢复")
        XCTAssertEqual(cjkLongHits.count, 1)

        let cjkShortHits = try db.searchMessages(query: "修图")
        XCTAssertEqual(cjkShortHits.count, 1)
    }

    func testImportLegacyFilesPreservesOriginalJSON() throws {
        try layout.ensureDirectories()
        let chatId = UUID()
        let msgId = UUID()
        let legacyConv: [String: Any] = [
            "id": chatId.uuidString,
            "title": "旧对话迁移测试",
            "model": "mlx:qwen",
            "workDir": tempRoot.path,
            "created": Date().timeIntervalSinceReferenceDate,
            "updated": Date().timeIntervalSinceReferenceDate,
            "messages": [
                ["id": msgId.uuidString, "role": "user", "text": "如何合并包围曝光 HDR 照片？"]
            ]
        ]
        let chatFile = layout.chats.appendingPathComponent("\(chatId.uuidString).json")
        let chatData = try JSONSerialization.data(withJSONObject: legacyConv)
        try chatData.write(to: chatFile)

        let memId = UUID()
        let legacyMemories: [[String: Any]] = [
            ["id": memId.uuidString, "text": "偏好自然胶片色调", "created": Date().timeIntervalSinceReferenceDate]
        ]
        let memFile = layout.data.appendingPathComponent("memory.json")
        try JSONSerialization.data(withJSONObject: legacyMemories).write(to: memFile)

        let report = try db.importLegacyFiles(layout: layout)
        XCTAssertEqual(report.conversationCount, 1)
        XCTAssertEqual(report.messageCount, 1)
        XCTAssertEqual(report.memoryCount, 1)

        let hits = try db.searchMessages(query: "包围曝光")
        XCTAssertEqual(hits.count, 1)
        XCTAssertEqual(hits.first?.conversationId, chatId)

        XCTAssertTrue(FileManager.default.fileExists(atPath: chatFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: memFile.path))
    }

    // MARK: - Memories

    func testMemoryCRUDAndDeduplication() throws {
        let first = try db.addMemory("使用 Swift 5.10")
        let dup = try db.addMemory("使用 Swift 5.10")
        XCTAssertEqual(first.id, dup.id)
        XCTAssertEqual(try db.listMemories().count, 1)

        XCTAssertTrue(try db.removeMemory(identifier: first.shortId))
        XCTAssertEqual(try db.listMemories().count, 0)
    }

    // MARK: - Projects & Git Worktrees

    func testGitProjectAndWorktreeLifecycle() throws {
        let repoDir = tempRoot.appendingPathComponent("sample-repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
        try runGit(["init", "-b", "main"], cwd: repoDir.path)
        try runGit(["config", "user.email", "test@toolula.local"], cwd: repoDir.path)
        try runGit(["config", "user.name", "Toolula Test"], cwd: repoDir.path)
        try Data("hello\n".utf8).write(to: repoDir.appendingPathComponent("README.md"))
        try runGit(["add", "README.md"], cwd: repoDir.path)
        try runGit(["commit", "-m", "init"], cwd: repoDir.path)

        let project = try manager.addProject(path: repoDir.path)
        XCTAssertEqual(project.kind, .git)
        XCTAssertEqual(project.defaultBaseRef, "main")

        let allMain = try manager.listWorktrees(projectSelector: "id:\(project.id)")
        XCTAssertEqual(allMain.count, 1)
        XCTAssertTrue(allMain[0].isMain)

        let feature = try manager.createWorktree(
            name: "feat-orca-ui",
            projectSelector: "name:sample-repo",
            parentSelector: "id:\(allMain[0].id)",
            comment: "Redesign split pane UI"
        )
        XCTAssertEqual(feature.parentWorktreeId, allMain[0].id)
        XCTAssertEqual(feature.branch, "feat-orca-ui")
        XCTAssertTrue(FileManager.default.fileExists(atPath: feature.path))

        let updated = try manager.setWorktree(
            selector: "branch:feat-orca-ui",
            status: .inReview,
            unread: true
        )
        XCTAssertEqual(updated.status, .inReview)
        XCTAssertTrue(updated.unread)

        // Modify a file inside the new worktree and check changedFiles
        try Data("changed\n".utf8).write(to: URL(fileURLWithPath: feature.path).appendingPathComponent("README.md"))
        let changes = try manager.changedFiles(selector: "id:\(feature.id)")
        XCTAssertEqual(changes.count, 1)
        XCTAssertEqual(changes.first?.path, "README.md")

        // Main worktree cannot be removed without force
        XCTAssertThrowsError(try manager.removeWorktree(selector: "id:\(allMain[0].id)"))

        try manager.removeWorktree(selector: "id:\(feature.id)", force: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: feature.path))
        XCTAssertEqual(try manager.listWorktrees(projectSelector: "id:\(project.id)").count, 1)
    }

    func testFolderWorkspaceHierarchy() throws {
        let photoDir = tempRoot.appendingPathComponent("TokyoTrip", isDirectory: true)
        try FileManager.default.createDirectory(at: photoDir, withIntermediateDirectories: true)

        let project = try manager.addProject(path: photoDir.path, kind: .folder)
        XCTAssertEqual(project.kind, .folder)

        let sub = try manager.createWorktree(name: "Film Grade", projectSelector: "id:\(project.id)", noParent: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sub.path))

        let found = try manager.currentWorktree(cwd: sub.path)
        XCTAssertEqual(found?.id, sub.id)
    }

    // MARK: - Phase 2: PTY Terminal, Split Layout & Browser State

    func testTerminalSessionPTYReadWriteAndExit() async throws {
        let session = try TerminalSession(
            worktreeId: "wt_test",
            workDir: tempRoot.path,
            title: "test-pty",
            command: "echo toolula-pty-ok && exit 0"
        )
        let exited = await session.wait(for: .exit, timeoutSeconds: 5)
        XCTAssertTrue(exited)
        let readResult = session.read(cursor: 0)
        XCTAssertTrue(readResult.text.contains("toolula-pty-ok"), "Expected PTY output, got: \(readResult.text)")
        XCTAssertFalse(readResult.running)
        session.close()
    }

    func testSplitTreeLayoutAndBrowserStatePersistence() throws {
        let folder = tempRoot.appendingPathComponent("ui-proj", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let proj = try manager.addProject(path: folder.path, kind: .folder)
        let wt = try XCTUnwrap(try manager.listWorktrees(projectSelector: "id:\(proj.id)").first)

        let chatTab = WorkspaceTab(title: "Chat", kind: .chat(conversationId: UUID()))
        let termTab = WorkspaceTab(title: "zsh", kind: .terminal(handle: "term_1"))
        let leaf = WorkspacePaneNode.leaf(id: UUID(), tabs: [chatTab], activeTabId: chatTab.id)
        let split = leaf.splittingLeaf(leaf.id, axis: .horizontal, newTab: termTab)
        try db.saveLayout(split, forWorktreeId: wt.id)

        let loaded = try XCTUnwrap(try db.loadLayout(forWorktreeId: wt.id))
        if case .split(_, let axis, _, let first, let second) = loaded {
            XCTAssertEqual(axis, .horizontal)
            XCTAssertTrue(first.containsLeaf(leaf.id))
            XCTAssertNotEqual(first.id, second.id)
        } else {
            XCTFail("Expected split node")
        }

        let profile = BrowserProfile(id: "work", name: "Work")
        try db.upsertBrowserProfile(profile)
        XCTAssertTrue(try db.listBrowserProfiles().contains(where: { $0.id == "work" }))

        let note = BrowserAnnotation(pageId: "page_1", url: "https://example.com", note: "Fix header alignment")
        try db.addBrowserAnnotation(note)
        XCTAssertEqual(try db.listBrowserAnnotations(pageId: "page_1", unsentOnly: true).count, 1)
        try db.markAnnotationsSent(pageId: "page_1")
        XCTAssertEqual(try db.listBrowserAnnotations(pageId: "page_1", unsentOnly: true).count, 0)
    }

    func testFleetPersistenceAndMailboxGate() throws {
        let db = try ToolulaDatabase(layout: layout)
        let run = FleetRunRecord(
            title: "Refactor UI",
            prompt: "Upgrade settings layout",
            projectId: "proj_1",
            parentWorktreeId: "proj_1::/tmp/repo",
            strategy: .raceBranches
        )
        try db.upsertFleetRun(run)

        var worker = FleetWorkerRecord(
            runId: run.id,
            name: "feat-race-a",
            role: "Plan A",
            runner: .pelorusLocal,
            modelId: "local-qwen",
            worktreeId: "proj_1::/tmp/repo-a",
            branch: "feat-race-a",
            status: .running,
            summary: "Working"
        )
        try db.upsertFleetWorker(worker)

        worker.status = .inReview
        worker.changedFileCount = 3
        worker.additions = 42
        worker.deletions = 7
        try db.upsertFleetWorker(worker)

        let runs = try db.listFleetRuns()
        XCTAssertEqual(runs.first?.id, run.id)
        let workers = try db.listFleetWorkers(runId: run.id)
        XCTAssertEqual(workers.count, 1)
        XCTAssertEqual(workers[0].status, .inReview)
        XCTAssertEqual(workers[0].additions, 42)

        let gate = MailboxMessage(
            runId: run.id,
            workerId: worker.id,
            worktreeId: worker.worktreeId,
            fromName: "Plan A",
            kind: .approval,
            title: "Run tests",
            body: "swift test"
        )
        try db.addMailboxMessage(gate)
        XCTAssertEqual(try db.listMailboxMessages(runId: run.id, unresolvedOnly: true).count, 1)

        try db.resolveMailboxMessage(id: gate.id, resolution: "approved")
        XCTAssertEqual(try db.listMailboxMessages(runId: run.id, unresolvedOnly: true).count, 0)
        XCTAssertEqual(try db.listMailboxMessages(runId: run.id).first?.resolution, "approved")
    }

    func testWorktreeDiffStatAndMergeAdopt() throws {
        let repo = tempRoot.appendingPathComponent("merge-repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try runGit(["init", "-b", "main"], cwd: repo.path)
        try runGit(["config", "user.email", "test@toolula.com"], cwd: repo.path)
        try runGit(["config", "user.name", "Test"], cwd: repo.path)
        try Data("base\n".utf8).write(to: repo.appendingPathComponent("README.md"))
        try runGit(["add", "."], cwd: repo.path)
        try runGit(["commit", "-m", "initial"], cwd: repo.path)

        let db = try ToolulaDatabase(layout: layout)
        let mgr = WorkspaceManager(store: db, layout: layout)
        let proj = try mgr.addProject(path: repo.path, kind: .git)
        let mainWT = try XCTUnwrap(try mgr.listWorktrees(projectSelector: "id:\(proj.id)").first)
        let childWT = try mgr.createWorktree(name: "feat-adopt", projectSelector: "id:\(proj.id)", parentSelector: "id:\(mainWT.id)")

        try Data("base\nupdated line\n".utf8).write(to: URL(fileURLWithPath: childWT.path).appendingPathComponent("README.md"))
        try Data("print(\"ok\")\n".utf8).write(to: URL(fileURLWithPath: childWT.path).appendingPathComponent("NewFile.swift"))

        let stat = try mgr.diffStat(selector: "id:\(childWT.id)")
        XCTAssertEqual(stat.filesChanged, 2)
        XCTAssertGreaterThanOrEqual(stat.additions, 1)

        let outcome = try mgr.mergeWorktree(
            sourceSelector: "id:\(childWT.id)",
            targetSelector: "id:\(mainWT.id)",
            commitMessage: "Adopt child branch",
            removeSourceAfterMerge: true
        )
        XCTAssertTrue(outcome.removedSource)
        XCTAssertEqual(outcome.targetBranch, "main")

        let mergedFile = repo.appendingPathComponent("NewFile.swift")
        XCTAssertTrue(FileManager.default.fileExists(atPath: mergedFile.path))
        let readmeText = try String(contentsOf: repo.appendingPathComponent("README.md"), encoding: .utf8)
        XCTAssertTrue(readmeText.contains("updated line"))
        XCTAssertEqual(try mgr.listWorktrees(projectSelector: "id:\(proj.id)").count, 1)
    }

    func testCLIAgentDiscoveryAndLaunchCommand() throws {
        let binDir = tempRoot.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        let fakeClaude = binDir.appendingPathComponent("claude")
        try Data("#!/bin/sh\necho ok\n".utf8).write(to: fakeClaude)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeClaude.path)

        let found = CLIAgentDiscovery.discoverInstalled(in: [binDir.path])
        XCTAssertEqual(found.first(where: { $0.kind == .claudeCode })?.installed, true)
        XCTAssertEqual(found.first(where: { $0.kind == .codex })?.installed, false)

        let cmd = CLIAgentDiscovery.launchCommand(
            kind: .claudeCode,
            binaryPath: fakeClaude.path,
            prompt: "fix 'bug' now"
        )
        XCTAssertTrue(cmd.contains("-p 'fix '\"'\"'bug'\"'\"' now'"))

        let codexCmd = CLIAgentDiscovery.launchCommand(kind: .codex, binaryPath: "/usr/local/bin/codex", prompt: "hello")
        XCTAssertEqual(codexCmd, "'/usr/local/bin/codex' exec 'hello'")
    }

    func testBotsPersistenceAndRunsAndMailbox() throws {
        let db = try ToolulaDatabase(layout: layout)
        let bot = BotRecord(
            name: "NightlyGuard",
            role: "CI & Diff Sentinel",
            preamble: "Run swift test nightly and summarize failures.",
            runner: .claudeCode,
            scheduleKind: .cron,
            cronExpression: "0 9 * * 1-5",
            workspaceMode: .isolatedChildWorktree,
            heartbeatSeconds: 180,
            memoryJournal: "[12-17] 109/109 tests passed",
            connectors: [BotConnectorBinding(kind: .github, target: "ToolulaAI/bream")]
        )
        try db.upsertBot(bot)

        let byName = try db.getBot(selector: "nightlyguard")
        XCTAssertEqual(byName?.id, bot.id)
        XCTAssertEqual(byName?.connectors.first?.kind, .github)
        XCTAssertEqual(byName?.workspaceMode, .isolatedChildWorktree)

        var run = BotRunRecord(
            botId: bot.id,
            triggerReason: "cron",
            worktreeId: "proj::/tmp/bot-wt",
            branch: "bot-nightlyguard",
            status: .running,
            summary: "Checking branch"
        )
        try db.upsertBotRun(run)
        run.status = .completed
        run.changedFileCount = 2
        run.additions = 15
        try db.upsertBotRun(run)

        let runs = try db.listBotRuns(botId: bot.id)
        XCTAssertEqual(runs.count, 1)
        XCTAssertEqual(runs[0].status, .completed)
        XCTAssertEqual(runs[0].additions, 15)

        // Ensure universal agent_mailbox accepts BotRunRecord IDs cleanly under FK=ON
        let mail = MailboxMessage(
            runId: run.id,
            worktreeId: run.worktreeId,
            fromName: bot.name,
            kind: .needsYou,
            title: "Approve migration",
            body: "swift test"
        )
        try db.addMailboxMessage(mail)
        XCTAssertEqual(try db.listMailboxMessages(runId: run.id).count, 1)

        try db.deleteBot(id: bot.id)
        XCTAssertTrue(try db.listBots().isEmpty)
        XCTAssertTrue(try db.listBotRuns(botId: bot.id).isEmpty)
    }

    func testCronExpressionMatcherAndScheduling() throws {
        let matcher = try XCTUnwrap(CronExpressionMatcher(expression: "15 9 * * 1-5"))
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!

        // 2026-12-17 is Thursday (weekday=5 in Calendar, 4 in POSIX)
        let thu0915 = cal.date(from: DateComponents(year: 2026, month: 12, day: 17, hour: 9, minute: 15))!
        let thu0916 = cal.date(from: DateComponents(year: 2026, month: 12, day: 17, hour: 9, minute: 16))!
        let sat0915 = cal.date(from: DateComponents(year: 2026, month: 12, day: 19, hour: 9, minute: 15))!

        XCTAssertTrue(matcher.matches(thu0915, calendar: cal))
        XCTAssertFalse(matcher.matches(thu0916, calendar: cal))
        XCTAssertFalse(matcher.matches(sat0915, calendar: cal))

        let nextFromFri = cal.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 10, minute: 0))!
        let nextFire = try XCTUnwrap(matcher.nextFireDate(after: nextFromFri, calendar: cal))
        let nextComps = cal.dateComponents([.year, .month, .day, .hour, .minute], from: nextFire)
        XCTAssertEqual(nextComps.day, 21) // Monday Dec 21
        XCTAssertEqual(nextComps.hour, 9)
        XCTAssertEqual(nextComps.minute, 15)

        let stepMatcher = try XCTUnwrap(CronExpressionMatcher(expression: "*/15 * * * *"))
        XCTAssertTrue(stepMatcher.minutes == Set([0, 15, 30, 45]))
        XCTAssertNil(CronExpressionMatcher(expression: "invalid cron"))
    }

    func testOrcaPluginInstallSettingsAndWorkerExecution() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pelorus-plugin-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let srcPlugin = root.appendingPathComponent("mock-model-usage", isDirectory: true)
        let srcCode = srcPlugin.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: srcCode, withIntermediateDirectories: true)

        let manifestJSON = """
        {
          "manifestVersion": 2,
          "id": "model-usage",
          "name": "Orca model usage",
          "version": "0.1.1",
          "execution": "trusted-worker",
          "pluginApi": 1,
          "main": "src/worker.ts",
          "contributes": {
            "panels": [
              { "id": "model-usage", "title": "Orca model usage", "icon": "bar-chart-3", "entry": "src/panel.tsx", "ui": "components" }
            ],
            "settings": [
              { "key": "refreshIntervalSec", "title": "Auto-refresh interval", "type": "integer", "default": 30 },
              { "key": "includeCacheInTotal", "title": "Include cache tokens in totals", "type": "boolean", "default": true }
            ]
          },
          "capabilities": [{ "kind": "storage:own" }, { "kind": "settings:own" }]
        }
        """
        try Data(manifestJSON.utf8).write(to: srcPlugin.appendingPathComponent("orca-plugin.json"))

        let scannerTS = """
        export interface SampleStats { value: number }
        export function computeSample(mult: number): SampleStats {
          return { value: 21 * mult };
        }
        """
        try Data(scannerTS.utf8).write(to: srcCode.appendingPathComponent("scanner.ts"))

        let workerTS = """
        import type { OrcaWorkerApi } from 'orca/worker';
        import { computeSample, type SampleStats } from './scanner';

        export default function activate(orca: OrcaWorkerApi): void {
          orca.panels.handle('usage.ping', async (input: { mult?: number } | undefined) => {
            const mult = typeof input?.mult === 'number' ? input.mult : 2;
            const stats: SampleStats = computeSample(mult);
            await orca.storage.set('lastValue', stats.value);
            return { value: stats.value, settingInterval: await orca.settings.get('refreshIntervalSec') };
          });
        }
        """
        try Data(workerTS.utf8).write(to: srcCode.appendingPathComponent("worker.ts"))

        let layout = CorePathLayout(root: root.appendingPathComponent("ToolulaHome", isDirectory: true))
        let pm = OrcaPluginManager(layout: layout)
        let installed = try pm.install(source: srcPlugin.path)
        XCTAssertEqual(installed.id, "model-usage")
        XCTAssertEqual(installed.manifest.version, "0.1.1")
        XCTAssertEqual(pm.list().count, 1)
        XCTAssertEqual(pm.loadSettings(pluginId: "model-usage")["refreshIntervalSec"]?.intValue, 30)

        try pm.setEnabled(id: "model-usage", enabled: false)
        XCTAssertEqual(pm.plugin(id: "model-usage")?.enabled, false)
        try pm.setEnabled(id: "model-usage", enabled: true)

        if OrcaWorkerHost.findNodeExecutable() != nil {
            let out = try OrcaWorkerHost.call(
                plugin: installed,
                method: "usage.ping",
                input: Data(#"{"mult":3}"#.utf8),
                manager: pm
            )
            let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: out) as? [String: Any])
            XCTAssertEqual(obj["value"] as? Int, 63)
            XCTAssertEqual(obj["settingInterval"] as? Int, 30)
            XCTAssertEqual(pm.loadStorage(pluginId: "model-usage")["lastValue"]?.intValue, 63)
        }

        try pm.remove(id: "model-usage")
        XCTAssertTrue(pm.list().isEmpty)
    }

    func testLocalUsageScannerParsesClaudeAntigravityGeminiCodexAndOrcaFiles() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("pelorus-usage-scan-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let home = root.appendingPathComponent("home", isDirectory: true)
        let orcaSupport = root.appendingPathComponent("orca-support", isDirectory: true)
        let codexHome = home.appendingPathComponent(".codex", isDirectory: true)

        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let isoNow = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: Double(nowMs) / 1000.0))

        // 1. Claude JSONL with duplicate message.id
        let claudeProj = home.appendingPathComponent(".claude/projects/demo", isDirectory: true)
        try FileManager.default.createDirectory(at: claudeProj, withIntermediateDirectories: true)
        let claudeLines = [
            #"{"type":"assistant","timestamp":"\#(isoNow)","sessionId":"c-1","message":{"id":"msg_1","model":"claude-sonnet-4-6","usage":{"input_tokens":100,"output_tokens":50,"cache_creation_input_tokens":20,"cache_read_input_tokens":30}}}"#,
            #"{"type":"assistant","timestamp":"\#(isoNow)","sessionId":"c-1","message":{"id":"msg_1","model":"claude-sonnet-4-6","usage":{"input_tokens":100,"output_tokens":50,"cache_creation_input_tokens":20,"cache_read_input_tokens":30}}}"#
        ].joined(separator: "\n")
        try Data(claudeLines.utf8).write(to: claudeProj.appendingPathComponent("c-1.jsonl"))

        // 2. Antigravity transcript.jsonl
        let agyLog = orcaSupport.appendingPathComponent("agy-sessions/s1/brain/conv-1/.system_generated/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: agyLog, withIntermediateDirectories: true)
        let agyLine = #"{"type":"PLANNER_RESPONSE","step_index":0,"created_at":\#(nowMs),"model":"gemini-3.5-pro","input_tokens":400,"output_tokens":120,"cache_read_tokens":80}"#
        try Data(agyLine.utf8).write(to: agyLog.appendingPathComponent("transcript.jsonl"))

        // 3. Gemini chat JSON
        let gemChats = home.appendingPathComponent(".gemini/tmp/proj/chats", isDirectory: true)
        try FileManager.default.createDirectory(at: gemChats, withIntermediateDirectories: true)
        let gemJSON = #"{"sessionId":"g-1","messages":[{"id":"m1","model":"gemini-2.5-pro","timestamp":\#(nowMs),"tokens":{"input":200,"output":40,"thoughts":10,"cached":50}}]}"#
        try Data(gemJSON.utf8).write(to: gemChats.appendingPathComponent("chat.json"))

        // 4. Codex session JSONL
        let codexSess = codexHome.appendingPathComponent("sessions/2026", isDirectory: true)
        try FileManager.default.createDirectory(at: codexSess, withIntermediateDirectories: true)
        let codexLines = [
            #"{"type":"session_meta","timestamp":\#(nowMs),"payload":{"id":"codex-1"}}"#,
            #"{"type":"turn_context","timestamp":\#(nowMs),"payload":{"model":"gpt-5-codex"}}"#,
            #"{"type":"event_msg","timestamp":\#(nowMs),"payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":300,"cached_input_tokens":100,"output_tokens":60,"reasoning_output_tokens":40}}}}"#
        ].joined(separator: "\n")
        try Data(codexLines.utf8).write(to: codexSess.appendingPathComponent("rollout.jsonl"))

        // 5. Orca quota readings & stats
        let readingsJSON = #"{"series":{"local|claude|default|session":{"windowMinutes":300,"points":[[\#(nowMs),42,\#(nowMs + 3600_000)]]}}}"#
        try Data(readingsJSON.utf8).write(to: orcaSupport.appendingPathComponent("orca-usage-readings.json"))
        let statsJSON = #"{"aggregates":{"totalAgentsSpawned":12,"totalAgentTimeMs":95000}}"#
        try Data(statsJSON.utf8).write(to: orcaSupport.appendingPathComponent("orca-stats.json"))

        let snap = LocalUsageScanner.scan(options: LocalUsageScanOptions(
            homeDirectory: home,
            orcaSupportDirectory: orcaSupport,
            codexHomeDirectory: codexHome,
            nowMs: nowMs
        ))

        XCTAssertEqual(snap.models.count, 4)
        // Total direct = (100+50) + (400+120) + (200+50) + (300+100) = 1320
        XCTAssertEqual(snap.totals.last5h.tokens.directTotal, 1320)
        // Total all = 1320 + (20+30) + 80 + 50 + 100 = 1600
        XCTAssertEqual(snap.totals.last5h.tokens.allTotal, 1600)
        XCTAssertEqual(snap.totals.last5h.requests, 4)
        XCTAssertEqual(snap.quotaReadings.first?.label, "Claude 5h Session")
        XCTAssertEqual(snap.quotaReadings.first?.usedPercent, 42)
        XCTAssertEqual(snap.orcaStats?.totalAgentsSpawned, 12)
        XCTAssertEqual(snap.orcaStats?.totalAgentTimeMs, 95_000)
    }

    func testDaemonHTTPServerHealthStatusWebhooksSSEAndMailboxResolve() throws {
        let layout = CorePathLayout(root: FileManager.default.temporaryDirectory
            .appendingPathComponent("pelorus-daemon-test-\(UUID().uuidString)", isDirectory: true))
        defer { try? FileManager.default.removeItem(at: layout.root) }

        let db = try ToolulaDatabase(layout: layout)
        let bot = BotRecord(
            name: "PR Reviewer",
            role: "Code Review",
            preamble: "Review incoming PRs",
            connectors: [BotConnectorBinding(kind: .github, target: "ToolulaAI/bream")]
        )
        try db.upsertBot(bot)

        let mail = MailboxMessage(
            runId: "run_daemon_test",
            fromName: "Claude CLI",
            kind: .needsYou,
            title: "Approve migration",
            body: "swift test"
        )
        try db.addMailboxMessage(mail)

        let server = PelorusDaemonServer(db: db, layout: layout, host: "127.0.0.1", port: 0)
        let desc = try server.start()
        defer { server.stop() }
        XCTAssertGreaterThan(desc.port, 0)
        XCTAssertNotNil(PelorusDaemonServer.readRunningDescriptor(layout: layout))

        func httpRequest(_ method: String, _ path: String, json: [String: Any]? = nil, headers: [String: String] = [:]) throws -> (Int, [String: Any]) {
            var req = URLRequest(url: URL(string: "\(desc.baseURLString)\(path)")!, timeoutInterval: 5)
            req.httpMethod = method
            for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
            if let json {
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = try JSONSerialization.data(withJSONObject: json)
            }
            let sem = DispatchSemaphore(value: 0)
            var statusCode = 0
            var outObj: [String: Any] = [:]
            URLSession.shared.dataTask(with: req) { data, resp, err in
                XCTAssertNil(err)
                statusCode = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if let data, let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    outObj = parsed
                }
                sem.signal()
            }.resume()
            XCTAssertEqual(sem.wait(timeout: .now() + 5), .success)
            return (statusCode, outObj)
        }

        // 1. GET /health
        let (healthCode, health) = try httpRequest("GET", "/health")
        XCTAssertEqual(healthCode, 200)
        XCTAssertEqual(health["ok"] as? Bool, true)
        XCTAssertEqual(health["service"] as? String, "pelorus-daemon")

        // 2. Slack url_verification echo
        let (slackCode, slackResp) = try httpRequest("POST", "/v1/webhooks/slack", json: [
            "type": "url_verification",
            "challenge": "abc-xyz-challenge"
        ])
        XCTAssertEqual(slackCode, 200)
        XCTAssertEqual(slackResp["challenge"] as? String, "abc-xyz-challenge")

        // 3. GitHub PR webhook matches Bot & queues run + persists connector_events
        let (ghCode, ghResp) = try httpRequest(
            "POST",
            "/v1/webhooks/github",
            json: [
                "action": "opened",
                "repository": ["full_name": "ToolulaAI/bream"],
                "pull_request": ["title": "Add Phase 5 daemon"]
            ],
            headers: ["X-GitHub-Event": "pull_request"]
        )
        XCTAssertEqual(ghCode, 200)
        let ghResult = try XCTUnwrap(ghResp["result"] as? [String: Any])
        XCTAssertEqual(ghResult["matchedBotIds"] as? [String], [bot.id])
        XCTAssertEqual((ghResult["triggeredRunIds"] as? [String])?.count, 1)
        XCTAssertEqual(try db.listBotRuns(botId: bot.id).count, 1)
        XCTAssertEqual(try db.listConnectorEvents().first?.eventName, "pull_request")

        // 4. POST /v1/bots/:id/trigger
        let (trigCode, _) = try httpRequest("POST", "/v1/bots/\(bot.id)/trigger", json: ["prompt": "Run checks"])
        XCTAssertEqual(trigCode, 200)
        XCTAssertEqual(try db.listBotRuns(botId: bot.id).count, 2)

        // 5. POST /v1/fleet/mailbox/:id/resolve
        let (resCode, _) = try httpRequest("POST", "/v1/fleet/mailbox/\(mail.id)/resolve", json: ["approved": true, "note": "lgtm"])
        XCTAssertEqual(resCode, 200)
        XCTAssertTrue(try db.listMailboxMessages(unresolvedOnly: true).isEmpty)

        // 6. GET /v1/events (SSE stream initial frame check)
        let sseSem = DispatchSemaphore(value: 0)
        var sseText = ""
        final class SSEDelegate: NSObject, URLSessionDataDelegate {
            var collected = Data()
            let onChunk: (String) -> Void
            init(onChunk: @escaping (String) -> Void) { self.onChunk = onChunk }
            func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
                collected.append(data)
                if let str = String(data: collected, encoding: .utf8), str.contains("event: connected") {
                    onChunk(str)
                    dataTask.cancel()
                }
            }
        }
        let sseDelegate = SSEDelegate { txt in
            sseText = txt
            sseSem.signal()
        }
        let sseSession = URLSession(configuration: .ephemeral, delegate: sseDelegate, delegateQueue: nil)
        sseSession.dataTask(with: URL(string: "\(desc.baseURLString)/v1/events")!).resume()
        XCTAssertEqual(sseSem.wait(timeout: .now() + 5), .success)
        XCTAssertTrue(sseText.contains("event: connected"))
        sseSession.invalidateAndCancel()
    }

    private func runGit(_ args: [String], cwd: String) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = args
        p.currentDirectoryURL = URL(fileURLWithPath: cwd, isDirectory: true)
        try p.run()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0, "git \(args.joined(separator: " ")) failed")
    }
}
