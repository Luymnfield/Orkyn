import AppKit
import SwiftUI
import XCTest
import ToolulaCore
@testable import ToolulaAI

final class WorkbenchExperienceTests: XCTestCase {
    func testPaletteRankingAndStableCutoff() {
        let commands = (0..<10000).map { index in
            PaletteCommand(id: String(index), kind: .action, icon: "book",
                           title: index.isMultiple(of: 5) ? "Project \(index)" : "My project \(index)") {}
        }
        XCTAssertEqual(PaletteSearch.filter(commands, "  PrOject ").map(\.id), (0..<60).map { String(5 * $0) })
        XCTAssertEqual(PaletteSearch.filter(commands, "", limit: 3).map(\.id), ["0","1","2"])
        XCTAssertTrue(PaletteSearch.filter(commands, "", limit: 0).isEmpty)
        let keys = WorkspaceCommand.allCases.map(\.shortcut)
        XCTAssertEqual(Set(keys).count, keys.count)
    }

    @MainActor func testGuideInBothAppearances() throws {
        _ = NSApplication.shared
        for mode in [ColorScheme.light, .dark] {
            let view = StartGuide().environmentObject(AppState()).environment(\.colorScheme, mode)
            let renderer = ImageRenderer(content: view)
            let image = try XCTUnwrap(renderer.nsImage)
            XCTAssertEqual(image.size.width, 525, accuracy: 1)
            XCTAssertLessThan(image.size.height, 620)
            if let dir = ProcessInfo.processInfo.environment["ORKYN_PREVIEW_DIR"] {
                let bitmap = NSBitmapImageRep(data: try XCTUnwrap(image.tiffRepresentation))
                let png = try XCTUnwrap(bitmap?.representation(using: .png, properties: [:]))
                try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("guide-\(mode).png"))
            }
        }
    }
}

