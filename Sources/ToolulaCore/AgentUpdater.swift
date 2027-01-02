import Foundation

/// How a CLI came onto this Mac, and so how it gets newer.
public enum AgentInstall: Equatable, Sendable {
    case npm(package: String, prefix: String)
    case brew(name: String, cask: Bool, prefix: String)
    /// The CLI has a command that updates itself.
    case own([String])
    /// Part of an app, which brings its own updates.
    case app(String)
    case unknown

    public init(_ agent: NativeAgent, executable: String) {
        let path = URL(fileURLWithPath: executable).resolvingSymlinksInPath().path
        if let mark = path.range(of: "/lib/node_modules/") {
            let parts = path[mark.upperBound...].split(separator: "/").map(String.init)
            let package = parts.first?.hasPrefix("@") == true ? parts.prefix(2).joined(separator: "/") : parts.first ?? ""
            self = AgentUpdater.isPackage(package) ? .npm(package: package, prefix: String(path[..<mark.lowerBound])) : .unknown
            return
        }
        for (folder, cask) in [("/Caskroom/", true), ("/Cellar/", false)] {
            guard let mark = path.range(of: folder), let name = path[mark.upperBound...].split(separator: "/").first.map(String.init),
                  AgentUpdater.isPackage(name) else { continue }
            self = .brew(name: name, cask: cask, prefix: String(path[..<mark.lowerBound]))
            return
        }
        if let app = path.components(separatedBy: "/").first(where: { $0.hasSuffix(".app") }) { self = .app(String(app.dropLast(4))); return }
        switch agent {
        case .claude, .antigravity, .copilot, .grok: self = .own(["update"])
        case .opencode: self = .own(["upgrade"])
        default: self = .unknown
        }
    }
}

public struct AgentVersion: Equatable, Sendable {
    public let install: AgentInstall
    public let current: String?
    /// Set only when it is newer than the current one.
    public let latest: String?
    /// False when the newest version could not be looked up, for example without a network.
    public let known: Bool

    public init(install: AgentInstall, current: String?, latest: String?, known: Bool = true) {
        self.install = install; self.current = current; self.latest = latest; self.known = known
    }
}

/// Looks for newer versions of the CLIs, installs them, and goes back when a new one does not start.
public struct AgentUpdater: Sendable {
    public struct Failure: LocalizedError {
        public let message: String
        public var errorDescription: String? { message }
    }
    typealias Run = @Sendable (_ executable: String, _ arguments: [String], _ timeout: TimeInterval) throws -> (code: Int32, text: String)
    private let run: Run
    private let npm: @Sendable (String?) -> String?

    public init() {
        self.init(run: { executable, arguments, timeout in
            let environment = ProcessInfo.processInfo.environment.merging(AgentProcess.environment) { _, new in new }
                .merging(["NO_COLOR": "1", "NPM_CONFIG_UPDATE_NOTIFIER": "false"]) { _, new in new }
            let output = try FleetOutput.run(executable, arguments, cwd: NSTemporaryDirectory(), env: environment, limit: 262_144, timeout: timeout, tail: true)
            return (output.code, output.text)
        }, npm: { prefix in
            // The one next to the packages belongs to them.
            CLIAgentDiscovery.findExecutable("npm", in: (prefix.map { [$0 + "/bin"] } ?? []) + CLIAgentDiscovery.defaultSearchPaths().filter { $0.hasPrefix("/") })
        })
    }
    init(run: @escaping Run, npm: @escaping @Sendable (String?) -> String?) { self.run = run; self.npm = npm }

    // MARK: Looking

