#if TOOLULA_SELFTEST
import SwiftUI
import ToolulaCore

/// New workspace and tidying up, on screen, with a real repository in the test home.
@MainActor
enum WorkspaceSelfTest {
    static func run(out: URL) async {
        guard let home = ProcessInfo.processInfo.environment["TOOLULA_TEST_HOME"], !home.isEmpty, let manager = CoreBridge.shared.workspaces else { return }
        var log = ""
        func check(_ name: String, _ ok: Bool, _ detail: String = "") { log += "\(ok ? "ok  " : "FAIL") \(name) \(detail)\n" }
        defer { try? log.write(to: out.deletingPathExtension().appendingPathExtension("space.txt"), atomically: true, encoding: .utf8) }
        let root = home + "/PhotoShelf"
        func shell(_ script: String, _ folder: String) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/zsh")
            process.arguments = ["-c", "export GIT_AUTHOR_NAME=T GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=T GIT_COMMITTER_EMAIL=t@example.com; " + script]
            process.currentDirectoryURL = URL(fileURLWithPath: folder)
            try? process.run()
            process.waitUntilExit()
        }
        try? FileManager.default.createDirectory(atPath: root + "/web", withIntermediateDirectories: true)
        shell("git init -q -b main . && printf '.env*\\n' > .gitignore && echo KEY=1 > .env && echo KEY=2 > web/.env.local && echo '{}' > package.json && git add -A && git commit -qm init && git branch import-raw && git branch release/2.0", root)
        AppDelegate.current?.app?.section = .workspace
        let workbench = WorkbenchState.shared
        workbench.showInspector = false
        workbench.addProject(path: root)
        guard let main = workbench.selectedWorktree, let project = workbench.projects.first(where: { $0.id == main.projectId }) else { return check("project", false) }

        func panel(_ view: some View, _ name: String, _ size: CGSize) async {
            let host = NSHostingView(rootView: view.fixedSize().padding(16).frame(width: size.width, height: size.height).background(PelorusTheme.canvas))
            let window = NSWindow(contentRect: CGRect(x: -5200, y: -5200, width: size.width, height: size.height), styleMask: [.borderless], backing: .buffered, defer: false)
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

        let model = NewWorkspaceModel(project: project, parent: main)
        await model.load()
        check("settings found", model.found == [".env", "web/.env.local"], "\(model.found)")
        check("starts at main", model.base == "main", model.base)
        check("command suggested, not switched on", model.setup.script == "npm install" && !model.setup.runs)
        await panel(NewWorkspaceSheet(model: model), "empty", CGSize(width: 500, height: 330))
        if let repository = GitHubRepository(remote: "https://github.com/demo/photos") {
            func item(_ number: Int, _ title: String, _ head: String = "") -> GitHubItem? {
                try? JSONDecoder().decode(GitHubItem.self, from: Data(#"{"id":\#(number),"number":\#(number),"title":"\#(title)","body":"It stops at the first damaged photo.","updatedAt":""\#(head)}"#.utf8))
            }
            let items = [item(14, "Import RAW photos faster", #","head":{"ref":"raw","sha":"a","label":"stranger:raw"}"#), item(12, "Import stops at damaged photos")].compactMap { $0 }
            model.pretend(items, in: repository)
            model.text = "import"
            await panel(NewWorkspaceSheet(model: Self.copy(model, project, main, items, repository, "import")), "choices", CGSize(width: 500, height: 450))
            model.pick(NewWorkspaceModel.Choice(id: "", title: "", icon: "", kind: .item(items[0])))
            check("a stranger's code is recognised", model.foreign)
            await panel(NewWorkspaceSheet(model: Self.copy(model, project, main, items, repository, "", items[0])), "foreign", CGSize(width: 500, height: 330))
        }

        model.text = "Skip duplicates"
        model.setup.runs = true
        model.setup.script = "echo ready > ready.txt"
        await panel(NewWorkspaceSheet(model: Self.copy(model, project, main, [], nil, "Skip duplicates"), more: true), "more", CGSize(width: 500, height: 500))
        let began = Date()
        let made = await model.create()
        check("created", made, String(format: "%.1fs ", Date().timeIntervalSince(began)) + (model.issue ?? ""))
        guard let tree = workbench.selectedWorktree, tree.id != main.id else { return check("selected", false) }
        check("branch", tree.branch == "skip-duplicates", tree.branch ?? "")
        check("settings came along", FileManager.default.contentsEqual(atPath: root + "/web/.env.local", andPath: tree.path + "/web/.env.local"))
        for _ in 0..<40 where !FileManager.default.fileExists(atPath: tree.path + "/ready.txt") { try? await Task.sleep(for: .milliseconds(250)) }
        check("command ran", FileManager.default.fileExists(atPath: tree.path + "/ready.txt"))
        try? await Task.sleep(for: .seconds(1))
        OrchestrationSelfTest.shoot(out, "made")

        workbench.removeWorktree(tree)
        try? await Task.sleep(for: .seconds(2))
        check("unsaved work is not removed", FileManager.default.fileExists(atPath: tree.path) && workbench.lastError == WorkspaceIssue.unsaved.errorDescription, workbench.lastError ?? "")
        workbench.lastError = nil
        shell("git add -A && git commit -qm 'Skip duplicates'", tree.path)
        shell("git merge -q skip-duplicates", root)
        _ = try? manager.open(WorkspaceRequest(name: "Try something", start: .from("main")), project: project, parent: main)
        workbench.reload()
        workbench.selectedWorktreeId = main.id
        TerminalManager.shared.closeAll(worktreeId: tree.id)
        try? await Task.sleep(for: .seconds(1))
        await panel(TidySheet(project: project), "tidy", CGSize(width: 460, height: 420))
        let found = await WorkspaceTidier.find(project)
        check("both are offered", found.count == 2, "\(found.map(\.reason))")
        let count = await WorkspaceTidier.remove(found)
        check("both are gone", count == 2 && workbench.worktrees.filter { $0.projectId == project.id }.count == 1 && !FileManager.default.fileExists(atPath: tree.path), "\(count)")
        await panel(TidySheet(project: project), "clean", CGSize(width: 460, height: 300))
        if let half = try? manager.open(WorkspaceRequest(name: "Half done", start: .from("main")), project: project, parent: main).tree {
            try? "1".write(toFile: half.path + "/half.txt", atomically: true, encoding: .utf8)
            workbench.reload()
            let kept = await WorkspaceTidier.kept(project)
            check("the other one says why it stays", kept.map(\.reason) == [.unsaved], "\(kept.map(\.reason))")
            await panel(TidySheet(project: project, showsKept: true), "kept", CGSize(width: 460, height: 340))
        }
        await panel(CleanupSettings().frame(width: 580), "rules", CGSize(width: 640, height: 330))
        OrchestrationSelfTest.shoot(out, "end")
    }

    /// The sheet loads its model again, so each picture gets its own.
    private static func copy(_ model: NewWorkspaceModel, _ project: ProjectRecord, _ main: WorktreeRecord, _ items: [GitHubItem], _ repository: GitHubRepository?,
                             _ text: String, _ item: GitHubItem? = nil) -> NewWorkspaceModel {
        let copy = NewWorkspaceModel(project: project, parent: main)
        Task {
            try? await Task.sleep(for: .milliseconds(700))
            copy.setup = model.setup
            if let repository { copy.pretend(items, in: repository) }
            copy.text = text
            if let item { copy.pick(NewWorkspaceModel.Choice(id: "", title: "", icon: "", kind: .item(item))) }
        }
        return copy
    }
}
#endif
