import AppKit
import SwiftUI

/// 后台常驻 (可选): 关闭窗口后留在菜单栏, 自动化继续运行
enum BackgroundMode {
    static var enabled: Bool { UserDefaults.standard.bool(forKey: "backgroundMode") }
}

struct MenuBarContent: View {
    @EnvironmentObject var automations: AutomationStore
    @EnvironmentObject var app: AppState
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("打开 Orkyn") { show(nil) }
        Divider()
        if let id = automations.runningTask, let t = automations.tasks.first(where: { $0.id == id }) {
            Text("正在运行：\(t.name)")
        } else {
            Text("\(automations.tasks.filter(\.enabled).count) 个自动化任务待命")
        }
        Button("新对话") { show(.chat) }
        Button("自动化") { show(.automation) }
        Divider()
        Button("退出 Orkyn") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }

    func show(_ section: AppSection?) {
        NSApp.setActivationPolicy(.regular)
        if let section { app.section = section }
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
    }
}
