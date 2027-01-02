#if TOOLULA_SELFTEST
import SwiftUI
import ToolulaCore

/// How long the main thread is busy after common actions, with long conversations in a test home.
@MainActor
enum SpeedSelfTest {
    private static var busy = 0.0, woke = CFAbsoluteTimeGetCurrent()

    private static func measure(_ name: String, _ times: Int, pause: Int = 250, _ act: (Int) -> Void) async -> String {
        var all: [Double] = []
        for i in 0..<times {
            busy = 0
            let start = CFAbsoluteTimeGetCurrent()
            woke = start
            act(i)
            try? await Task.sleep(for: .milliseconds(pause))
            all.append(busy * 1000)
        }
        all.sort()
        return "\(name): median \(Int(all[all.count / 2])) ms, worst \(Int(all.last!)) ms\n"
    }

    static func run(out: URL) async {
        guard let (db, tree) = ConversationSelfTest.open() else { return }
        let bench = WorkbenchState.shared
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity([.afterWaiting, .beforeWaiting]).rawValue, true, 10_000_000) { _, what in
            MainActor.assumeIsolated {
                let now = CFAbsoluteTimeGetCurrent()
                if what == .afterWaiting { woke = now } else { busy += now - woke; woke = now }
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        let text = "The import now **skips damaged files** and lists them in `report.md`.\n\n1. Read the header first.\n2. Then decode.\n\n- **Checked:** 照片按日期归类，方便按时间回看。这一段要足够长，才会像真实的回答一样换行显示。\n- Still open: HEIC\n\n```swift\nlet photo = try Photo(url)\nprint(photo.size)\n```"
        var ids: [UUID] = []
        for n in 0..<3 {
            var session = AgentSession(worktreeId: tree.id, provider: .claude)
            session.remoteID = session.id
            for i in 0..<(Int(ProcessInfo.processInfo.environment["SPEED_TURNS"] ?? "") ?? 100) {
                session.entries += [AgentEntry(.user, "Question \(n).\(i): what about the next step?"), AgentEntry(.tool, "Bash", detail: "swift test --filter Import\(i)", succeeded: true),
                                    AgentEntry(.tool, "Read", detail: "Sources/Import\(i).swift", succeeded: true), AgentEntry(.assistant, "\(n).\(i) " + text)]
            }
            try? db.saveAgentSession(session)
            ids.append(session.id)
        }
        var log = await measure("open a long conversation", 3, pause: 1500) { bench.openAgent(.claude, id: ids[$0]) }
        log += await measure("switch tab", 9, pause: 500) { bench.openAgent(.claude, id: ids[$0 % 3]) }
        if let model = try? AgentWorkspace.shared.controller(id: ids[2], worktree: tree) {
            bench.openAgent(.claude, id: ids[2])
            try? await Task.sleep(for: .seconds(1))
            log += await measure("type a character", 30, pause: 60) { _ in model.draft += "a" }
            model.draft = ""
        }
        log += await measure("redraw the workbench", 10) { _ in bench.objectWillChange.send() }
        log += await measure("switch Chat / Code / Tools", 9, pause: 500) { AppDelegate.current?.app?.section = [.chat, .workspace, .home][$0 % 3] }
        CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes)
        try? log.write(to: out.deletingPathExtension().appendingPathExtension("speed.txt"), atomically: true, encoding: .utf8)
    }
}
#endif
