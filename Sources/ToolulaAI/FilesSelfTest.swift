#if TOOLULA_SELFTEST
import SwiftUI
import ToolulaCore

/// Files, one difference and all changes, on screen, with a real repository in the test home.
@MainActor
enum FilesSelfTest {
    static func run(out: URL) async {
        guard let home = ProcessInfo.processInfo.environment["TOOLULA_TEST_HOME"], !home.isEmpty else { return }
        var log = ""
        func check(_ name: String, _ ok: Bool, _ detail: String = "") { log += "\(ok ? "ok  " : "FAIL") \(name) \(detail)\n" }
        defer { try? log.write(to: out.deletingPathExtension().appendingPathExtension("files.txt"), atomically: true, encoding: .utf8) }
        let root = home + "/PhotoShelf"
        func write(_ path: String, _ text: String) {
            let url = URL(fileURLWithPath: root + "/" + path)
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data(text.utf8).write(to: url)
        }
        func shell(_ script: String) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/zsh")
            process.arguments = ["-c", "export GIT_AUTHOR_NAME=T GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=T GIT_COMMITTER_EMAIL=t@example.com; " + script]
            process.currentDirectoryURL = URL(fileURLWithPath: root)
            try? process.run()
            process.waitUntilExit()
        }
        func picture(_ path: String, _ color: NSColor) {
            let image = NSImage(size: NSSize(width: 160, height: 100), flipped: false) { rect in color.setFill(); rect.fill(); return true }
            if let tiff = image.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: root + "/" + path))
            }
        }
        func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: root + "/" + path) }
        func wait(_ limit: Double = 8, _ ready: () -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(limit)
            while !ready(), Date() < end { try? await Task.sleep(for: .milliseconds(100)) }
            return ready()
        }
        func step(_ name: String) { NotificationCenter.default.post(name: WorktreeExplorer.testStep, object: name) }

        let source = """
        import Foundation

        /* Finds photos.
           Keeps the newest first. */
        struct PhotoIndex {
            let photos: [Photo]
            var limit = 100

            func search(_ query: String) -> [Photo] {
                photos.filter { $0.title.contains(query) }
            }

            var newest: Photo? { photos.first }

            func titles() -> [String] {
                photos.map { $0.title }
            }
        }

        """
        write("Sources/PhotoIndex.swift", source)
        write("Sources/Photo.swift", "struct Photo {\n    let title: String\n}\n")
        write("Notes.md", "# PhotoShelf\n")
        write("Sources/Old.swift", "let old = true\n")
        picture("icon.png", .systemOrange)
        shell("git init -q -b main . && git add -A && git commit -qm init && git switch -qc search && git rm -q Sources/Old.swift && git commit -qm 'Remove old code'")
        write("Sources/PhotoIndex.swift", source.replacingOccurrences(of: "limit = 100", with: "limit = 500")
            .replacingOccurrences(of: "        photos.filter { $0.title.contains(query) }", with: "        let term = query.trimmingCharacters(in: .whitespaces)\n        guard !term.isEmpty else { return photos }\n        return photos.filter { $0.title.localizedCaseInsensitiveContains(term) }")
            .replacingOccurrences(of: "photos.map { $0.title }", with: "photos.map { $0.title }.sorted()"))
        write("Sources/Album.swift", "struct Album {\n    let name: String\n}\n")
        picture("icon.png", .systemTeal)
        AppDelegate.current?.app?.section = .workspace
        let workbench = WorkbenchState.shared
        workbench.addProject(path: root)
        guard let tree = workbench.selectedWorktree else { return check("project", false) }
        workbench.openInspector(.files)
        workbench.openFileTab(path: "Sources/Photo.swift")
        try? await Task.sleep(for: .seconds(2))
        OrchestrationSelfTest.shoot(out, "tree")

        step("rename")
        try? await Task.sleep(for: .seconds(0.7))
        OrchestrationSelfTest.shoot(out, "rename")
        step("commit")
        check("renamed", await wait { exists("Sources/Picture.swift") && !exists("Sources/Photo.swift") })
        func open() -> [String] { workbench.focusedLeaf.tabs.compactMap { if case .file(let path, _) = $0.kind { return path }; return nil } }
        check("the tab follows", await wait { open() == ["Sources/Picture.swift"] }, "\(open())")
        try? await Task.sleep(for: .seconds(0.7))
        OrchestrationSelfTest.shoot(out, "renamed")
        step("undo")
        check("renaming taken back", await wait { exists("Sources/Photo.swift") && open() == ["Sources/Photo.swift"] }, "\(open())")
        try? await Task.sleep(for: .seconds(0.7))
        step("trash")
        check("removed", await wait { !exists("Notes.md") })
        try? await Task.sleep(for: .seconds(0.7))
        step("undo")
        check("back again", await wait { exists("Notes.md") })
        if let tab = workbench.focusedLeaf.activeTabId {
            let editor = EditorRegistry.shared.editor(tab: tab, tree: tree.id, root: URL(fileURLWithPath: root), path: "Sources/Photo.swift")
            check("editor reads the file", await wait { editor.file != nil })
            editor.view.insertText("// draft\n", replacementRange: NSRange(location: 0, length: 0))
            step("rename")
            try? await Task.sleep(for: .seconds(0.4))
            step("commit")
            try? await Task.sleep(for: .seconds(1))
            check("unsaved text blocks renaming", exists("Sources/Photo.swift") && editor.dirty)
            editor.save()
        }
        step("new")
        try? await Task.sleep(for: .seconds(0.5))
        OrchestrationSelfTest.shoot(out, "new")

        workbench.openInspector(.changes)
        workbench.openDiffTab(path: "Sources/PhotoIndex.swift")
        try? await Task.sleep(for: .seconds(2))
        OrchestrationSelfTest.shoot(out, "both")
        workbench.showInspector = false
        workbench.showSidebar = false
        try? await Task.sleep(for: .seconds(1))
        OrchestrationSelfTest.shoot(out, "sides")

        // Tables, notebooks and definitions. Kept outside Git, so that the steps below see the same changes.
        write(".git/info/exclude", "sales.csv\nstudy.ipynb\nflow.mmd\n")
        write("sales.csv", "City,Month,Photos,Note\n" + (1...60).map { "\($0 % 2 == 0 ? "Berlin" : "Lisbon"),2026-\($0 % 12 + 1),\($0 * 137),\"Trip \($0), with \"\"friends\"\"\"" }.joined(separator: "\n"))
        let chart = NSImage(size: NSSize(width: 320, height: 160), flipped: false) { rect in
            NSColor.white.setFill(); rect.fill(); NSColor.systemTeal.setFill()
            for i in 0..<8 { NSRect(x: 20 + i * 36, y: 10, width: 24, height: 30 + (i * 37) % 100).fill() }
            return true
        }
        let png = chart.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:))?.representation(using: .png, properties: [:])?.base64EncodedString() ?? ""
        write("study.ipynb", ##"{"metadata":{"language_info":{"name":"python"}},"cells":[{"cell_type":"markdown","source":["# Photos per city\n","How many photos were taken in **2026**?"]},{"cell_type":"code","execution_count":1,"source":["import pandas as pd\n","sales = pd.read_csv('sales.csv')\n","sales.groupby('City').Photos.sum()"],"outputs":[{"output_type":"execute_result","data":{"text/plain":["City\n","Berlin    127410\n","Lisbon    123300"]}}]},{"cell_type":"code","execution_count":2,"source":"sales.plot()","outputs":[{"output_type":"display_data","data":{"image/png":""## + png + ##""}}]},{"cell_type":"code","execution_count":3,"source":"sales.Price","outputs":[{"output_type":"error","traceback":["AttributeError: 'DataFrame' object has no attribute 'Price'"]}]}]}"##)
        write("flow.mmd", "flowchart LR\n  A[Choose folder] --> B{Photos inside?}\n  B -->|yes| C[Read dates]\n  B -->|no| D[Show hint]\n  C --> E[(Library)]\n  D --> A\n  E --> F([Finished])\n")
        for (path, name) in [("sales.csv", "table"), ("study.ipynb", "notebook"), ("flow.mmd", "diagram")] {
            workbench.openFileTab(path: path)
            try? await Task.sleep(for: .seconds(1.5))
            OrchestrationSelfTest.shoot(out, name)
        }
        workbench.openFileTab(path: "Sources/PhotoIndex.swift")
        if let tab = workbench.focusedLeaf.activeTabId {
            let editor = EditorRegistry.shared.editor(tab: tab, tree: tree.id, root: URL(fileURLWithPath: root), path: "Sources/PhotoIndex.swift")
            _ = await wait { editor.file != nil }
            editor.openDefinition(at: (editor.view.string as NSString).range(of: "Photo]").location)
            check("definition opens", await wait { if case .file("Sources/Photo.swift", 2)? = workbench.focusedLeaf.tabs.first(where: { $0.id == workbench.focusedLeaf.activeTabId })?.kind { return true }; return false })
            try? await Task.sleep(for: .seconds(1))
            OrchestrationSelfTest.shoot(out, "definition")
        }

        // History, a commit alone, a line's author and changes put aside.
        shell("git branch side && git commit -q --allow-empty -m 'Speed up the import' && git switch -q side && git commit -q --allow-empty -m 'Read the rotation of HEIC photos' && git switch -q search && git merge -q --no-ff -m 'Merge side' side && git tag v1.2")
        workbench.gitRevision = UUID()
        workbench.showInspector = true
        workbench.openInspector(.changes)
        workbench.openFileTab(path: "Sources/Photo.swift", line: 2)
        try? await Task.sleep(for: .seconds(2.5))
        OrchestrationSelfTest.shoot(out, "author")
        let commits = (try? GitWorkbench(root: root).history()) ?? []
        check("history", commits.count == 5 && commits.first?.subject == "Merge side", "\(commits.map(\.subject))")
        if let old = commits.first(where: { $0.subject == "Remove old code" }) {
            workbench.openAllChanges(.commit(old.id))
            if let tab = workbench.focusedLeaf.activeTabId {
                let model = workbench.changesModel(tab, root: root)
                check("one commit", await wait { model.comparison?.files.map(\.path) == ["Sources/Old.swift"] }, "\(model.comparison?.files.map(\.path) ?? [])")
            }
            try? await Task.sleep(for: .seconds(1))
            OrchestrationSelfTest.shoot(out, "commit")
        }
        if let manager = CoreBridge.shared.workspaces {
            func now() -> GitSnapshot? { try? GitWorkbench(root: root).snapshot() }
            let before = now()
            do {
                if let before { try manager.applyGit(.shelve("Better search"), treeID: tree.id, expected: before) }
                workbench.gitRevision = UUID()
                workbench.refreshRuntimeMetrics()
                try? await Task.sleep(for: .seconds(2.5))
                OrchestrationSelfTest.shoot(out, "aside")
                check("put aside", now()?.changes.isEmpty == true)
                if let state = now(), let shelf = try GitWorkbench(root: root).shelves().first { try manager.applyGit(.unshelve(shelf), treeID: tree.id, expected: state) }
                check("back again", now()?.changes.map(\.path) == before?.changes.map(\.path))
            } catch { check("putting aside", false, error.localizedDescription) }
        }
        workbench.showInspector = false

        workbench.openAllChanges(.uncommitted)
        guard let tab = workbench.focusedLeaf.activeTabId else { return check("tab", false) }
        let model = workbench.changesModel(tab, root: root)
        check("uncommitted files", await wait { model.comparison?.files.map(\.path) == ["icon.png", "Sources/Album.swift", "Sources/Photo.swift", "Sources/PhotoIndex.swift"] }, "\(model.comparison?.files.map(\.path) ?? [])")
        let places = model.loaded.values.compactMap { try? $0.get() }.flatMap { $0.pairs.map(\.id) + $0.rows.map(\.id) }
        check("no line is shown for another file", Set(places).count == places.count)
        check("all are read", await wait { model.loaded.count >= 3 }, "\(model.loaded.count)")
        if case .success(let drawn)? = model.loaded["Sources/Photo.swift"], let row = drawn.patch.rows.first(where: { $0.kind == .added }) {
            _ = workbench.add(DiffDraft(file: "Sources/Photo.swift", row: row, text: "Remove this comment."), of: drawn.patch, in: tree.id)
        }
        check("note kept", workbench.reviewNotes[tree.id]?.first?.message.contains("Sources/Photo.swift#L1") == true)
        if let first = model.comparison?.files.first(where: { $0.path == "Sources/Album.swift" }) { model.toggleSeen(first) }
        try? await Task.sleep(for: .seconds(1))
        OrchestrationSelfTest.shoot(out, "all")
        write("Sources/Album.swift", "struct Album {\n    let name: String\n    let photos: [Photo]\n}\n")
        check("a new change brings a read file back", await wait(10) { model.seen.isEmpty && !model.closed.contains("Sources/Album.swift") })
        model.scope = .branch
        check("whole branch", await wait(10) { model.comparison?.files.contains { $0.path == "Sources/Old.swift" && $0.kind == .removed } == true }, "\(model.comparison?.name ?? "")")
        check("the branch is read", await wait { model.loaded.count == 5 }, "\(model.loaded.count)")
        OrchestrationSelfTest.shoot(out, "branch")
        UserDefaults.standard.set(false, forKey: "diffSides")
        try? await Task.sleep(for: .seconds(1.5))
        OrchestrationSelfTest.shoot(out, "column")
        UserDefaults.standard.removeObject(forKey: "diffSides")
        check("files stay as they were", exists("Sources/Photo.swift") && exists("icon.png") && !exists("Sources/Old.swift"))
    }
}
#endif
