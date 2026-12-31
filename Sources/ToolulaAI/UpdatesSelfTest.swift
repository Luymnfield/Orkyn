#if TOOLULA_SELFTEST
import SwiftUI
import ToolulaCore

/// The agent list in all its states, with invented versions. Nothing is installed.
@MainActor
enum UpdatesSelfTest {
    static func run(out: URL, app: AppState) async {
        func version(_ package: String, _ current: String, _ latest: String?) -> AgentVersion { AgentVersion(install: .npm(package: package, prefix: "/opt/example"), current: current, latest: latest) }
        let updates = AgentUpdates.shared
        let paths: [NativeAgent: String] = [.claude: "/opt/example/bin/claude", .codex: "/Applications/Codex.app/codex", .kimi: "/opt/example/bin/kimi", .deepseek: "/opt/example/bin/dsh", .antigravity: "/opt/example/bin/agy"]
        let base: [NativeAgent: AgentVersion] = [.claude: version("a", "2.1.355", "2.1.358"), .kimi: version("k", "2.10.0", "2.11.0"), .deepseek: version("d", "0.3.0", nil),
                                                 .codex: AgentVersion(install: .app("Codex"), current: "0.180.0", latest: nil), .antigravity: AgentVersion(install: .own(["update"]), current: "1.4.2", latest: nil)]
        func shoot(_ name: String) async { try? await Task.sleep(for: .seconds(1.2)); OrchestrationSelfTest.shoot(out, name) }
        updates.show(paths, base, [:])
        try? await Task.sleep(for: .seconds(0.5))
        await shoot("notice")
        func card(_ name: String) async { await ConversationSelfTest.picture(AgentUpdateCard {}.environmentObject(app).background(PelorusTheme.canvas), CGSize(width: 340, height: 330), out, name) }
        await card("card")
        updates.show(paths, base, [.claude: .waiting, .kimi: .failed(String(localized: "连不上下载服务器。请检查网络后再试。"))])
        await card("cardbusy")
        await shoot("noticefailed")
        updates.show(paths, base, [:])
        app.openSettings(.agents)
        await shoot("open")
        updates.show(paths, base, [.claude: .waiting, .kimi: .updating, .deepseek: .failed(String(localized: "连不上下载服务器。请检查网络后再试。"))])
        await shoot("busy")
        updates.show([:], [:], [.gemini: .installing])
        await shoot("none")
        app.openSettings(.usage)
        await shoot("usagepage")
        app.openSettings(.shortcuts)
        await shoot("sendkey")
    }
}
#endif
