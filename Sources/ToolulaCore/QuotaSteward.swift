import Foundation

/// Where the octopus reads quota windows from.
public protocol QuotaSource: Sendable {
    func readings() -> [QuotaReading]
}

/// Reads Orca's usage file and Codex session logs, at most once a minute.
final class LiveQuotaSource: QuotaSource, @unchecked Sendable {
    private let lock = NSLock()
    private var cached: (at: Date, value: [QuotaReading])?

    func readings() -> [QuotaReading] {
        lock.lock(); defer { lock.unlock() }
        if let cached, Date().timeIntervalSince(cached.at) < 60 { return cached.value }
        let value = LocalUsageScanner.quotaReadings()
        cached = (Date(), value)
        return value
    }
}

/// `quota-readings.json` in a test home: a JSON array of `QuotaReading`.
struct FixtureQuotaSource: QuotaSource {
    let file: URL
    func readings() -> [QuotaReading] {
        (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([QuotaReading].self, from: $0) } ?? []
    }
}

public enum QuotaSources {
    /// Live readings only for the real data home. A test home reads its fixture; other layouts read nothing.
    public static func automatic(layout: CorePathLayout = .default) -> QuotaSource? {
        if let home = ProcessInfo.processInfo.environment["TOOLULA_TEST_HOME"], !home.isEmpty {
            return FixtureQuotaSource(file: URL(fileURLWithPath: home).appendingPathComponent("quota-readings.json"))
        }
        return layout.root == CorePathLayout.default.root ? LiveQuotaSource() : nil
    }
}

/// A Codex login that Orca keeps in its own `CODEX_HOME`. Orkyn only points Codex at the folder.
public struct CodexAccount: Sendable, Equatable, Identifiable {
    public let id: String
    public let home: String
    public var short: String { String(id.prefix(8)) }
}

public enum CodexAccounts {
    /// `<orca>/codex-accounts/<uuid>/home` folders that hold a login. Credentials are never read.
    public static func discover(orcaSupport: URL) -> [CodexAccount] {
        let root = orcaSupport.appendingPathComponent("codex-accounts", isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        return names.sorted().compactMap { name in
            guard UUID(uuidString: name) != nil else { return nil }
            let home = root.appendingPathComponent(name, isDirectory: true).appendingPathComponent("home", isDirectory: true)
            guard FileManager.default.fileExists(atPath: home.appendingPathComponent("auth.json").path) else { return nil }
            return CodexAccount(id: name.lowercased(), home: home.path)
        }
    }

    /// Same rule as the quota source: the real home reads Orca's folder, a test home its own copy, anything else nothing.
    public static func automatic(layout: CorePathLayout = .default) -> @Sendable () -> [CodexAccount] {
        if let home = ProcessInfo.processInfo.environment["TOOLULA_TEST_HOME"], !home.isEmpty {
            let support = URL(fileURLWithPath: home).appendingPathComponent("orca-support", isDirectory: true)
            return { discover(orcaSupport: support) }
        }
        guard layout.root == CorePathLayout.default.root else { return { [] } }
        let support = LocalUsageScanOptions().orcaSupportDirectory
        return { discover(orcaSupport: support) }
    }
}

/// The octopus's limits. Scheduled runs wait while a window is above its limit; people never wait.
/// With `switchAccounts`, Codex runs move to another Orca Codex login that has room instead.
public struct QuotaPolicy: Codable, Sendable, Equatable {
    public var sessionLimit: Double
    public var weeklyLimit: Double
    public var switchAccounts: Bool

    public static let standard = QuotaPolicy(sessionLimit: 85, weeklyLimit: 95)

    public init(sessionLimit: Double, weeklyLimit: Double, switchAccounts: Bool = false) {
        self.sessionLimit = sessionLimit
        self.weeklyLimit = weeklyLimit
        self.switchAccounts = switchAccounts
    }

    /// Settings saved before account switching existed decode with it off.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sessionLimit = try c.decode(Double.self, forKey: .sessionLimit)
        weeklyLimit = try c.decode(Double.self, forKey: .weeklyLimit)
        switchAccounts = try c.decodeIfPresent(Bool.self, forKey: .switchAccounts) ?? false
    }

