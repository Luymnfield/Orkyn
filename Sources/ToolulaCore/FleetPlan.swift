import Foundation

/// Only this proposal is decoded from the model. Identities, checkout, provider
/// and execution state are assigned locally and cannot come from its response.
public struct FleetProposal: Codable, Equatable, Sendable {
    public struct Assignment: Codable, Identifiable, Equatable, Sendable {
        public let id: Int
        public var role: String
        public var task: String
        public var acceptance: String
        public var dependsOn: [Int]
    }

    public var title: String
    public var tasks: [Assignment]
    public var suggestedTokens: Int?

    public static let instructions = """
    You are the planning lead for an engineering team. Analyze the goal and return only one JSON object.
    Use the user's language. Schema example (replace all values):
    {"title":"Short project title","tasks":[{"id":1,"role":"Core","task":"Define the storage interface and implement it","acceptance":"Round-trip tests pass","dependsOn":[]},{"id":2,"role":"Review","task":"Verify the storage interface and report risks","acceptance":"Tests run and failures documented","dependsOn":[1]}]}
    Include a top-level suggestedTokens positive integer estimating total input and output tokens for
    planning, execution and verification. This suggestion is advisory. Do not select prices or spending limits.
    Choose 1 to 6 concrete tasks proportional to the request. IDs are consecutive integers from 1.
    Cover all requested outcomes including verification. Define ownership, shared interfaces and measurable
    acceptance for each task. Independent tasks run in separate checkouts at the same commit, so avoid
    overlapping edits. Use dependsOn for necessary prerequisites only. Integration and review must depend
    on the relevant changes. Never create cycles. Do not select tools, models or paths to a checkout.
    """

    public static func parse(_ output: String) throws -> Self {
        guard output.utf8.count <= 65536 else { throw FleetPlanError.malformed }
        var text = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("```"), let newline = text.firstIndex(of: "\n"), text.hasSuffix("```"),
           ["```json", "```"].contains(text[..<newline].lowercased()) {
            text = String(text[newline...].dropLast(3))
        }
        guard let proposal = try? JSONDecoder().decode(Self.self, from: Data(text.utf8)) else {
            throw FleetPlanError.malformed
        }
        return try proposal.validated()
    }

    public func validated() throws -> Self {
        func clean(_ s: String, _ limit: Int) throws -> String {
            let value = s.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty, value.utf8.count <= limit, !value.contains("\0") else { throw FleetPlanError.malformed }
            return value
        }
        guard (1...6).contains(tasks.count) else { throw FleetPlanError.malformed }
        let ids = Set(1...tasks.count)
        guard Set(tasks.map(\.id)) == ids else { throw FleetPlanError.dependencies }
        let normalized = try tasks.map { item in
            let deps = Set(item.dependsOn)
            guard deps.isSubset(of: ids), !deps.contains(item.id), deps.count == item.dependsOn.count else {
                throw FleetPlanError.dependencies
            }
            return Assignment(id: item.id, role: try clean(item.role, 100), task: try clean(item.task, 4096),
                              acceptance: try clean(item.acceptance, 2048), dependsOn: deps.sorted())
        }
        let proposal = Self(title: try clean(title, 256), tasks: normalized.sorted { $0.id < $1.id },
                            suggestedTokens: suggestedTokens.flatMap { (1...1_000_000_000).contains($0) ? $0 : nil })
        guard proposal.waves.flatMap({ $0 }).count == tasks.count else { throw FleetPlanError.dependencies }
        return proposal
    }

    /// The editor can temporarily contain a cycle. Only show reachable steps.
    public var waves: [[Assignment]] {
        var result: [[Assignment]] = []
        var done: Set<Int> = []
        while true {
            let ready = tasks.filter { !done.contains($0.id) && $0.dependsOn.allSatisfy(done.contains) }
            if ready.isEmpty { return result }
            result.append(ready)
            done.formUnion(ready.map(\.id))
        }
    }
}

public enum FleetPlanError: LocalizedError {
    case malformed, dependencies, stale, unavailable, noGit, noReady, busy
    public var errorDescription: String? {
        switch self {
        case .malformed: return String(localized: "计划格式不完整。请提供 1 至 6 项任务，每项都需要角色、任务和验收标准。")
        case .dependencies: return String(localized: "请检查任务编号和依赖关系，避免缺失、重复或循环依赖。")
        case .stale: return String(localized: "计划已更新，请重新打开分配台。")
        case .unavailable: return String(localized: "请先安装并登录所选的命令行 Agent。")
        case .noGit: return String(localized: "请先选择有提交记录的 Git 工作区。")
        case .noReady: return String(localized: "请先检查并合并前置任务。")
        case .busy: return String(localized: "执行器仍在运行，请先停止任务。")
        }
    }
}

public struct FleetPlan: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let parentId: String
    public let goal: String
    public let model: String
    public var proposal: FleetProposal
    public var provider: NativeAgent
    // Older plans authorized only their first batch.
    public var checks: FleetCheckPolicy?
    public var budget: FleetBudget?
    public var planningUsage: FleetUsage?
    public var backup: NativeAgent?
    public var backups: [NativeAgent]?
    public var autoAdvance: Bool?
    public var automatic: Bool { autoAdvance == true }
    public static let maxBackups = 4

    public var backupChain: [NativeAgent] {
        let raw = backups ?? (backup.map { [$0] } ?? [])
        var seen = Set<NativeAgent>()
        return raw.filter { $0 != provider && seen.insert($0).inserted }
    }

    public mutating func setBackupChain(_ chain: [NativeAgent]) {
        var seen = Set<NativeAgent>()
        let normalized = chain.filter { $0 != provider && seen.insert($0).inserted }
        // Keep single-backup plans wire-compatible with callers that assign `backup` directly.
        backups = normalized.count > 1 ? normalized : nil
        backup = normalized.first
    }

    public init(parentId: String, goal: String, model: String, proposal: FleetProposal, provider: NativeAgent, autoAdvance: Bool? = nil) {
        id = "fleet_" + UUID().uuidString.lowercased()
        self.parentId = parentId
        self.goal = goal
        self.model = model
        self.proposal = proposal
        self.provider = provider
        self.autoAdvance = autoAdvance
    }

    public func workerId(_ index: Int) -> String { "wrk_\(id)_\(index)" }

    public func ready(_ workers: [FleetWorkerRecord]) -> [FleetProposal.Assignment] {
        let own = workers.filter { $0.runId == id }
        let started = Set(own.map(\.id))
        let merged = Set(own.filter { $0.status == .merged }.map(\.id))
        return proposal.tasks.filter { item in
            !started.contains(workerId(item.id)) && item.dependsOn.allSatisfy { merged.contains(workerId($0)) }
        }
    }

    func prompt(for item: FleetProposal.Assignment) -> String {
        let context = proposal.tasks.map { "#\($0.id) \($0.role) — \($0.task)" }.joined(separator: "\n")
        return """
        Assigned task #\(item.id) · \(item.role)
        \(item.task)

        Acceptance criteria
        \(item.acceptance)

        Project goal
        \(goal)

        Team responsibilities (context only)
        \(context)

        Work only on your assigned task in this checkout. Prerequisites are already merged.
        Verify the result and report changes, tests and remaining risks. Do not merge or push.
        """
    }
}
