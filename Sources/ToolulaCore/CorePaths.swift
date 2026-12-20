import Foundation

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
            home = FileManager.default.homeDirectoryForCurrentUser
        }
        return CorePathLayout(root: home.appendingPathComponent("Toolula", isDirectory: true))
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
