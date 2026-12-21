import Darwin
import Foundation

/// Opt-in usage-based switching between Codex identities.
public struct CodexSwitching: Codable, Equatable, Sendable {
    public var enabled = false
    /// Switch before a turn once the 5-hour or weekly window reaches these percentages.
    public var sessionLimit = 90.0
    public var weeklyLimit = 98.0
    /// Threads with more context than this continue from a local brief instead of a full resume.
    public var resumeLimit = 50_000
    public init() {}
}

/// What a Codex rollout file says about its last turn.
public struct CodexRolloutState: Equatable, Sendable {
    public var thread: UUID?
    public var limited = false
    /// Input tokens of the newest request, about the size of the thread's context.
    public var context: Int?
    public var resetsAt: Date?
}

/// Codex keeps every thread in `CODEX_HOME/sessions/YYYY/MM/DD/rollout-…-<id>.jsonl`.
public enum CodexRollouts {
    static func thread(_ url: URL) -> UUID? {
        let name = url.deletingPathExtension().lastPathComponent
        guard name.hasPrefix("rollout-"), name.count > 36 else { return nil }
        return UUID(uuidString: String(name.suffix(36)))
    }

    static func files(in home: URL) -> [(URL, Date)] {
        // Some setups link `sessions` to a shared store. Walk the real folder.
        let root = home.appendingPathComponent("sessions", isDirectory: true).resolvingSymlinksInPath()
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey])
        else { return [] }
        var found: [(URL, Date)] = []
        for case let url as URL in walker where url.pathExtension == "jsonl" && url.lastPathComponent.hasPrefix("rollout-") {
            guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]),
                  values.isRegularFile == true else { continue }
            found.append((url, values.contentModificationDate ?? .distantPast))
        }
        return found
    }

    public static func find(_ thread: UUID, in home: URL) -> URL? {
        let suffix = thread.uuidString.lowercased() + ".jsonl"
        return files(in: home).first { $0.0.lastPathComponent.lowercased().hasSuffix(suffix) }?.0
    }

    /// The thread a run just wrote to.
    public static func newest(in home: URL, since: Date) -> URL? {
        files(in: home).filter { $0.1 >= since }.max { $0.1 < $1.1 }?.0
    }

    /// A moved thread still carries the old identity's limit. Only what this attempt wrote counts.
    public static func written(_ url: URL, since: Date) -> Bool {
        ((try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast) >= since
    }

    /// Reads only the tail. The newest turn result decides; an older limit followed by success does not count.
    public static func inspect(_ url: URL, bytes: UInt64 = 1 << 20) -> CodexRolloutState {
        var state = CodexRolloutState(thread: thread(url))
        guard let handle = try? FileHandle(forReadingFrom: url) else { return state }
        defer { try? handle.close() }
        if let size = try? handle.seekToEnd(), size > bytes { try? handle.seek(toOffset: size - bytes) } else { try? handle.seek(toOffset: 0) }
        guard let data = try? handle.readToEnd() else { return state }
        var decided = false
        for line in data.split(separator: 10).reversed() {
            guard let json = try? JSONSerialization.jsonObject(with: Data(line)) as? AgentJSON,
                  let payload = json["payload"] as? AgentJSON, let type = payload["type"] as? String else { continue }
            if !decided, ["task_complete", "turn_complete", "error", "turn_aborted"].contains(type) {
                let info = (payload["error"] as? AgentJSON)?["codex_error_info"] ?? payload["codex_error_info"]
                state.limited = (info as? String) == "usage_limit_exceeded"
                    || ((info as? AgentJSON)?.keys.contains("usage_limit_exceeded") ?? false)
                decided = true
            }
            if state.context == nil, type == "token_count", let info = payload["info"] as? AgentJSON,
               let last = info["last_token_usage"] as? AgentJSON, let input = last["input_tokens"] as? Int {
                state.context = input
                if let limits = payload["rate_limits"] as? AgentJSON {
                    let resets = ["primary", "secondary"].compactMap { limits[$0] as? AgentJSON }
                        .filter { (($0["used_percent"] as? Double) ?? 0) >= 99 }
                        .compactMap { ($0["resets_at"] as? Double).map { Date(timeIntervalSince1970: $0) } }
                    state.resetsAt = resets.max()
                }
            }
            if decided && state.context != nil { break }
        }
        return state
    }

    /// Copy-on-write clone into another identity's home, keeping the relative path. Never touches the source.
    @discardableResult
    public static func transfer(_ url: URL, from source: URL, to target: URL) throws -> URL {
        let base = source.resolvingSymlinksInPath().path + "/"
        let path = url.resolvingSymlinksInPath().path
        guard path.hasPrefix(base) else { throw BotRuntime.Failure("Rollout is outside its Codex home.") }
        let destination = target.appendingPathComponent(String(path.dropFirst(base.count)))
        // Identities that share one sessions folder already see the thread.
        if destination.resolvingSymlinksInPath().path == path { return url }
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let temporary = destination.deletingLastPathComponent().appendingPathComponent(".orkyn-\(UUID().uuidString)")
        if clonefile(url.path, temporary.path, 0) != 0 {
            try FileManager.default.copyItem(at: url, to: temporary)
        }
        guard rename(temporary.path, destination.path) == 0 else {
            try? FileManager.default.removeItem(at: temporary)
            throw BotRuntime.Failure("Could not move the Codex thread to the next identity.")
        }
        return destination
    }
}