    /// Current and newest versions. Asks each package manager once. Without a network, `latest` stays empty.
    public func versions(_ agents: [NativeAgent: String]) -> [NativeAgent: AgentVersion] {
        var result: [NativeAgent: AgentVersion] = [:], groups: [String: [(NativeAgent, String)]] = [:]
        let lock = NSLock()
        for (agent, executable) in agents {
            if case .npm(let package, let prefix) = AgentInstall(agent, executable: executable) { groups[prefix, default: []].append((agent, package)) }
        }
        let jobs: [@Sendable () -> [(NativeAgent, AgentVersion)]] = groups.map { prefix, items in
            { @Sendable in
                let newest = outdated(items.map(\.1), prefix: prefix)
                return items.map { agent, package in
                    let current = Self.packageVersion(package, prefix: prefix)
                    return (agent, AgentVersion(install: .npm(package: package, prefix: prefix), current: current, latest: Self.newer(newest?[package], than: current), known: newest != nil))
                }
            }
        } + agents.compactMap { agent, executable in
            let install = AgentInstall(agent, executable: executable)
            if case .npm = install { return nil }
            return { @Sendable in
                let current = (try? run(executable, ["--version"], 20)).flatMap { $0.code == 0 ? Self.version(in: $0.text) : nil }
                guard case .brew(let name, let cask, let prefix) = install else { return [(agent, AgentVersion(install: install, current: current, latest: nil))] }
                let text = try? run(prefix + "/bin/brew", ["outdated", "--json=v2", cask ? "--cask" : "--formula", name], 60).text
                let list = text.flatMap(Self.object)?[cask ? "casks" : "formulae"] as? [[String: Any]]
                let latest = (list?.first?["current_version"] as? String)?.components(separatedBy: ",").first
                return [(agent, AgentVersion(install: install, current: current, latest: Self.newer(latest, than: current), known: list != nil))]
            }
        }
        DispatchQueue.concurrentPerform(iterations: jobs.count) { index in
            let found = jobs[index]()
            lock.withLock { for (agent, version) in found { result[agent] = version } }
        }
        return result
    }

    private func outdated(_ packages: [String], prefix: String) -> [String: String]? {
        guard let npm = npm(prefix), let output = try? run(npm, ["outdated", "-g", "--json", "--prefix", prefix] + packages, 40) else { return nil }
        // Nothing outdated may print nothing at all.
        guard let root = Self.object(in: output.text) else { return output.code == 0 ? [:] : nil }
        if root["error"] != nil { return nil }
        return root.compactMapValues { ($0 as? [String: Any])?["latest"] as? String }
    }

    /// Some process on this Mac runs the CLI, in Orkyn or elsewhere.
    public func inUse(_ agent: NativeAgent, executable: String) -> Bool {
        let real = URL(fileURLWithPath: executable).resolvingSymlinksInPath().path
        var paths = [executable, real]
        if case .npm(let package, let prefix) = AgentInstall(agent, executable: executable) { paths.append(prefix + "/lib/node_modules/" + package + "/") }
        if let list = try? run("/bin/ps", ["-axo", "args="], 10).text, list.split(separator: "\n").contains(where: { line in paths.contains { line.contains($0) } }) { return true }
        // Started by its name alone: the open program file tells.
        return (try? run("/usr/sbin/lsof", ["-t", "--", real], 10)).map { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.code == 0 } ?? false
    }

    // MARK: Changing

    /// Returns the version that is there afterwards.
    public func update(_ agent: NativeAgent, executable: String, to latest: String?) throws -> String? {
        switch AgentInstall(agent, executable: executable) {
        case .npm(let package, let prefix):
            guard let npm = npm(prefix) else { throw Failure(message: String(localized: "找不到 npm。")) }
            let before = Self.packageVersion(package, prefix: prefix)
            try place(package, latest, prefix: prefix, npm: npm)
            guard starts(executable) else {
                if let before { try place(package, before, prefix: prefix, npm: npm) }
                throw Failure(message: starts(executable) ? String(localized: "新版本打不开，已经恢复原来的版本。") : String(localized: "新版本打不开，恢复原来的版本也没有成功。请按安装说明重新安装。"))
            }
            return Self.packageVersion(package, prefix: prefix)
        case .brew(let name, let cask, let prefix):
            try finish(run(prefix + "/bin/brew", ["upgrade", cask ? "--cask" : "--formula", name], 900))
        case .own(let arguments):
            try finish(run(executable, arguments, 600))
        case .app, .unknown:
            throw Failure(message: String(localized: "这个智能体不能在这里更新。"))
        }
        guard starts(executable) else { throw Failure(message: String(localized: "更新后打不开。请按安装说明重新安装。")) }
        return Self.version(in: try run(executable, ["--version"], 30).text)
    }

    /// Official packages. An agent without one is installed as its website says.
    static func package(_ agent: NativeAgent) -> String? {
        switch agent {
        case .claude: "@anthropic-ai/claude-code"
        case .codex: "@openai/codex"
        case .gemini: "@google/gemini-cli"
        case .kimi: "@moonshot-ai/kimi-code"
        case .deepseek: "@deepseek-ai/dsh"
        case .opencode: "opencode-ai"
        case .copilot: "@github/copilot"
        case .antigravity, .grok, .muse: nil
        }
    }
    public func canInstall(_ agent: NativeAgent) -> Bool { Self.package(agent) != nil && npm(nil) != nil }

