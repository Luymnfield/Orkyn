import CryptoKit
import SwiftUI
import ToolulaCore

extension TeamMember {
    /// Detect changes to permissions, prompt or destination. Do not retain a copy of the Bot journal.
    func configuration() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let bytes: Data
        switch self {
        case .bot(var bot):
            bot.memoryJournal = ""
            bot.lastRunAt = nil
            bot.lastHeartbeatAt = nil
            bot.nextRunAt = nil
            bot.updatedAt = bot.createdAt
            bytes = try encoder.encode(bot)
        case .job(var job):
            // Set iteration order changes when the same SQLite value is decoded again.
            // Encode weekdays separately so real schedule edits still invalidate the plan.
            let weekdays = job.weekdays.sorted()
            job.weekdays = []
            bytes = try encoder.encode(job) + encoder.encode(weekdays)
        }
        return Data(SHA256.hash(data: bytes)).base64EncodedString()
    }
}

@MainActor
final class WorkflowCenter: ObservableObject {
    static let shared = WorkflowCenter()
    @Published private(set) var runs: [TeamWorkflow] = []
    @Published var problem: String?
    private var clock: Task<Void, Never>?

    func start() {
        guard clock == nil else { return }
        clock = Task {
            while !Task.isCancelled {
                tick()
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    func launch(_ goal: String, steps: [TeamStep], roster: [TeamMember]) throws {
        guard TeamProposal.valid(steps, roster: roster), let db = CoreBridge.shared.database,
              steps.allSatisfy({ $0.receipt == nil }) else { throw AgentRunError.wrongSession }
        let items = try steps.enumerated().map { i, step in
            guard let m = roster.first(where: { $0.id == step.member }) else { throw AgentRunError.wrongSession }
            return TeamWorkflow.Step(member: m.id, name: m.name, task: step.task, configuration: try m.configuration(),
                                     approval: step.approval, condition: i == 0 ? "" : step.condition)
        }
        var run = try TeamWorkflow(goal: goal.isEmpty ? items[0].task : goal, steps: items)
        try WorkflowStore(db).save(&run)
        tick()
    }

    func change(_ run: TeamWorkflow, allow: Bool?) {
        guard let db = CoreBridge.shared.database else { return }
        do {
            var next = run
            if let allow { try next.decide(run.current.id, allow: allow) }
            else { next.stop() }
            try WorkflowStore(db).save(&next)
            tick()
        } catch { problem = error.localizedDescription }
    }

    func tick() {
        guard let db = CoreBridge.shared.database else { return }
        do {
            let store = try WorkflowStore(db)
            let active = try store.list(activeOnly: true)
            if !active.isEmpty, try !db.autonomyPaused(), let chat = BotOrchestrator.shared.chatStore {
                for var flow in active {
                    do {
                        try advance(&flow, db: db, store: store, chat: chat)
                    } catch { problem = error.localizedDescription }
                }
            }
            let updated = try store.list()
            if runs != updated { runs = updated }
        } catch { problem = error.localizedDescription }
    }

    private func advance(_ flow: inout TeamWorkflow, db: ToolulaDatabase, store: WorkflowStore, chat: ChatStore) throws {
        let step = flow.current
        switch flow.state {
        case .ready:
            let roster = TeamMember.roster(try Positions(store: db).all(), try db.listBots())
            guard let member = roster.first(where: { $0.id == step.member }),
                  try member.configuration() == step.configuration else {
                flow.fail(String(localized: "成员设置已变更，请重新规划。"))
                try store.save(&flow)
                return
            }
            try flow.begin()
            try store.save(&flow)
            do { try flow.accepted(member.dispatch(step.task, chat: chat)) }
            catch { flow.fail(error.localizedDescription) }
        case .running:
            if let result = try Self.result(step, db: db) {
                if result.ok { try flow.finish(result.text) }
                else { flow.fail(result.text) }
            } else { return }
        default: return
        }
        try store.save(&flow)
    }

    static func result(_ step: TeamWorkflow.Step, db: ToolulaDatabase) throws -> (ok: Bool, text: String)? {
        let missing = String(localized: "找不到原任务，请核对执行记录。")
        guard let receipt = step.receipt else { return (false, missing) }
        if step.member.hasPrefix("bot-") {
            guard let run = try db.botRun(id: receipt), "bot-" + run.botId == step.member else { return (false, missing) }
            switch run.status {
            case .queued, .running, .needsUser: return nil
            case .completed: return (true, run.summary)
            case .failed, .cancelled: return (false, run.summary)
            }
        }
        guard let key = Int64(receipt), step.member.hasPrefix("task-"),
              let row = try db.db.query("SELECT status,result FROM position_tasks WHERE id=? AND position_id=?",
                                        [.int(key), .text(String(step.member.dropFirst(5)))]).first else { return (false, missing) }
        switch row.string("status") {
        case "todo", "doing": return nil
        case "done": return (true, row.string("result") ?? "")
        default: return (false, String(localized: "任务已取消"))
        }
    }
}

struct WorkflowList: View {
    @ObservedObject private var center = WorkflowCenter.shared
    private func status(_ state: TeamWorkflow.State) -> LocalizedStringKey {
        switch state {
        case .ready: "准备中"
        case .waiting: "待确认"
        case .sending: "提交状态待核对，不会自动重发"
        case .running: "等待结果"
        case .failed: "失败"
        case .unmatched: "上一步结果不符合条件"
        case .completed: "已完成"
        case .stopped: "已停止"
        }
    }
    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                if let problem = center.problem { Text(verbatim: problem).foregroundStyle(PelorusTheme.amber) }
                if center.runs.isEmpty { Text("暂无工作流") }
                ForEach(center.runs) { run in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(verbatim: run.goal).font(.headline)
                            Spacer()
                            Text(status(run.state)).foregroundStyle(PelorusTheme.accent)
                        }
                        ForEach(run.steps) { step in
                            HStack(alignment: .top) {
                                Image(systemName: step.result != nil ? "checkmark.circle.fill" : step.id == run.current.id ? "arrow.right.circle.fill" : "circle")
                                VStack(alignment: .leading) {
                                    Text(verbatim: step.name + " · " + step.task)
                                    if let receipt = step.receipt { Text(verbatim: "#" + receipt).font(.caption).foregroundStyle(.secondary) }
                                    if let result = step.result, !result.isEmpty { DisclosureGroup("成果") { Text(verbatim: result).textSelection(.enabled) } }
                                }
                            }
                        }
                        if let issue = run.issue { Text(verbatim: issue).foregroundStyle(PelorusTheme.amber) }
                        if run.state == .waiting {
                            HStack {
                                Button("拒绝") { center.change(run, allow: false) }
                                Button("批准此步骤") { center.change(run, allow: true) }.buttonStyle(.pelorusPrimary)
                            }
                        } else if !run.state.terminal {
                            Button("停止后续步骤") { center.change(run, allow: nil) }.buttonStyle(.studioSoft)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(14).pelorusCard()
                }
            }.padding(2)
        }.onAppear { center.tick() }
    }
}
