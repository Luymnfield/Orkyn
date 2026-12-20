import Foundation

/// A blended fallback rate is supplied by the user. Never infer a provider's tariff.
public struct FleetBudget: Codable, Equatable, Sendable {
    public var tokens: Int?
    public var usd: Double?
    public var usdPerMillion: Double?

    public init(tokens: Int? = nil, usd: Double? = nil, usdPerMillion: Double? = nil) {
        self.tokens = tokens
        self.usd = usd
        self.usdPerMillion = usdPerMillion
    }

    public func validate() throws {
        guard tokens.map({ $0 > 0 }) ?? true,
              [usd, usdPerMillion].compactMap({ $0 }).allSatisfy({ $0.isFinite && $0 >= 0.000001 && $0 <= 1e9 }),
              usd == nil || usdPerMillion != nil else { throw FleetBudgetError.invalid }
    }
}

public enum FleetBudgetError: LocalizedError {
    case invalid, paused
    public var errorDescription: String? {
        switch self {
        case .invalid: return String(localized: "预算须为正数。设置费用上限时，请填写每百万 Token 的估算单价。")
        case .paused: return String(localized: "已达预算，暂停新请求。请调整预算后继续。")
        }
    }
}

public struct FleetUsage: Codable, Equatable, Sendable {
    public let tokens: Int
    public let estimated: Bool
    public let reportedUSD: Double?

    public init(tokens: Int?, bytes: Int, reportedUSD: Double? = nil) {
        if let tokens, (1...1_000_000_000_000).contains(tokens) {
            self.tokens = tokens
            estimated = false
        } else {
            // Approximate only visible input and output when the provider omits usage.
            self.tokens = max(1, (bytes + 2) / 3)
            estimated = true
        }
        self.reportedUSD = reportedUSD.flatMap { (0...1e9).contains($0) ? $0 : nil }
    }

    static func parse(_ json: AgentJSON, cost: Double? = nil) -> FleetUsage? {
        func count(_ key: String) -> Int {
            guard let n = json[key] as? Int, (0...1_000_000_000_000).contains(n) else { return 0 }
            return n
        }
        var n = max(count("totalTokens"), count("total_tokens"))
        if n == 0 {
            n = count("input_tokens") + count("output_tokens") + count("cache_creation_input_tokens") + count("cache_read_input_tokens")
        }
        guard n > 0, n <= 1_000_000_000_000 else { return nil }
        return FleetUsage(tokens: n, bytes: 0, reportedUSD: cost)
    }
}

public struct FleetSpend: Codable, Equatable, Sendable {
    public private(set) var tokens = 0
    public private(set) var estimatedTokens = 0
    public private(set) var unpricedTokens = 0
    public private(set) var reportedUSD = 0.0
    public private(set) var estimatedUSD = 0.0
    public private(set) var usd = 0.0
    public private(set) var requests = 0

    mutating func add(_ usage: FleetUsage, rate: Double?) {
        requests += 1
        tokens += usage.tokens
        if usage.estimated { estimatedTokens += usage.tokens }
        if let cost = usage.reportedUSD { reportedUSD += cost }
        else if let rate { estimatedUSD += Double(usage.tokens) * rate / 1e6 }
        else { unpricedTokens += usage.tokens }
        usd = ((reportedUSD + estimatedUSD) * 1e9).rounded() / 1e9
    }
}

public struct FleetMeter: Codable, Equatable, Sendable {
    public let budget: FleetBudget
    public private(set) var total = FleetSpend()
    public private(set) var planning = FleetSpend()
    public private(set) var workers: [String: FleetSpend] = [:]
    public private(set) var reviews: [String: FleetSpend] = [:]
    public private(set) var paused = false

    public init(plan: FleetPlan) {
        budget = plan.budget ?? FleetBudget()
        if let usage = plan.planningUsage { add(usage, worker: nil) }
    }

    mutating func add(_ usage: FleetUsage, worker: String?, review: Bool = false) {
        total.add(usage, rate: budget.usdPerMillion)
        if let worker {
            if review { reviews[worker, default: FleetSpend()].add(usage, rate: budget.usdPerMillion) }
            else { workers[worker, default: FleetSpend()].add(usage, rate: budget.usdPerMillion) }
        } else { planning.add(usage, rate: budget.usdPerMillion) }
        paused = budget.tokens.map { total.tokens >= $0 } == true || budget.usd.map { total.usd >= $0 } == true
    }
}

extension ToolulaDatabase {
    /// Upsert a turn snapshot rather than adding streamed or replayed totals twice.
    func meterUsage(_ usage: FleetUsage, worker: String, key: String, review: Bool = false) throws {
        let payload = String(decoding: try JSONEncoder().encode(usage), as: UTF8.self)
        try db.run("""
            INSERT INTO fleet_usage(worker_id,request_id,review,payload) VALUES(?,?,?,?)
            ON CONFLICT(worker_id,request_id,review) DO UPDATE SET payload=excluded.payload
            """, [.text(worker), .text(key), .int(review ? 1 : 0), .text(payload)])
    }

    public func fleetMeter(_ plan: FleetPlan) throws -> FleetMeter {
        try plan.budget?.validate()
        var meter = FleetMeter(plan: plan)
        for row in try db.query("""
            SELECT u.* FROM fleet_workers w JOIN fleet_usage u ON u.worker_id=w.id WHERE w.run_id=?
            """, [.text(plan.id)]) {
            let usage = try JSONDecoder().decode(FleetUsage.self, from: Data((row.string("payload") ?? "").utf8))
            meter.add(usage, worker: row.string("worker_id"), review: row.bool("review"))
        }
        return meter
    }

    func pausedFleet(worker: String) throws -> Bool {
        guard let id = try db.query("SELECT run_id FROM fleet_workers WHERE id=?", [.text(worker)]).first?.string("run_id"),
              let plan = try fleetPlan(runId: id), plan.budget != nil else { return false }
        return try fleetMeter(plan).paused
    }

    public func setBudget(_ budget: FleetBudget, for plan: FleetPlan) throws {
        try budget.validate()
        try db.transaction {
            guard try fleetPlan(runId: plan.id) == plan else { throw FleetPlanError.stale }
            var updated = plan
            updated.budget = budget
            let payload = String(decoding: try JSONEncoder().encode(updated), as: UTF8.self)
            try db.run("UPDATE fleet_plans SET payload=? WHERE run_id=?", [.text(payload), .text(plan.id)])
            if try !fleetMeter(updated).paused { try scheduleReady(updated) }
        }
    }
}
