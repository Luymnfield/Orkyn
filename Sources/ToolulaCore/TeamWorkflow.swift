import Foundation

/// State is committed before the side effect. Only the writer that wins the revision may dispatch.
public struct TeamWorkflow: Codable, Identifiable, Equatable, Sendable {
    public struct Step: Codable, Identifiable, Equatable, Sendable {
        public let id: UUID
        public let member, name, task, configuration: String
        public let approval: Bool
        public let condition: String
        public var receipt: String?
        public var result: String?
        public init(member: String, name: String, task: String, configuration: String, approval: Bool, condition: String) {
            self.id = UUID()
            self.member = member
            self.name = name
            self.task = task
            self.configuration = configuration
            self.approval = approval
            self.condition = condition.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    public enum State: String, Codable, Sendable {
        case ready, waiting, sending, running, completed, stopped, failed, unmatched
        public var terminal: Bool {
            switch self {
            case .completed, .stopped, .failed, .unmatched: true
            default: false
            }
        }
    }

    public let id: UUID
    public let goal: String
    public private(set) var steps: [Step]
    public private(set) var index: Int
    public private(set) var state: State
    public private(set) var issue: String?
    public private(set) var revision: Int64 = 0
    public var current: Step { steps[index] }

    public init(goal: String, steps: [Step]) throws {
        guard (1...12).contains(steps.count), steps.first?.condition.isEmpty == true,
              Set(steps.map(\.id)).count == steps.count else { throw AgentRunError.wrongSession }
        self.id = UUID()
        self.goal = goal
        self.steps = steps
        self.index = 0
        self.state = steps[0].approval ? .waiting : .ready
    }

    public mutating func decide(_ step: UUID, allow: Bool) throws {
        guard state == .waiting, current.id == step else { throw AgentRunError.wrongSession }
        state = allow ? .ready : .stopped
    }

    public mutating func stop() { if !state.terminal { state = .stopped } }

    public mutating func begin() throws {
        guard state == .ready else { throw AgentRunError.wrongSession }
        state = .sending
    }

    public mutating func accepted(_ receipt: String) throws {
        guard state == .sending, !receipt.isEmpty else { throw AgentRunError.wrongSession }
        steps[index].receipt = receipt
        state = .running
    }

    public mutating func fail(_ reason: String) {
        guard !state.terminal else { return }
        issue = String(reason.prefix(2000))
        state = .failed
    }

    public mutating func finish(_ result: String) throws {
        guard state == .running else { throw AgentRunError.wrongSession }
        steps[index].result = String(result.prefix(4000))
        guard index + 1 < steps.count else { state = .completed; return }
        index += 1
        if !current.condition.isEmpty && !result.localizedCaseInsensitiveContains(current.condition) {
            state = .unmatched
        } else { state = current.approval ? .waiting : .ready }
    }

    fileprivate mutating func bump() { revision += 1 }
}

public struct WorkflowStore {
    private let sql: SQLiteDB
    public init(_ db: ToolulaDatabase) throws {
        sql = db.db
        try sql.run("CREATE TABLE IF NOT EXISTS team_workflows(id TEXT PRIMARY KEY, rev INTEGER NOT NULL, data TEXT NOT NULL, active INTEGER NOT NULL)")
    }

    public func list(activeOnly: Bool = false) throws -> [TeamWorkflow] {
        let clause = activeOnly ? "WHERE active=1" : ""
        return try sql.query("SELECT data FROM team_workflows \(clause) ORDER BY rowid DESC").map {
            let flow = try JSONDecoder().decode(TeamWorkflow.self, from: Data(($0.string("data") ?? "").utf8))
            guard flow.steps.indices.contains(flow.index) else { throw AgentRunError.wrongSession }
            return flow
        }
    }

    public func save(_ flow: inout TeamWorkflow) throws {
        var next = flow
        next.bump()
        let data = String(decoding: try JSONEncoder().encode(next), as: UTF8.self)
        let args: [SQLValue] = [.int(next.revision), .text(data), .int(next.state.terminal ? 0 : 1), .text(next.id.uuidString)]
        if flow.revision == 0 {
            try sql.run("INSERT INTO team_workflows(rev,data,active,id) VALUES(?,?,?,?)", args)
        } else {
            guard try sql.run("UPDATE team_workflows SET rev=?,data=?,active=? WHERE id=? AND rev=?", args + [.int(flow.revision)]) == 1
            else { throw AgentRunError.wrongSession }
        }
        flow = next
    }
}
