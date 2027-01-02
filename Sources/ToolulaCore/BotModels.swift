import Foundation

/// How a persistent Bot is triggered.
public enum BotScheduleKind: String, Codable, Sendable, CaseIterable, Identifiable {
    case manual
    case interval
    case cron
    case heartbeat

    public var id: String { rawValue }
}

/// Workspace isolation mode when a Bot executes a run.
public enum BotWorkspaceMode: String, Codable, Sendable, CaseIterable, Identifiable {
    /// Creates an isolated child Git worktree for every run.
    case isolatedChildWorktree = "new-per-run"
    /// Reuses a single bound worktree persistently.
    case boundWorktree = "bound"
    /// Runs directly in the project's main checkout (ideal for read-only heartbeat checks).
    case mainCheckout = "main"

    public var id: String { rawValue }
}

/// External event bridge bound to a Bot (consumed by Phase 5 `toolula serve`).
public enum BotConnectorKind: String, Codable, Sendable, CaseIterable, Identifiable {
    case webhook
    case github
    case slack
    case linear
    case discord
    case feishu

    public var id: String { rawValue }
}

public struct BotConnectorBinding: Codable, Sendable, Identifiable, Hashable {
    public var id: String
    public var kind: BotConnectorKind
    public var target: String
    public var enabled: Bool

    public var isOutbound: Bool {
        let value = target.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return value.hasPrefix("https://") || value.hasPrefix("http://")
    }

    public init(
        id: String = "conn_" + UUID().uuidString.prefix(8).lowercased(),
        kind: BotConnectorKind,
        target: String,
        enabled: Bool = true
    ) {
        self.id = id
        self.kind = kind
        self.target = target
        self.enabled = enabled
    }
}

/// Members of the Orkyn pod. Each species is a built-in role with its own seal.
public enum PodSpecies: String, Codable, Sendable, CaseIterable, Identifiable {
    case orca, narwhal, beluga, humpback, octopus, manta

    public var id: String { rawValue }
}

/// Persistent autonomous Bot entity with its own persona, schedule, memory journal, runner, and project binding.
public struct BotRecord: Codable, Sendable, Identifiable, Hashable {
    public var id: String
    public var name: String
    public var role: String
    public var preamble: String
    public var projectId: String?
    public var worktreeId: String?
    public var runner: AgentRunnerKind
    public var modelId: String
    public var scheduleKind: BotScheduleKind
    public var intervalMinutes: Int
    public var cronExpression: String
    public var workspaceMode: BotWorkspaceMode
    public var heartbeatSeconds: Int
    public var autoApprove: Bool
    public var enabled: Bool
    public var memoryJournal: String
    public var connectors: [BotConnectorBinding]
    /// Set for Bots created from a pod member. Nil for custom Bots.
    public var species: PodSpecies?
    /// May read the owner's mail and calendar and save drafts without asking. Runs that others request never may.
    public var office: Bool?
    /// In the background, where nobody can be asked: may change files in its own workspace. Off unless the owner says so.
    public var editsFiles: Bool?
    public var lastRunAt: Date?
    public var nextRunAt: Date?
    public var lastHeartbeatAt: Date?
    public var createdAt: Date
    public var updatedAt: Date

    /// Ignore activity timestamps and journal updates while a manual request is being composed.
    public func acceptsAssignment(for expected: BotRecord) -> Bool {
        enabled && id == expected.id && projectId == expected.projectId && worktreeId == expected.worktreeId
            && workspaceMode == expected.workspaceMode && runner == expected.runner && modelId == expected.modelId
            && autoApprove == expected.autoApprove && office == expected.office && editsFiles == expected.editsFiles && species == expected.species
            && preamble == expected.preamble && role == expected.role
    }

