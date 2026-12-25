#if TOOLULA_SELFTEST
import SwiftUI
import ToolulaCore

/// The Bots page empty and busy, and the GitHub page. Nothing is started or sent.
@MainActor
enum BotsSelfTest {
    static func run(out: URL) async {
        guard let (db, tree) = ConversationSelfTest.open() else { return }
        let bots = BotOrchestrator.shared, workbench = WorkbenchState.shared
        func github(_ name: String) async {
            await ConversationSelfTest.picture(GitHubTriggersSheet(bots: bots, gateway: "http://127.0.0.1:7317"), CGSize(width: 660, height: 600), out, name)
        }
        func page(_ name: String, _ height: CGFloat) async {
            await ConversationSelfTest.picture(BotsBoardView(workbench: workbench).environmentObject(ChatStore()).environmentObject(AppState()),
                                               CGSize(width: 1000, height: height), out, name)
        }
        workbench.showPositions = false
        workbench.showBotsBoard = true
        try? await Task.sleep(for: .seconds(1))
        OrchestrationSelfTest.shoot(out, "empty")
        await github("github-none")
        do {
            func add(_ name: String, _ duty: String, _ cron: String?, _ runner: AgentRunnerKind = .claudeCode, on: Bool = true, links: [BotConnectorBinding] = []) throws -> BotRecord {
                var bot = BotRecord(name: name, role: "", preamble: duty, projectId: tree.projectId, runner: runner, scheduleKind: cron == nil ? .manual : .cron,
                                    cronExpression: cron ?? "0 9 * * *", workspaceMode: .mainCheckout, enabled: on, connectors: links)
                bot.nextRunAt = BotOrchestrator.computeNextRun(for: bot)
                try db.upsertBot(bot)
                return bot
            }
            let night = try add("Night watch", "Read what changed since yesterday and look for mistakes. Write a short report.", "30 2 * * *",
                                links: [.init(kind: .slack, target: "https://hooks.example.com/x")])
            let fixer = try add("Fixer", "Find the cause of a bug, repair it and add a test.", nil, .codex, links: [.init(kind: .github, target: "studio/photoshelf")])
            let notes = try add("Release notes", "Collect finished work every Friday and write the notes for the next version.", "0 16 * * 5", on: false)
            bots.reload()
            if let member = PodMember.member(.octopus) { _ = bots.hireLocal(member) }
            let now = Date()
            func ran(_ bot: BotRecord, _ reason: String, _ status: BotRunStatus, _ text: String, files: Int = 0, ago: Double) throws {
                try db.upsertBotRun(BotRunRecord(botId: bot.id, triggerReason: reason, worktreeId: files > 0 ? tree.id : nil, branch: files > 0 ? "orkyn/fix" : nil, status: status, summary: text,
                                                 changedFileCount: files, additions: files * 21, deletions: files * 4, startedAt: now.addingTimeInterval(-ago - 200),
                                                 finishedAt: [.completed, .failed, .cancelled].contains(status) ? now.addingTimeInterval(-ago) : nil))
            }
            try ran(fixer, "github:studio/photoshelf#7", .queued, "The import shows some photos twice. Please find the cause and add a test.", ago: 240)
            try ran(fixer, "manual", .completed, "The import now skips damaged photos and lists them in the report. A new test covers a truncated JPEG.", files: 3, ago: 5400)
            try ran(night, "cron", .completed, "No mistakes found. 212 tests passed in 4 minutes.", ago: 30000)
            try ran(night, "cron", .failed, "The tests could not start: the package list is locked by another process.", ago: 116000)
            try ran(notes, "manual", .cancelled, "", ago: 260000)
            bots.reload()
            OrchestrationSelfTest.shoot(out, "main")
            try? await Task.sleep(for: .seconds(1))
            OrchestrationSelfTest.shoot(out, "main")
            await page("page", 1500)
            _ = try bots.saveGitHubTrigger(repo: "studio/photoshelf", allowed: ["ann", "bo"], command: "/orkyn", autoReply: false)
            _ = try bots.saveGitHubTrigger(repo: "studio/website", allowed: ["ann"], command: "/orkyn", autoReply: true)
            await github("github")
            bots.assign(fixer, repository: "studio/website")
            let owned = bots.boundRepositories["studio/website"]?.map(\.name) ?? []
            print("assigned:", owned, "address:", GitHubTriggersSheet.repository("https://github.com/studio/photoshelf.git"), GitHubTriggersSheet.repository(" https://github.com/a/b/issues/7?x=1"))
        } catch { try? "\(error)".write(to: out.appendingPathExtension("txt"), atomically: true, encoding: .utf8) }
    }
}
#endif