extension WorkbenchExperienceTests {
    /// Opt in with an isolated home. No network or real accounts are needed.
    @MainActor func testWindowPreviews() async throws {
        guard let dir = ProcessInfo.processInfo.environment["ORKYN_PREVIEW_DIR"],
              let home = ProcessInfo.processInfo.environment["TOOLULA_TEST_HOME"], !home.isEmpty,
              ProcessInfo.processInfo.environment["ORKYN_TEST_MARKET"] != nil else { return }
        _ = NSApplication.shared
        for dark in [false, true] {
            for panel in ["resources", "market", "accounts", "remote", "pair", "models"] {
                let market = panel == "market"
                let initial = try? JSONDecoder().decode(ResourceRevision.self, from: Data(contentsOf: URL(fileURLWithPath: dir).appendingPathComponent("example.json")))
                let size = panel == "models" ? CGSize(width: 440, height: 403) : panel == "resources" ? CGSize(width: 940, height: 640) : panel == "accounts" ? CGSize(width: 1040, height: 660) : market ? CGSize(width: dark ? 900 : 720, height: dark ? 630 : 480)
                                  : CGSize(width: dark ? 660 : 570, height: dark ? 610 : 535)
                let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless],
                                      backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                defer { window.close() }
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                let content = panel == "models" ? AnyView(ModelPickerPanel(selection: CLIChatModel.id(.claude, "claude-opus-5-5"), reasoning: .constant("medium"), effort: .constant("high"), only: dark ? .claude : nil, pick: { _ in }, manage: {})) : panel == "resources" ? AnyView(GitHubResourceCenter(initial: initial)) : panel == "accounts" ? AnyView(SettingsScreen(page: .codex).environmentObject(AppState())) : market ? AnyView(PluginMarketView()) : AnyView(RemoteView(initialPage: panel == "pair" ? 1 : 0).environmentObject(AppState()))
                let host = NSHostingView(rootView: content.environment(\.colorScheme, dark ? .dark : .light))
                window.contentView = host
                window.setContentSize(size)
                window.setFrameOrigin(NSPoint(x: -5200, y: -5200))
                window.orderBack(nil)
                try await Task.sleep(for: .milliseconds(market ? 2300 : 350))
                host.layoutSubtreeIfNeeded()
                XCTAssertEqual(host.bounds.width, size.width, accuracy: 1)
                XCTAssertEqual(host.bounds.height, size.height, accuracy: 1)
                XCTAssertLessThanOrEqual(host.fittingSize.width, size.width + 1, panel)
                let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: rep)
                let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                let name = panel + (dark ? "-dark.png" : "-light.png")
                try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
            }
        }
    }

    func testCLIChatModelIDs() {
        let id = CLIChatModel.id(.codex, "gpt-5.5")
        XCTAssertEqual(id, "cli:codex/gpt-5.5")
        XCTAssertEqual(CLIChatModel.parse(id)?.provider, .codex)
        XCTAssertEqual(CLIChatModel.parse(id)?.model, "gpt-5.5")
        XCTAssertEqual(CLIChatModel.parse("cli:claude/")?.model, "")
        XCTAssertNil(CLIChatModel.parse("cloud:abc/claude-opus-5-5"))
        XCTAssertNil(CLIChatModel.parse("cli:unknown/x"))
    }

    @MainActor func testCLIModelOpensCodeSession() throws {
        guard let home = ProcessInfo.processInfo.environment["TOOLULA_TEST_HOME"], !home.isEmpty,
              NativeAgent.claude.executable != nil, let db = CoreBridge.shared.database else { return }
        let folder = URL(fileURLWithPath: home).appendingPathComponent("cli-chat-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let wb = WorkbenchState.shared
        wb.reload()
        XCTAssertNil(CLIChatModel.handOff(CLIChatModel.id(.claude, "claude-haiku-5-5"), prompt: "hello", directory: folder.path, start: false))
        let tree = try XCTUnwrap(wb.worktrees.first { $0.path == folder.resolvingSymlinksInPath().path || $0.path == folder.path })
        XCTAssertEqual(wb.selectedWorktreeId, tree.id)
        let sessions = try db.agentHistory(worktreeId: tree.id)
        XCTAssertEqual(sessions.count, 1)
        let session = try XCTUnwrap(db.agentSession(id: sessions[0].id, worktreeId: tree.id))
        XCTAssertEqual(session.provider, .claude)
        XCTAssertEqual(session.model, "claude-haiku-5-5")
        XCTAssertEqual(try AgentWorkspace.shared.controller(id: session.id, worktree: tree)?.draft, "hello")
        XCTAssertTrue(wb.hasAgentTab(session.id))
    }
}

extension WorkbenchExperienceTests {
    func testAgentTransportMarkersAreNotProse() {
        let call = "[external_agent_tool_call: Bash]\ncommand: ls\n[/external_agent_tool_call]"
        XCTAssertEqual(AgentTranscript.toolBlock(call)?.name, "Bash")
        XCTAssertEqual(AgentTranscript.toolBlock(call)?.detail, "command: ls")
        XCTAssertEqual(AgentTranscript.toolBlock("[external_agent_tool_result]\nREADME.md\n[/external_agent_tool_result]")?.detail, "README.md")
        XCTAssertNil(AgentTranscript.toolBlock(call + "\nMore text"))
        XCTAssertNil(AgentTranscript.toolBlock("[external_agent_tool_call: Bash]"))
        let marker = "<EXTERNAL SESSION IMPORTED>"
        XCTAssertEqual(AgentTranscript.displayText(marker), "")
        XCTAssertEqual(AgentTranscript.displayText("Result\n[/external_agent_tool_result]"), "Result")
        let code = "```text\n" + marker + "\n```"
        XCTAssertEqual(AgentTranscript.displayText(code), code)
        XCTAssertEqual(AgentTranscript.displayText("Write " + marker), "Write " + marker)
    }
}
