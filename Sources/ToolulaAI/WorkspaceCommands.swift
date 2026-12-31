import SwiftUI

/// The Go menu, keyboard reference and palette share the same actions.
enum WorkspaceCommand: String, CaseIterable, Identifiable {
    case remote, market, resources, guide, approvals, reopenChat
    var id: String { rawValue }
    var title: String {
        switch self {
        case .remote: return String(localized: "远程与设备")
        case .market: return String(localized: "插件市场")
        case .resources: return String(localized: "GitHub 资源中心")
        case .guide: return String(localized: "快速开始")
        case .reopenChat: return String(localized: "重新打开关闭的对话")
        case .approvals: return String(localized: "待处理")
        }
    }
    var icon: String {
        switch self {
        case .remote: return "network"
        case .market: return "puzzlepiece.extension"
        case .resources: return "shippingbox"
        case .guide: return "book"
        case .reopenChat: return "arrow.uturn.backward"
        case .approvals: return "tray.full"
        }
    }
    var keys: MenuAction { MenuAction(rawValue: rawValue)! }
    @MainActor var shortcut: String { ShortcutStore.shared.keys(keys) }
    var keywords: String {
        switch self {
        case .remote: return "ssh mobile simulator remote android ios 远程 手机 配对 模拟器"
        case .market: return "theme marketplace extensions plugins 主题 配色 插件"
        case .resources: return "github resources download license remotion 资源 下载 许可"
        case .guide: return "guide onboarding setup shortcuts 向导 快捷键"
        case .reopenChat: return "reopen closed tab chat 恢复 撤销 误关"
        case .approvals: return "needs you approval credit 审批 余额"
        }
    }

    @MainActor func perform(_ app: AppState) {
        switch self {
        case .remote, .market, .resources: WindowOpener.open?(id: id)
        case .guide:
            WindowOpener.showMain()
            app.showGuide = true
        case .reopenChat:
            WindowOpener.showMain()
            if WorkbenchState.shared.reopenChat() { app.section = .workspace }
            else { ToastCenter.shared.show("这个工作区没有可恢复的对话") }
        case .approvals:
            WindowOpener.showMain()
            app.showRequests = true
        }
    }
}

struct StartGuide: View {
    @EnvironmentObject var app: AppState
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 16) {
                PelorusMark(size: 54)
                VStack(alignment: .leading, spacing: 4) {
                    Text("欢迎使用 Orkyn").font(TypeScale.display)
                    Text("用 ⌘K 搜索命令、项目和对话。").foregroundStyle(PelorusTheme.subtle)
                }
                Spacer()
                AppearanceButton().labelStyle(.iconOnly)
            }
            Divider()
            choice("添加项目", "从本机文件夹或 Git 仓库开始。", "folder.badge.plus") {
                if WorkbenchState.shared.pickAndAddProject() {
                    WorkbenchState.shared.showTaskBoard = false
                    WorkbenchState.shared.showFleetBoard = false
                    WorkbenchState.shared.showBotsBoard = false
                    app.section = .workspace
                }
            }
            choice("设置向导", "选择本地模型、对话引擎和创作工具。", "slider.horizontal.3") {
                SetupWizardState.shared.show = true
            }
            choice("插件市场", "为浅色、深色界面和终端分别选择配色。", "paintpalette") {
                WorkspaceCommand.market.perform(app)
            }
            Divider()
            HStack {
                Text("从“前往”菜单可随时重新打开。").font(.caption).foregroundStyle(PelorusTheme.subtle)
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.defaultAction).buttonStyle(.pelorusPrimary)
            }
        }
        .foregroundStyle(PelorusTheme.ink)
        .padding(26).frame(width: 525)
        .background(PelorusTheme.canvas)
        .onExitCommand { dismiss() }
    }

    private func choice(_ title: LocalizedStringKey, _ detail: LocalizedStringKey, _ icon: String,
                        action: @escaping @MainActor () -> Void) -> some View {
        Button {
            dismiss()
            DispatchQueue.main.async { action() }
        } label: {
            HStack(spacing: 15) {
                Image(systemName: icon).font(.title2).foregroundStyle(PelorusTheme.accent).frame(width: 28)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(TypeScale.section)
                    Text(detail).foregroundStyle(PelorusTheme.subtle).fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Image(systemName: "chevron.right").foregroundStyle(PelorusTheme.subtle)
            }.padding(14).pelorusCard()
        }.buttonStyle(.plain)
    }
}