    public func install(_ agent: NativeAgent) throws {
        guard let package = Self.package(agent), let npm = npm(nil) else { throw Failure(message: String(localized: "找不到 npm。")) }
        try finish(run(npm, ["install", "-g", "--no-fund", "--no-audit", package + "@latest"], 900))
    }

    private func place(_ package: String, _ version: String?, prefix: String, npm: String) throws {
        let version = version.flatMap { Self.version(in: $0) } ?? "latest"
        try finish(run(npm, ["install", "-g", "--no-fund", "--no-audit", "--prefix", prefix, package + "@" + version], 900))
    }
    private func starts(_ executable: String) -> Bool { (try? run(executable, ["--version"], 30))?.code == 0 }
    private func finish(_ output: (code: Int32, text: String)) throws {
        if output.code != 0 { throw Failure(message: Self.reason(output.text)) }
    }

    // MARK: Reading

    /// What went wrong, in words that say what to do.
    static func reason(_ text: String) -> String {
        func has(_ words: String...) -> Bool { words.contains { text.contains($0) } }
        if has("EACCES", "EPERM", "Permission denied") { return String(localized: "没有权限写入安装文件夹。请按安装说明在终端里更新。") }
        if has("ENOTFOUND", "ETIMEDOUT", "ECONNRE", "EAI_AGAIN", "Could not resolve host") { return String(localized: "连不上下载服务器。请检查网络后再试。") }
        if has("ENOSPC", "No space left") { return String(localized: "磁盘空间不够。清理一些空间后再试。") }
        if has("EBADENGINE", "Unsupported engine") { return String(localized: "这个版本需要更新的 Node.js。") }
        let line = text.split(separator: "\n").last { !$0.trimmingCharacters(in: .whitespaces).isEmpty && !$0.contains("A complete log of this run") }
        return line.map { String(localized: "没有成功：\(String($0.prefix(200)))") } ?? String(localized: "没有成功，请稍后再试。")
    }

    static func isPackage(_ name: String) -> Bool { name.range(of: #"^(@[a-z0-9][a-z0-9._-]*/)?[a-z0-9][a-z0-9._@+-]*$"#, options: .regularExpression) != nil }

    static func version(in text: String) -> String? {
        text.range(of: #"\d+\.\d+(\.\d+)?(-[0-9A-Za-z.-]+)?"#, options: .regularExpression).map { String(text[$0]) }
    }

    static func packageVersion(_ package: String, prefix: String) -> String? {
        (try? Data(contentsOf: URL(fileURLWithPath: prefix + "/lib/node_modules/" + package + "/package.json")))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["version"] as? String
    }

    /// Package managers may print warnings around their JSON.
    static func object(in text: String) -> [String: Any]? {
        guard let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}"), start < end else { return nil }
        return try? JSONSerialization.jsonObject(with: Data(text[start...end].utf8)) as? [String: Any]
    }

    /// Nil unless it really is newer. Someone with a preview version is not sent back.
    static func newer(_ latest: String?, than current: String?) -> String? {
        guard let latest, let current, isNewer(latest, than: current) else { return nil }
        return latest
    }
    static func isNewer(_ a: String, than b: String) -> Bool {
        func parts(_ text: String) -> (core: [Int], preview: [String]) {
            let halves = text.split(separator: "+")[0].split(separator: "-", maxSplits: 1)
            return ((halves.first ?? "").split(separator: ".").map { Int($0) ?? 0 }, halves.count > 1 ? halves[1].split(separator: ".").map(String.init) : [])
        }
        guard !a.isEmpty, !b.isEmpty else { return false }
        let (a, b) = (parts(a), parts(b))
        for index in 0..<max(a.core.count, b.core.count) {
            let x = index < a.core.count ? a.core[index] : 0, y = index < b.core.count ? b.core[index] : 0
            if x != y { return x > y }
        }
        if a.preview.isEmpty || b.preview.isEmpty { return a.preview.isEmpty && !b.preview.isEmpty }
        for (x, y) in zip(a.preview, b.preview) where x != y {
            if let x = Int(x), let y = Int(y) { return x > y }
            if (Int(x) == nil) != (Int(y) == nil) { return Int(x) == nil }
            return x > y
        }
        return a.preview.count > b.preview.count
    }
}
