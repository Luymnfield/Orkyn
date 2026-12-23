import Foundation

/// Unit tests must never open the user's real `~/Toolula`. `xcrun xctest` sets no environment variable,
/// so the loaded XCTest framework is what identifies a test process.
public enum TestProcess {
    public static let isXCTest = NSClassFromString("XCTestCase") != nil
        || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        || ProcessInfo.processInfo.processName == "xctest"
    /// One temporary home per test process; nil in the app and the helper.
    public static let home: URL? = isXCTest
        ? FileManager.default.temporaryDirectory.appendingPathComponent("toolula-xctest-\(UUID().uuidString)", isDirectory: true) : nil
}

/// The private test app (`build_app.sh --beta`) runs next to the released one, so it has its own data folder,
/// Keychain items and port. The `toolula` helper lives in the same bundle and reads the same key.
public enum AppEdition {
    public static let isBeta = Bundle.main.object(forInfoDictionaryKey: "OrkynBeta") as? Bool == true
    public static let dataFolder = isBeta ? "Orkyn Beta" : "Toolula"
    public static func keychain(_ service: String) -> String { isBeta ? service + ".beta" : service }
}

/// Pure-Foundation path layout for Orkyn (`~/Toolula` by default, overridable via `TOOLULA_TEST_HOME` or `CorePathLayout`).
public struct CorePathLayout: Sendable, Hashable {
    public let root: URL

    public init(root: URL) {
        self.root = root.standardizedFileURL
    }

    public static var `default`: CorePathLayout {
        let env = ProcessInfo.processInfo.environment
        let home: URL
        if let testHome = env["TOOLULA_TEST_HOME"], !testHome.isEmpty {
            home = URL(fileURLWithPath: testHome, isDirectory: true)
        } else {
            home = TestProcess.home ?? FileManager.default.homeDirectoryForCurrentUser
        }
        return CorePathLayout(root: home.appendingPathComponent(AppEdition.dataFolder, isDirectory: true))
    }

    public var data: URL { root.appendingPathComponent("Data", isDirectory: true) }
    public var chats: URL { root.appendingPathComponent("Chats", isDirectory: true) }
    public var worktrees: URL { root.appendingPathComponent("Worktrees", isDirectory: true) }
    public var logs: URL { root.appendingPathComponent("Logs", isDirectory: true) }
    public var cache: URL { root.appendingPathComponent("Cache", isDirectory: true) }
    public var database: URL { data.appendingPathComponent("toolula-core.sqlite") }

    /// Ensures core directories exist on disk before reading or writing.
    public func ensureDirectories() throws {
        let fm = FileManager.default
        for dir in [root, data, chats, worktrees, logs, cache] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }
}
