#if TOOLULA_SELFTEST
import SwiftUI
import ToolulaCore

/// The page for a new conversation, inside a test home. The message waits for approval, so no agent runs.
@MainActor
enum StartSelfTest {
    static func run(out: URL) async {
        var log = ""
        func check(_ name: String, _ passed: Bool) { log += "\(passed ? "ok" : "FAILED"): \(name)\n" }
        defer { try? log.write(to: out.deletingPathExtension().appendingPathExtension("start.txt"), atomically: true, encoding: .utf8) }
        guard let home = ProcessInfo.processInfo.environment["TOOLULA_TEST_HOME"], !home.isEmpty,
              let db = CoreBridge.shared.database, let app = AppDelegate.current?.app, let chat = AppDelegate.current?.chat else { return check("test home", false) }
        app.section = .workspace
        let workbench = WorkbenchState.shared, task = NewTask.shared
        for name in ["Recipes", "Website", "Weather", "Notes", "PhotoShelf"] {
            let folder = home + "/" + name
            try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            workbench.addProject(path: folder, kind: .folder)
        }
        func pause(_ seconds: Double = 1.2) async { try? await Task.sleep(for: .seconds(seconds)) }
        guard let first = workbench.selectedWorktree else { return check("project", false) }
        // The window may still be opening on a busy Mac.
        let begin = Date()
        while task.model?.session.worktreeId != first.id, Date().timeIntervalSince(begin) < 8 { await pause(0.1) }
        check("an empty project shows the page (\(String(format: "%.1f", Date().timeIntervalSince(begin))) s)", task.model?.session.worktreeId == first.id)
        await pause()
        task.lose()
        await pause(0.5)
        check("a missing field comes back by itself", task.model?.session.worktreeId == first.id)
        OrchestrationSelfTest.shoot(out, "empty")

        workbench.openNewChat(chat: chat)
        await pause(0.5)
        check("a chat is open", !workbench.showStart && workbench.focusedLeaf.tabs.count == 1)
        app.newChat(chat)
        await pause()
        check("new conversation opens the page beside the tabs", workbench.showStart && workbench.focusedLeaf.tabs.count == 1 && !workbench.inspectorVisible)
        task.model?.draft = "Skip damaged photos during import and list them in a report."
        await pause(0.5)
        OrchestrationSelfTest.shoot(out, "draft")

        guard let other = workbench.worktrees.first(where: { $0.projectId != first.projectId }) else { return check("second project", false) }
        let before = task.model?.session.id
        workbench.selectedWorktreeId = other.id
        workbench.start()
        await pause()
        check("the message moves to the other project", task.model?.session.worktreeId == other.id && task.model?.draft.hasPrefix("Skip damaged") == true)
        check("the empty conversation left behind is gone", before.map { (try? db.agentSession(id: $0, worktreeId: first.id)) == nil } ?? false)
        let agent = task.model?.session.provider == .codex ? NativeAgent.claude : .codex
        task.choose(CLIChatModel.id(agent, ""))
        await pause(0.5)
        check("the message stays with another agent", task.model?.session.provider == agent && task.model?.draft.hasPrefix("Skip damaged") == true)
        task.choose(CLIChatModel.id(.claude, ""))
        await pause(0.5)
        check("not in the history before it is sent", (try? db.agentHistory(worktreeId: other.id))?.isEmpty == true)
        CLIChatModel.prepare(CLIChatModel.id(.codex, ""), effort: nil, directory: first.path)
        CLIChatModel.discardPrepared()
        guard let model = task.model else { return check("message", false) }
        check("the Chat page leaves it alone", (try? db.agentSession(id: model.session.id, worktreeId: other.id)) != nil)

        workbench.showTaskBoard = true
        check("the task board closes the page", !workbench.showStart)
        workbench.start()
        check("the page closes the task board", workbench.showStart && !workbench.showTaskBoard)
        await pause(0.5)
        check("the message is still there", task.model?.draft.hasPrefix("Skip damaged") == true)

        guard model.installed else { return check("Claude Code is installed", false) }
        model.requireApproval = true
        model.send()
        await pause(1.5)
        check("sending opens the conversation", !workbench.showStart && task.model == nil && workbench.focusedLeaf.tabs.contains { "\($0)".contains(model.session.id.uuidString) })
        check("it is in the history now", (try? db.agentHistory(worktreeId: other.id))?.count == 1)
        OrchestrationSelfTest.shoot(out, "sent")
    }
}
#endif