    /// Only runs that a clock started can wait. Anything a person or a message asked for runs now.
    public static let deferrable: Set<String> = [
        BotScheduleKind.cron.rawValue, BotScheduleKind.interval.rawValue, BotScheduleKind.heartbeat.rawValue
    ]

    /// The windows the octopus judges by: the default account of each tool, newest reading per window.
    /// Readings older than a window, or already reset, say nothing about now.
    public static func current(_ readings: [QuotaReading], now: Date, account: String = "default") -> [QuotaReading] {
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        var newest: [String: QuotaReading] = [:]
        for reading in readings {
            let parts = reading.key.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 4, parts[0] == "local", parts[2].lowercased() == account,
                  ["claude", "codex", "antigravity"].contains(parts[1]) else { continue }
            if let resets = reading.resetsAt {
                guard resets > nowMs else { continue }
            } else if nowMs - reading.recordedAt >= Int64(max(reading.windowMinutes, 300)) * 60_000 {
                continue
            }
            let slot = parts[1] + "|" + parts[3]
            if newest[slot].map({ $0.recordedAt < reading.recordedAt }) ?? true { newest[slot] = reading }
        }
        return newest.values.sorted { $0.key < $1.key }
    }

    public func limit(for reading: QuotaReading) -> Double { Self.isWeekly(reading) ? weeklyLimit : sessionLimit }

    /// The Codex login with the most room, when switching is on. An account without readings is unknown, so never chosen.
    public func alternate(in readings: [QuotaReading], accounts: [CodexAccount], now: Date) -> CodexAccount? {
        guard switchAccounts else { return nil }
        return accounts
            .map { ($0, Self.current(readings, now: now, account: $0.id)) }
            .filter { _, windows in !windows.isEmpty && windows.allSatisfy { $0.usedPercent < limit(for: $0) } }
            .min { $0.1.map(\.usedPercent).max()! < $1.1.map(\.usedPercent).max()! }?.0
    }

    public func blocking(_ runner: AgentRunnerKind, in readings: [QuotaReading], now: Date) -> QuotaReading? {
        guard let tool = Self.tool(runner) else { return nil }
        return Self.current(readings, now: now)
            .filter { $0.key.hasPrefix("local|\(tool)|") && $0.usedPercent >= limit(for: $0) }
            .max { ($0.resetsAt ?? 0) < ($1.resetsAt ?? 0) }
    }

    static func tool(_ runner: AgentRunnerKind) -> String? {
        switch runner {
        case .claudeCode: return "claude"
        case .codex: return "codex"
        case .gemini: return "antigravity"
        case .aider, .custom, .pelorusLocal: return nil
        }
    }

    static func isWeekly(_ reading: QuotaReading) -> Bool { reading.key.hasSuffix("weekly") }

}

public struct QuotaHold: Sendable, Equatable {
    public var runId: String
    public var label: String
    public var used: Double
    public var resetsAt: Date?
    public var heldAt: Date
}

public struct PodLogEntry: Sendable, Equatable, Identifiable {
    public var id: Int64
    public var botId: String
    public var at: Date
    public var text: String
}

extension ToolulaDatabase {
    // MARK: Pod settings and logbook

    public func podSettings<T: Decodable>(_ type: T.Type, bot: String) throws -> T? {
        guard let json = try db.query("SELECT json FROM pod_settings WHERE bot_id=?", [.text(bot)]).first?.string("json")
        else { return nil }
        return try? JSONDecoder().decode(type, from: Data(json.utf8))
    }

    public func savePodSettings<T: Encodable>(_ value: T, bot: String) throws {
        let json = String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
        try db.run("INSERT INTO pod_settings(bot_id,json) VALUES(?,?) ON CONFLICT(bot_id) DO UPDATE SET json=excluded.json",
                   [.text(bot), .text(json)])
    }