extension BotProfiles {
    private var settingsURL: URL { directory.appendingPathComponent("switching.json") }
    private var exhaustedURL: URL { directory.appendingPathComponent("exhausted.json") }

    public func switching() -> CodexSwitching {
        (try? Data(contentsOf: settingsURL)).flatMap { try? JSONDecoder().decode(CodexSwitching.self, from: $0) } ?? CodexSwitching()
    }

    public func saveSwitching(_ value: CodexSwitching) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(value).write(to: settingsURL, options: .atomic)
    }

    /// The `CODEX_HOME` a profile runs with. `default` is the system login.
    public func home(for name: String) throws -> URL {
        name == "default" ? defaultHome : try folder(name)
    }

    private func exhausted() -> [String: Double] {
        (try? Data(contentsOf: exhaustedURL)).flatMap { try? JSONDecoder().decode([String: Double].self, from: $0) } ?? [:]
    }

    public func markExhausted(_ name: String, until: Date) throws {
        var all = exhausted().filter { $0.value > Date().timeIntervalSince1970 }
        all[name] = until.timeIntervalSince1970
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(all).write(to: exhaustedURL, options: .atomic)
    }

    /// `nil` means no reading is known for this identity yet.
    func usable(_ name: String, policy: CodexSwitching, now: Date) -> Bool? {
        if let until = exhausted()[name], until > now.timeIntervalSince1970 { return false }
        guard let home = try? home(for: name) else { return false }
        let readings = LocalUsageScanner.latestCodexQuota(CodexRollouts.files(in: home).map {
            ($0.0, Int64($0.1.timeIntervalSince1970 * 1000))
        }, nowMs: Int64(now.timeIntervalSince1970 * 1000))
        if readings.isEmpty { return nil }
        return readings.allSatisfy { $0.usedPercent < (QuotaPolicy.isWeekly($0) ? policy.weeklyLimit : policy.sessionLimit) }
    }

    /// Identities in preference order: the selected one, then the rest. Known-good before unknown.
    public func next(excluding tried: Set<String>, now: Date = Date()) -> String? {
        let policy = switching()
        let selected = (try? active()) ?? "default"
        var order = [selected]
        for name in ["default"] + names() where !order.contains(name) { order.append(name) }
        let open = order.filter { !tried.contains($0) }.map { ($0, usable($0, policy: policy, now: now)) }
        return open.first { $0.1 == true }?.0 ?? open.first { $0.1 == nil }?.0
    }

    /// The identity for the next turn. Without switching, the selected one, or the one a thread already lives in.
    public func choose(current: String? = nil, now: Date = Date()) throws -> String {
        let policy = switching()
        let preferred = try current ?? active()
        guard policy.enabled, usable(preferred, policy: policy, now: now) == false else { return preferred }
        return next(excluding: [preferred], now: now) ?? preferred
    }
}

/// Models the Codex CLI offers this login, read from its local cache.
public struct CodexModel: Identifiable, Equatable, Sendable {
    public var id: String { slug }
    public let slug: String
    public let name: String
    public let summary: String
}

extension BotProfiles {
    public func models(for profile: String = "default") -> [CodexModel] {
        guard let home = try? home(for: profile),
              let data = try? Data(contentsOf: home.appendingPathComponent("models_cache.json")),
              let json = try? JSONSerialization.jsonObject(with: data) as? AgentJSON,
              let models = json["models"] as? [AgentJSON] else { return [] }
        return models.filter { $0["visibility"] as? String != "hide" }
            .sorted { ($0["priority"] as? Int ?? 99) < ($1["priority"] as? Int ?? 99) }
            .compactMap { item in
                guard let slug = item["slug"] as? String, !slug.isEmpty else { return nil }
                return CodexModel(slug: slug, name: item["display_name"] as? String ?? slug, summary: item["description"] as? String ?? "")
            }
    }
}