    public init(
        id: String = "bot_" + UUID().uuidString.prefix(8).lowercased(),
        name: String,
        role: String,
        preamble: String,
        projectId: String? = nil,
        worktreeId: String? = nil,
        runner: AgentRunnerKind = .pelorusLocal,
        modelId: String = "",
        scheduleKind: BotScheduleKind = .manual,
        intervalMinutes: Int = 60,
        cronExpression: String = "0 9 * * 1-5",
        workspaceMode: BotWorkspaceMode = .isolatedChildWorktree,
        heartbeatSeconds: Int = 300,
        autoApprove: Bool = false,
        enabled: Bool = true,
        memoryJournal: String = "",
        connectors: [BotConnectorBinding] = [],
        species: PodSpecies? = nil,
        lastRunAt: Date? = nil,
        nextRunAt: Date? = nil,
        lastHeartbeatAt: Date? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.role = role
        self.preamble = preamble
        self.projectId = projectId
        self.worktreeId = worktreeId
        self.runner = runner
        self.modelId = modelId
        self.scheduleKind = scheduleKind
        self.intervalMinutes = max(1, intervalMinutes)
        self.cronExpression = cronExpression
        self.workspaceMode = workspaceMode
        self.heartbeatSeconds = max(30, heartbeatSeconds)
        self.autoApprove = autoApprove
        self.enabled = enabled
        self.memoryJournal = memoryJournal
        self.connectors = connectors
        self.species = species
        self.lastRunAt = lastRunAt
        self.nextRunAt = nextRunAt
        self.lastHeartbeatAt = lastHeartbeatAt
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public enum BotRunStatus: String, Codable, Sendable, CaseIterable {
    case queued
    case running
    case needsUser = "needs-user"
    case completed
    case failed
    case cancelled
}

/// Execution log entry for a single Bot invocation (scheduled, heartbeat, connector, or manual).
public struct BotRunRecord: Codable, Sendable, Identifiable, Hashable {
    public var id: String
    public var botId: String
    public var triggerReason: String
    public var worktreeId: String?
    public var branch: String?
    public var terminalHandle: String?
    public var conversationId: UUID?
    public var status: BotRunStatus
    public var summary: String
    public var changedFileCount: Int
    public var additions: Int
    public var deletions: Int
    public var startedAt: Date
    public var finishedAt: Date?

    public init(
        id: String = "brun_" + UUID().uuidString.prefix(8).lowercased(),
        botId: String,
        triggerReason: String = "manual",
        worktreeId: String? = nil,
        branch: String? = nil,
        terminalHandle: String? = nil,
        conversationId: UUID? = nil,
        status: BotRunStatus = .queued,
        summary: String = "",
        changedFileCount: Int = 0,
        additions: Int = 0,
        deletions: Int = 0,
        startedAt: Date = Date(),
        finishedAt: Date? = nil
    ) {
        self.id = id
        self.botId = botId
        self.triggerReason = triggerReason
        self.worktreeId = worktreeId
        self.branch = branch
        self.terminalHandle = terminalHandle
        self.conversationId = conversationId
        self.status = status
        self.summary = summary
        self.changedFileCount = changedFileCount
        self.additions = additions
        self.deletions = deletions
        self.startedAt = startedAt
        self.finishedAt = finishedAt
    }
}

/// Lightweight 5-field standard Cron expression evaluator (`min hour day month weekday`).
/// Supports `*`, `*/step`, exact values, ranges `a-b`, and comma-separated lists.
public struct CronExpressionMatcher: Sendable {
    public let minutes: Set<Int>
    public let hours: Set<Int>
    public let days: Set<Int>
    public let months: Set<Int>
    public let weekdays: Set<Int>

    public init?(expression: String) {
        let parts = expression
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
        guard parts.count == 5,
              let minSet = Self.parseField(parts[0], min: 0, max: 59),
              let hourSet = Self.parseField(parts[1], min: 0, max: 23),
              let daySet = Self.parseField(parts[2], min: 1, max: 31),
              let monthSet = Self.parseField(parts[3], min: 1, max: 12),
              let rawWeekdays = Self.parseField(parts[4], min: 0, max: 7) else {
            return nil
        }
        // Normalize Sunday (both 0 and 7 map to Calendar weekday 1; POSIX 0=Sun..6=Sat -> Calendar 1..7)
        var calWeekdays: Set<Int> = []
        for w in rawWeekdays {
            let posixDay = w == 7 ? 0 : w
            calWeekdays.insert(posixDay + 1)
        }
        self.minutes = minSet
        self.hours = hourSet
        self.days = daySet
        self.months = monthSet
        self.weekdays = calWeekdays
    }

    public func matches(_ date: Date, calendar: Calendar = .current) -> Bool {
        let comps = calendar.dateComponents([.minute, .hour, .day, .month, .weekday], from: date)
        guard let m = comps.minute,
              let h = comps.hour,
              let d = comps.day,
              let mo = comps.month,
              let wd = comps.weekday else { return false }
        return minutes.contains(m)
            && hours.contains(h)
            && days.contains(d)
            && months.contains(mo)
            && weekdays.contains(wd)
    }

    public func nextFireDate(after date: Date, calendar: Calendar = .current) -> Date? {
        guard let start = calendar.date(byAdding: .minute, value: 1, to: calendar.date(bySetting: .second, value: 0, of: date) ?? date) else {
            return nil
        }
        var candidate = start
        // Search up to 32 days ahead minute by minute in reasonable jumps
        let limit = 32 * 24 * 60
        for _ in 0..<limit {
            if matches(candidate, calendar: calendar) { return candidate }
            guard let next = calendar.date(byAdding: .minute, value: 1, to: candidate) else { break }
            candidate = next
        }
        return nil
    }

    private static func parseField(_ token: String, min: Int, max: Int) -> Set<Int>? {
        var result: Set<Int> = []
        for segment in token.split(separator: ",").map(String.init) {
            let stepParts = segment.split(separator: "/").map(String.init)
            guard stepParts.count <= 2 else { return nil }
            let step = stepParts.count == 2 ? (Int(stepParts[1]) ?? 0) : 1
            guard step > 0 else { return nil }

            let base = stepParts[0]
            let rangeStart: Int
            let rangeEnd: Int
            if base == "*" {
                rangeStart = min
                rangeEnd = max
            } else if base.contains("-") {
                let bounds = base.split(separator: "-").map(String.init)
                guard bounds.count == 2, let a = Int(bounds[0]), let b = Int(bounds[1]), a >= min, b <= max, a <= b else {
                    return nil
                }
                rangeStart = a
                rangeEnd = b
            } else {
                guard let exact = Int(base), exact >= min, exact <= max else { return nil }
                rangeStart = exact
                rangeEnd = stepParts.count == 2 ? max : exact
            }
            var v = rangeStart
            while v <= rangeEnd {
                result.insert(v)
                v += step
            }
        }
        return result.isEmpty ? nil : result
    }
}

/// Persisted inbound external connector / webhook event handled by `toolula serve` or Orkyn Daemon.
public struct ConnectorEventRecord: Codable, Sendable, Identifiable, Hashable {
    public var id: String
    public var kind: BotConnectorKind
    public var target: String
    public var eventName: String
    public var summary: String
    public var matchedBotIds: [String]
    public var createdAt: Date

    public init(
        id: String = "evt_" + UUID().uuidString.prefix(8).lowercased(),
        kind: BotConnectorKind,
        target: String,
        eventName: String,
        summary: String,
        matchedBotIds: [String] = [],
        createdAt: Date = Date()
    ) {
        self.id = id
        self.kind = kind
        self.target = target
        self.eventName = eventName
        self.summary = summary
        self.matchedBotIds = matchedBotIds
        self.createdAt = createdAt
    }
}

/// The schedule most people mean: some days of the week at one time. 1 = Sunday, as in Calendar.
public struct WeeklyTime: Sendable, Equatable {
    public var days: Set<Int>
    /// Minutes after midnight.
    public var minute: Int

    public init(days: Set<Int>, minute: Int) {
        self.days = days
        self.minute = minute
    }

    /// Nil when the expression says anything more than that.
    public init?(cron: String) {
        let parts = cron.split(whereSeparator: \.isWhitespace)
        guard parts.count == 5, let minute = Int(parts[0]), let hour = Int(parts[1]), parts[2] == "*", parts[3] == "*",
              let matcher = CronExpressionMatcher(expression: cron) else { return nil }
        self.init(days: matcher.weekdays, minute: hour * 60 + minute)
    }

    public var cron: String {
        let list = days == [2, 3, 4, 5, 6] ? "1-5" : days.count == 7 ? "*" : days.sorted().map { String($0 - 1) }.joined(separator: ",")
        return "\(minute % 60) \(minute / 60) * * \(list)"
    }
}
