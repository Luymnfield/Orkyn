import AppKit
import SwiftUI
import XCTest
@testable import ToolulaCore
@testable import ToolulaAI

final class WorkbenchDesignTests: XCTestCase {
    func testRecentSessionsCombineProjectsAndLocalHistoryBeforeLimiting() {
        let tree = WorktreeRecord(projectId: "a", name: "Orkyn", path: "/tmp/Orkyn")
        let saved = (1...8).map { index in
            RecentSession(AgentHistoryItem(id: UUID(), provider: .codex, title: "Task \(index)",
                                           updatedAt: Date(timeIntervalSince1970: Double(index))), tree: tree)
        }
        let external = ExternalAgentSession(id: saved[5].id, title: "Imported", updatedAt: Date(timeIntervalSince1970: 9),
                                            file: URL(fileURLWithPath: "/tmp/sample"), imported: true, directory: "/tmp/Photos")
        let local = [RecentSession(external, tree: nil)]
        let recent = RecentSession.latest(local: local, saved: saved, active: [saved[7].id])
        XCTAssertEqual(recent.map(\.title), ["Imported", "Task 7", "Task 5", "Task 4", "Task 3"])
        XCTAssertTrue(recent[0].matches("photos"))
        XCTAssertTrue(recent[1].matches("orkyn"))
        let all = RecentSession.merged(local: local, saved: saved)
        XCTAssertEqual(all.count, 8)
        XCTAssertEqual(all.last?.title, "Task 1")
    }

    /// Opt-in, with a scratch home and an example conversation. No model is invoked.
    @MainActor func testDesignPreviews() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let output = env["ORKYN_DESIGN_PREVIEWS"], let home = env["TOOLULA_TEST_HOME"],
              !home.isEmpty, env["ORKYN_TEST_MARKET"] == "offline" else { return }
        _ = NSApplication.shared
        let wb = WorkbenchState.shared
        let app = AppState()
        let chat = ChatStore()
        let db = try XCTUnwrap(CoreBridge.shared.database)
        let store = Store()
        let automation = AutomationStore()
        for name in ["PhotoShelf", "Orkyn"] {
            let url = URL(fileURLWithPath: home).appendingPathComponent(name)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            wb.addProject(path: url.path, kind: .folder)
        }
        for wt in wb.worktrees {
            let titles = wt.name == "Orkyn" ? ["优化对话输入框", "侧栏的键盘导航"] : ["优化缩略图缓存", "批量导出照片"]
            for (index, title) in titles.enumerated() {
                var demo = AgentSession(worktreeId: wt.id, provider: index == 0 ? .claude : .codex)
                demo.entries = [AgentEntry(.user, title)]
                try db.saveAgentSession(demo)
            }
        }
        let tree = try XCTUnwrap(wb.selectedWorktree)
        var session = AgentSession(worktreeId: tree.id, provider: .codex)
        session.remoteID = UUID()
        session.entries = [
            AgentEntry(.user, "帮我检查一下照片库的搜索体验，看看哪些地方可以简化。"),
            AgentEntry(.assistant, "我会先看搜索入口和筛选条件，再检查键盘操作。"),
            AgentEntry(.tool, "SearchView.swift", detail: "SearchView.swift", succeeded: true),
            AgentEntry(.assistant, """
            **建议先合并两个搜索入口。** 现在按快捷键和点击搜索图标，会打开不同的面板。

            ### 搜索与筛选
            - 让 `⌘ F` 和工具栏按钮都聚焦到同一个搜索框。
            - 在输入框下方显示已选的相机和日期，点一下就能移除。
            - 没有匹配照片时，保留关键词，提供清除筛选的操作。

            这样即使切换相册，也能看清当前有哪些筛选条件。
            """)
        ]
        try db.saveAgentSession(session)
        app.section = .workspace
        wb.showInspector = false
        wb.showSidebar = true
        wb.openAgent(.codex, id: session.id)
        let size = env["ORKYN_PREVIEW_COMPACT"] == "1" ? CGSize(width: 1080, height: 660) : CGSize(width: 1280, height: 800)
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let dark = env["ORKYN_PREVIEW_DARK"] == "1"
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let host = NSHostingView(rootView: RootView().environmentObject(app).environmentObject(store)
            .environmentObject(chat).environmentObject(automation).environment(\.colorScheme, dark ? .dark : .light))
        window.contentView = host
        window.setContentSize(size)
        window.setFrameOrigin(NSPoint(x: -5200, y: -5200))
        window.orderBack(nil)
        try await Task.sleep(for: .seconds(3))
        let panels = ["code", "chat", "tools", "accounts", "cloud", "providers"]
            + ["general", "appearance", "shortcuts", "privacy", "acceleration", "mcp", "relay", "diagnostics"]
        for name in panels {
            switch name {
            case "chat": app.section = .chat
            case "tools": app.section = .home
            case "accounts": app.settingsPage = .codex
            case "cloud": app.settingsPage = .cloud
            case "providers":
                app.settingsPage = nil
                for preset in Provider.presets.prefix(4) { _ = ModelManager.shared.addProvider(preset) }
                try await Task.sleep(for: .milliseconds(200))
                app.settingsPage = .cloud
            default: app.settingsPage = SettingsPage(rawValue: name)
            }
            wb.unclaimedLocal = []
            try await Task.sleep(for: .milliseconds(500))
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(host.bounds.width, size.width, accuracy: 1)
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            let suffix = dark ? "-dark" : ""
            try data.write(to: URL(fileURLWithPath: output).appendingPathComponent("orkyn-\(name)\(suffix).png"))
        }
    }
}

extension WorkbenchDesignTests {
    func testAccentSurvivesRelaunchAndFallsBackForUnknownValue() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("unknown", forKey: "orkynAccent")
        let themes = PluginThemes(defaults: defaults)
        XCTAssertEqual(themes.accent, .lagoon)
        for color in OrkynAccent.allCases {
            themes.accent = color
            XCTAssertEqual(PluginThemes(defaults: defaults).accent, color)
        }
    }

    @MainActor func testShortcutKeyCapsKeepNamedKeysAndRangesIntact() {
        XCTAssertEqual(KeyCaps(value: "⌥⇧Space").parts, ["⌥", "⇧", "Space"])
        XCTAssertEqual(KeyCaps(value: "⌘1 … ⌘9").parts, ["⌘1 … ⌘9"])
        XCTAssertEqual(KeyCaps(value: "Esc").parts, ["Esc"])
    }


    func testOneAccountDestinationWithProviderDeepLinks() {
        XCTAssertEqual(SettingsPage.results(for: "").filter(\.isProvider), [.codex])
        for page in [SettingsPage.claude, .codex, .gemini] {
            XCTAssertEqual(SettingsPage.results(for: page.title).filter(\.isProvider), [page])
        }
        XCTAssertTrue(SettingsPage.results(for: "API Key").contains(.cloud))
    }
}
