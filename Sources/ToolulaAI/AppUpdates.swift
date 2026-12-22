import Combine
import Sparkle
import SwiftUI

@MainActor
final class AppUpdates: ObservableObject {
    static let shared = AppUpdates()
    private var controller: SPUStandardUpdaterController?
    @Published private(set) var canCheck = false
    @Published private(set) var checks = false
    @Published private(set) var downloads = false
    @Published private(set) var lastCheck: Date?

    func start() {
        #if !TOOLULA_SELFTEST
        guard controller == nil, Bundle.main.bundleURL.pathExtension == "app",
              Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil,
              ProcessInfo.processInfo.environment["TOOLULA_TEST_HOME"] == nil else { return }
        let driver = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
        controller = driver
        let updater = driver.updater
        updater.publisher(for: \.canCheckForUpdates).assign(to: &$canCheck)
        updater.publisher(for: \.automaticallyChecksForUpdates).assign(to: &$checks)
        updater.publisher(for: \.automaticallyDownloadsUpdates).assign(to: &$downloads)
        updater.publisher(for: \.lastUpdateCheckDate).assign(to: &$lastCheck)
        #endif
    }

    func check() {
        guard canCheck else { return }
        controller?.checkForUpdates(nil)
    }

    func setChecks(_ enabled: Bool) { controller?.updater.automaticallyChecksForUpdates = enabled }
    func setDownloads(_ enabled: Bool) { controller?.updater.automaticallyDownloadsUpdates = enabled }
}

struct UpdateButton: View {
    @ObservedObject private var updates = AppUpdates.shared

    var body: some View {
        Button("检查更新…") { updates.check() }.disabled(!updates.canCheck)
    }
}

struct UpdatePreferences: View {
    @ObservedObject private var updates = AppUpdates.shared
    private let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""

    var body: some View {
        PreferenceGroup("软件更新", "arrow.triangle.2.circlepath") {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: "Orkyn \(version)").font(.body.weight(.medium))
                    if let date = updates.lastCheck {
                        Text("上次检查：\(date.formatted(date: .abbreviated, time: .shortened))")
                            .font(.callout).foregroundStyle(PelorusTheme.subtle)
                    }
                }
                Spacer()
                UpdateButton()
            }
            FineRule()
            PreferenceSwitch("每天自动检查更新", isOn: Binding(get: { updates.checks }, set: updates.setChecks))
            FineRule()
            PreferenceSwitch("自动下载并在退出时安装", detail: "更新来自 GitHub，安装前会验证签名。",
                             isOn: Binding(get: { updates.checks && updates.downloads }, set: updates.setDownloads))
                .disabled(!updates.checks)
        }
    }
}