    /// Keeps the newest 200 lines per member.
    public func appendPodLog(bot: String, _ text: String, at: Date = Date()) throws {
        let line = text.components(separatedBy: .newlines).joined(separator: " ")
        try db.run("INSERT INTO pod_log(bot_id,at,text) VALUES(?,?,?)", [.text(bot), .double(at.timeIntervalSince1970), .text(line)])
        try db.run("""
            DELETE FROM pod_log WHERE bot_id=? AND id NOT IN (SELECT id FROM pod_log WHERE bot_id=? ORDER BY id DESC LIMIT 200)
            """, [.text(bot), .text(bot)])
    }

    public func podLog(bot: String, limit: Int = 50) throws -> [PodLogEntry] {
        try db.query("SELECT * FROM pod_log WHERE bot_id=? ORDER BY id DESC LIMIT ?", [.text(bot), .int(Int64(limit))]).compactMap { row in
            guard let id = row.int("id"), let at = row.double("at"), let text = row.string("text") else { return nil }
            return PodLogEntry(id: id, botId: bot, at: Date(timeIntervalSince1970: at), text: text)
        }
    }

    // MARK: Octopus

    /// The first enabled octopus speaks for the pod. Without one, nothing waits.
    public func quotaSteward() throws -> (bot: BotRecord, policy: QuotaPolicy)? {
        guard let bot = try listBots().first(where: { $0.species == .octopus && $0.enabled }) else { return nil }
        return (bot, try podSettings(QuotaPolicy.self, bot: bot.id) ?? .standard)
    }

    public func quotaHolds() throws -> [QuotaHold] {
        try db.query("""
            SELECT h.* FROM quota_holds h JOIN bot_runs b ON b.id=h.run_id WHERE b.status='queued' ORDER BY h.held_at
            """).compactMap { row in
            guard let run = row.string("run_id"), let label = row.string("label"), let used = row.double("used"),
                  let held = row.double("held_at") else { return nil }
            return QuotaHold(runId: run, label: label, used: used,
                             resetsAt: row.double("resets_at").map { Date(timeIntervalSince1970: $0) },
                             heldAt: Date(timeIntervalSince1970: held))
        }
    }

    /// Called inside the claim transaction. Logs once per run, not once per tick.
    func holdForQuota(_ run: BotRunRecord, bot: BotRecord, steward: BotRecord, reading: QuotaReading, now: Date) throws {
        let resets = reading.resetsAt.map { Double($0) / 1000 }
        let inserted = try db.run("""
            INSERT INTO quota_holds(run_id,label,used,resets_at,held_at) VALUES(?,?,?,?,?)
            ON CONFLICT(run_id) DO UPDATE SET label=excluded.label,used=excluded.used,resets_at=excluded.resets_at
            WHERE quota_holds.label!=excluded.label
            """, [.text(run.id), .text(reading.label), .double(reading.usedPercent),
                  resets.map(SQLValue.double) ?? .null, .double(now.timeIntervalSince1970)])
        guard inserted > 0 else { return }
        let when = resets.map { " · " + Self.clock(Date(timeIntervalSince1970: $0)) + " 重置" } ?? ""
        try appendPodLog(bot: steward.id, "暂缓 \(bot.name)：\(reading.label) 已用 \(Int(reading.usedPercent.rounded()))%\(when)", at: now)
    }

    func logAccountSwitch(_ bot: BotRecord, steward: BotRecord, from reading: QuotaReading, to account: String, now: Date) throws {
        try appendPodLog(bot: steward.id, "换号 \(bot.name)：\(reading.label) 已用 \(Int(reading.usedPercent.rounded()))%，改用 \(account)", at: now)
    }

    func releaseQuotaHold(_ run: BotRunRecord, bot: BotRecord, steward: BotRecord?, now: Date) throws {
        guard try db.run("DELETE FROM quota_holds WHERE run_id=?", [.text(run.id)]) > 0, let steward else { return }
        try appendPodLog(bot: steward.id, "放行 \(bot.name)：额度已回落", at: now)
    }

    static func clock(_ date: Date) -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = Calendar.current.isDateInToday(date) ? "HH:mm" : "M/d HH:mm"
        return format.string(from: date)
    }
}
