#if TOOLULA_SELFTEST
import SwiftUI
import ToolulaCore

/// The simulator page in all its states, with stand-ins for the tools of Xcode and Android.
@MainActor
enum SimulatorSelfTest {
    static func run(out: URL) async {
        guard let (_, tree) = ConversationSelfTest.open(), let home = ProcessInfo.processInfo.environment["TOOLULA_TEST_HOME"], let app = AppDelegate.current?.app else { return }
        let workbench = WorkbenchState.shared, id = "FECA1746-0123-4AB1-8988-B17CE47CE764"
        func tool(_ name: String, _ body: String) -> String {
            let file = home + "/" + name
            try? ("#!/bin/sh\n" + body + "\n").write(toFile: file, atomically: true, encoding: .utf8)
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file)
            return file
        }
        let art = VStack(spacing: 18) {
            Text(verbatim: "PhotoShelf").font(.system(size: 34, weight: .bold)).frame(maxWidth: .infinity, alignment: .leading)
            ForEach(0..<4) { row in
                HStack(spacing: 18) { ForEach(0..<2) { RoundedRectangle(cornerRadius: 18).fill(Color(hue: 0.52 + Double(row * 2 + $0) * 0.03, saturation: 0.35, brightness: 0.85)) } }
            }
        }.padding(28).padding(.top, 50).frame(width: 402, height: 874).background(.white).environment(\.colorScheme, .light)
        let render = ImageRenderer(content: art)
        if let image = render.cgImage { try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: home + "/screen.png")) }
        func json(_ on: Bool) -> String {
            let names = ["iPhone 18 Pro", "iPhone 18", "iPhone Air", "iPad Pro 13", "iPhone 17e", "iPad mini", "iPhone Duo"]
            let list = names.enumerated().map { index, name in
                "{\"udid\":\"\(index == 0 ? id : UUID().uuidString)\",\"name\":\"\(name)\",\"state\":\"\(index == 0 && on ? "Booted" : "Shutdown")\"\(index == 0 ? ",\"lastUsedAt\":\"2026-12-01T10:00:00Z\"" : "")}"
            }
            return "{\"devices\":{\"com.apple.CoreSimulator.SimRuntime.iOS-27-2\":[" + list.joined(separator: ",") + "]}}"
        }
        try? json(false).write(toFile: home + "/off.json", atomically: true, encoding: .utf8)
        try? json(true).write(toFile: home + "/on.json", atomically: true, encoding: .utf8)
        var tools = SimulatorTools()
        func shoot(_ name: String, _ model: Simulators, height: CGFloat = 680) async {
            await ConversationSelfTest.picture(RemoteView(initialPage: 2, simulators: model).environmentObject(app), CGSize(width: 640, height: height), out, name)
        }
        await shoot("no-xcode", Simulators(tools: tools))
        tools.xcode = home + "/Xcode.app/Developer"
        tools.xcrun = tool("empty", "echo '{\"devices\":{}}'")
        tools.xcodebuild = tool("xcodebuild", "echo 'Finding content...'; printf 'Downloading iOS 27.2 Simulator: 41.5%% (3.4 GB of 8.2 GB)\\r'; sleep 3; echo 'The disk is full.'; exit 70")
        let empty = Simulators(tools: tools)
        await shoot("no-ios", empty)
        empty.downloadIOS()
        await shoot("download", empty)
        try? await Task.sleep(for: .seconds(3))
        await shoot("download-failed", empty)
        tools.open = tool("open", "echo \"$*\" >> '\(home)/opened'")
        tools.xcrun = tool("xcrun", "case \"$2\" in list) if [ -e '\(home)/on' ]; then cat '\(home)/on.json'; else cat '\(home)/off.json'; fi;; boot) sleep 2; touch '\(home)/on';; io) cat '\(home)/screen.png';; install) echo 'The app was built for a real iPhone.' >&2; exit 1;; esac")
        tools.adb = tool("adb", "[ \"$1\" = devices ] && echo List")
        tools.emulator = tool("emulator", "echo Pixel_9")
        let model = Simulators(tools: tools)
        await shoot("off", model)
        if let first = model.devices.first {
            let start = Task { await model.start(first) }
            try? await Task.sleep(for: .milliseconds(300))
            await shoot("starting", model)
            await start.value
            await shoot("on", model, height: 780)
            await model.install(URL(fileURLWithPath: home + "/Demo.app"), on: first)
            await shoot("problem", model, height: 780)
            if let data = await model.picture(first) {
                print("shown to AI:", workbench.showAgent(data, name: "iPhone.png"))
                try? await Task.sleep(for: .seconds(1))
                if case .agent(let session)? = workbench.focusedLeaf.tabs.first(where: { $0.id == workbench.focusedLeaf.activeTabId })?.kind {
                    print("pictures:", (try? AgentWorkspace.shared.controller(id: session, worktree: tree))??.pictures.count ?? -1)
                }
                OrchestrationSelfTest.shoot(out, "agent")
            }
        }
        print("opened:", (try? String(contentsOfFile: home + "/opened", encoding: .utf8)) ?? "-")
    }
}
#endif
