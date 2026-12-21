import Foundation

/// Named Gemini CLI logins. Each runs with its own `GEMINI_CLI_HOME`; the Gemini CLI owns authentication.
/// `default` is the system login.
public struct GeminiProfiles: Sendable {
    let directory: URL
    private var selection: URL { directory.appendingPathComponent("active.json") }
    private var exhaustedURL: URL { directory.appendingPathComponent("exhausted.json") }

    public init(layout: CorePathLayout = .default) {
        directory = layout.root.appendingPathComponent("GeminiProfiles", isDirectory: true)
    }

    func folder(_ name: String) throws -> URL {
        guard name != "default", name.wholeMatch(of: #/[a-z][a-z0-9-]{0,39}/#) != nil else {
            throw BotRuntime.Failure(String(localized: "用小写字母开头，可包含数字和短横线。"))
        }
        let url = directory.appendingPathComponent(name, isDirectory: true)
        guard (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true else {
            throw BotRuntime.Failure("Invalid profile directory.")
        }
        return url
    }

    public func names() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).filter { name in
            guard let url = try? folder(name) else { return false }
            return FileManager.default.fileExists(atPath: url.appendingPathComponent(".registered").path)
        }.sorted()
    }

    public func active() -> String {
        guard let data = try? Data(contentsOf: selection), let name = try? JSONDecoder().decode(String.self, from: data),
              name == "default" || names().contains(name) else { return "default" }
        return name
    }

    public func select(_ name: String) throws {
        guard name == "default" || names().contains(name) else { throw BotRuntime.Failure("Unknown Gemini profile.") }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(name).write(to: selection, options: .atomic)
    }

    /// Creates the home. Sign in afterwards with `signInScript`.
    public func register(_ name: String) throws {
        let url = try folder(name)
        guard !names().contains(name) else { throw BotRuntime.Failure(String(localized: "这个名称已存在。")) }
        try FileManager.default.createDirectory(at: url.appendingPathComponent(".gemini"), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try Data().write(to: url.appendingPathComponent(".registered"), options: .atomic)
    }

    /// Unregisters and deletes the profile's home, including its Gemini credentials and history.
    public func remove(_ name: String) throws {
        guard active() != name else { throw BotRuntime.Failure(String(localized: "请先选择其他账号。")) }
        try FileManager.default.removeItem(at: try folder(name))
    }

    /// `nil` for the system login.
    public func home(for name: String) throws -> URL? { name == "default" ? nil : try folder(name) }

    public static func environment(for home: String, inheriting env: [String: String]) -> [String: String] {
        var scoped = env
        scoped["GEMINI_CLI_HOME"] = home
        // A key in the parent environment would override the profile's own login.
        for key in ["GEMINI_API_KEY", "GOOGLE_API_KEY", "GOOGLE_APPLICATION_CREDENTIALS", "GOOGLE_GENAI_USE_VERTEXAI"] {
            scoped.removeValue(forKey: key)
        }
        return scoped
    }

    /// A one-off Terminal script that starts the Gemini CLI in the profile's home for interactive sign-in.
    public func signInScript(_ name: String, executable: String) throws -> URL {
        let home = try folder(name)
        let script = directory.appendingPathComponent("sign-in-\(name).command")
        func quoted(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let body = "#!/bin/sh\nexport GEMINI_CLI_HOME=\(quoted(home.path))\nunset GEMINI_API_KEY GOOGLE_API_KEY\nexec \(quoted(executable))\n"
        try body.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        return script
    }

    // MARK: - Switching

    private func exhausted() -> [String: Double] {
        (try? Data(contentsOf: exhaustedURL)).flatMap { try? JSONDecoder().decode([String: Double].self, from: $0) } ?? [:]
    }

    /// Gemini does not report reset times. Retry an identity after an hour.
    public func markExhausted(_ name: String, until: Date = Date().addingTimeInterval(3600)) throws {
        var all = exhausted().filter { $0.value > Date().timeIntervalSince1970 }
        all[name] = until.timeIntervalSince1970
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(all).write(to: exhaustedURL, options: .atomic)
    }

    func usable(_ name: String, now: Date) -> Bool { (exhausted()[name] ?? 0) <= now.timeIntervalSince1970 }

    public func next(excluding tried: Set<String>, now: Date = Date()) -> String? {
        var order = [active()]
        for name in ["default"] + names() where !order.contains(name) { order.append(name) }
        return order.first { !tried.contains($0) && usable($0, now: now) }
    }

    /// The selected login, or the next one when it ran out recently.
    public func choose(now: Date = Date()) -> String {
        let selected = active()
        return usable(selected, now: now) ? selected : next(excluding: [selected], now: now) ?? selected
    }
}
