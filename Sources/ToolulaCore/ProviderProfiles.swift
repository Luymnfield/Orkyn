import Foundation

/// Named Codex profiles belong to Orkyn. The Codex binary owns all authentication.
public struct BotProfiles: Sendable {
    let directory: URL
    /// The system login's home, used by the `default` profile.
    let defaultHome: URL
    private var selection: URL { directory.appendingPathComponent("active.json") }
    public init(layout: CorePathLayout = .default, defaultHome: URL? = nil) {
        directory = layout.root.appendingPathComponent("BotProfiles")
        let env = ProcessInfo.processInfo.environment
        if let defaultHome { self.defaultHome = defaultHome }
        else if let test = env["TOOLULA_TEST_HOME"], !test.isEmpty {
            self.defaultHome = URL(fileURLWithPath: test).appendingPathComponent(".codex", isDirectory: true)
        } else if let codex = env["CODEX_HOME"], !codex.isEmpty {
            self.defaultHome = URL(fileURLWithPath: codex, isDirectory: true)
        } else {
            self.defaultHome = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex", isDirectory: true)
        }
    }

    func folder(_ name: String) throws -> URL {
        guard name != "default", name.wholeMatch(of: #/[a-z][a-z0-9-]{0,39}/#) != nil else {
            throw BotRuntime.Failure("Use a lowercase profile name (letters, digits, hyphens).")
        }
        let url = directory.appendingPathComponent(name, isDirectory: true)
        guard (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true else {
            throw BotRuntime.Failure("Invalid profile directory.")
        }
        return url
    }

    public func names() -> [String] {
        let all = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return all.filter { name in
            guard let url = try? folder(name) else { return false }
            return FileManager.default.fileExists(atPath: url.appendingPathComponent(".registered").path)
        }.sorted()
    }

    public func active() throws -> String {
        if !FileManager.default.fileExists(atPath: selection.path) { return "default" }
        let name = try JSONDecoder().decode(String.self, from: Data(contentsOf: selection))
        guard name == "default" || names().contains(name) else {
            throw BotRuntime.Failure("Selected Codex profile is missing. Choose another profile.")
        }
        return name
    }

    public func select(_ name: String) throws {
        guard name == "default" || names().contains(name) else { throw BotRuntime.Failure("Unknown Codex profile.") }
        try ensureDirectory(directory)
        try JSONEncoder().encode(name).write(to: selection, options: .atomic)
    }

    private func ensureDirectory(_ path: URL) throws {
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    public func signIn(_ name: String, paths: [String] = CLIAgentDiscovery.defaultSearchPaths()) throws {
        let url = try folder(name)
        guard !names().contains(name) else { throw BotRuntime.Failure("This profile is already registered.") }
        try ensureDirectory(url)
        try runCLI("login", home: url, paths: paths)
        try Data().write(to: url.appendingPathComponent(".registered"), options: .atomic)
    }

    public func signOut(_ name: String, paths: [String] = CLIAgentDiscovery.defaultSearchPaths()) throws {
        guard try active() != name, names().contains(name) else {
            throw BotRuntime.Failure("Select another profile before signing out.")
        }
        let url = try folder(name)
        try runCLI("logout", home: url, paths: paths)
        try FileManager.default.removeItem(at: url.appendingPathComponent(".registered"))
    }

    private func runCLI(_ command: String, home url: URL, paths: [String]) throws {
        guard let cli = CLIAgentDiscovery.findExecutable("codex", in: paths) else {
            throw BotRuntime.Failure("Install Codex CLI first.")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: cli)
        process.arguments = [command]
        process.environment = Self.environment(for: url.path, inheriting: ProcessInfo.processInfo.environment)
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw BotRuntime.Failure("Codex authentication command failed.") }
    }

    func home() throws -> URL? {
        let name = try active()
        return name == "default" ? nil : try folder(name)
    }

    public static func environment(for path: String, inheriting env: [String: String]) -> [String: String] {
        var scoped = env
        scoped["CODEX_HOME"] = path
        scoped["OPENAI_API_KEY"] = nil
        scoped["CODEX_API_KEY"] = nil
        scoped["CODEX_ACCESS_TOKEN"] = nil
        return scoped
    }
}

/// Accept Claude Code's statusLine payload on stdin. Persist only bounded quota readings.
public enum ClaudeStatus {
    public static func record(_ data: Data, at file: URL, now: Date = Date()) throws -> [QuotaReading] {
        struct Status: Decodable {
            struct Window: Decodable {
                let used_percentage: Double?
                let resets_at: Int64?
            }
            struct Limits: Decodable {
                let five_hour: Window?
                let seven_day: Window?
            }
            let rate_limits: Limits?
        }
        guard data.count <= 262144 else { throw BotRuntime.Failure("Status payload too large.") }
        let status = try JSONDecoder().decode(Status.self, from: data)
        let at = Int64(now.timeIntervalSince1970 * 1000)
        var readings = [QuotaReading]()
        for (window, slot, label, minutes) in [(status.rate_limits?.five_hour, "session", "Claude 5h Session", 300),
                                               (status.rate_limits?.seven_day, "weekly", "Claude Weekly", 10080)] {
            guard let used = window?.used_percentage, let end = window?.resets_at, (0...100).contains(used),
                  end > at / 1000, end <= at / 1000 + Int64(minutes * 60 + 300) else { continue }
            readings.append(QuotaReading(key: "local|claude|default|" + slot, label: label,
                                         usedPercent: used, windowMinutes: minutes,
                                         recordedAt: at, resetsAt: end * 1000))
        }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(readings).write(to: file, options: .atomic)
        return readings
    }
}
