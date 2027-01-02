import CryptoKit
import SwiftUI
import ToolulaCore
import UniformTypeIdentifiers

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
            job = job.settings
            let weekdays = job.weekdays.sorted()
            job.weekdays = []
            bytes = try encoder.encode(job) + encoder.encode(weekdays)
        }
        return Data(SHA256.hash(data: bytes)).base64EncodedString()
    }

    /// The rest of the task, and copies of the files that go with it, where this member can read them.
    func pack(_ step: TeamWorkflow.Step, db: ToolulaDatabase) throws -> String {
        let files = WorkflowFiles(db)
        switch self {
        case .job(let job): return try files.pack(step, for: job, folder: Positions(store: db).folder(job))
        case .bot(let bot): return bot.inBackground ? try files.pack(step) : files.packText(step)
        }
    }
}

@MainActor
final class WorkflowCenter: ObservableObject {
    static let shared = WorkflowCenter()
    @Published private(set) var runs: [TeamWorkflow] = []
    @Published private(set) var templates: [WorkflowTemplate] = []
    @Published var problem: String?
    var waiting: [TeamWorkflow] { runs.filter(\.state.needsOwner) }
    private var clock: Task<Void, Never>?
    /// At most one check for each step. They can start over after a restart, because they change nothing.
    private var checks: [UUID: Task<Void, Never>] = [:]

    func start() {
        guard clock == nil else { return }
        clock = Task {
            while !Task.isCancelled {
                tick()
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    /// What is known before the first tick, so that changes in that tick are announced.
    func prime() {
        guard let db = CoreBridge.shared.database else { return }
        runs = (try? WorkflowStore(db).list()) ?? []
    }

    /// Ends running checks without a verdict. Whoever goes on with the workflow starts them again.
    func suspend() async {
        stopChecks()
        for check in checks.values { await check.value }
    }

    /// For the moment the app quits, when nothing can be awaited. Tests that run are killed within a second.
    func stopChecks() {
        clock?.cancel()
        WorkflowChecker.leaving = true
        for check in checks.values { check.cancel() }
        WorkflowChecker.waitForTests()
    }

    func launch(_ goal: String, steps: [TeamStep], roster: [TeamMember]) throws {
        guard let db = CoreBridge.shared.database else { throw AgentRunError.wrongSession }
        var run = try TeamWorkflow(goal: goal, steps: steps, roster: roster, model: ModelManager.shared.chatModel)
        try WorkflowStore(db).save(&run)
        tick()
    }

    /// One task from a conversation. The result comes back to the owner for review.
    func hand(_ text: String, proposal: String? = nil, to member: TeamMember) throws -> UUID {
        guard let db = CoreBridge.shared.database else { throw AgentRunError.wrongSession }
        let roster = TeamMember.roster(try Positions(store: db).all(), try db.listBots())
        guard let current = roster.first(where: { $0.id == member.id }) else { throw TeamDispatchError(reason: String(localized: "这个成员已停用或不在团队里。")) }
        var run = try current.assignment(text, proposal: proposal)
        try WorkflowStore(db).save(&run)
        tick()
        return run.id
    }

    /// Returns what went wrong.
    func keep(_ template: WorkflowTemplate) -> String? {
        guard let db = CoreBridge.shared.database else { return String(localized: "保存失败") }
        var template = template
        do { try WorkflowTemplates(db).save(&template) } catch { return String(localized: "保存失败") }
        tick()
        return nil
    }

    func remove(_ template: WorkflowTemplate) {
        guard let db = CoreBridge.shared.database else { return }
        do { try WorkflowTemplates(db).delete(template.id) } catch { problem = error.localizedDescription }
        tick()
    }

    func start(_ template: WorkflowTemplate) -> Bool {
        guard let db = CoreBridge.shared.database else { return false }
        var template = template
        do {
            try WorkflowTemplates(db).start(&template, db)
            tick()
            return true
        } catch {
            template.problem = String(localized: "没能启动。请检查成员和步骤。")
            _ = keep(template)
            return false
        }
    }

    func change(_ run: TeamWorkflow, _ edit: (inout TeamWorkflow) throws -> Void) {
        guard let db = CoreBridge.shared.database else { return }
        do {
            var next = run
            try edit(&next)
            try WorkflowStore(db).save(&next)
            tick()
        } catch { problem = error.localizedDescription }
    }

    func tick() {
        guard let db = CoreBridge.shared.database else { return }
        do {
            let store = try WorkflowStore(db), saved = try WorkflowTemplates(db)
            let chat = BotOrchestrator.shared.chatStore
            // Times belong to the app. The background process only finishes what has begun.
            if chat != nil, !Presence.held(.keeper), try !db.autonomyPaused() {
                for (name, problem) in try saved.startDue(db) { Notifier.send(title: name, body: problem ?? String(localized: "工作流已按时启动。")) }
            }
            let plans = try saved.list()
            if templates != plans { templates = plans }
            let active = try store.list(activeOnly: true)
            // While the background process hands over, only look.
            if !active.isEmpty, try !db.autonomyPaused(), WorkflowKeeper.active || chat != nil && !Presence.held(.keeper) {
                for var flow in active {
                    do {
                        try advance(&flow, db: db, store: store, chat: chat)
                    } catch { problem = error.localizedDescription }
                }
            }
            let updated = try store.list()
            if runs != updated {
                announce(updated)
                runs = updated
            }
        } catch { problem = error.localizedDescription }
    }

    /// Only changes seen while the app runs. What already waited is listed under requests.
    private func announce(_ updated: [TeamWorkflow]) {
        for flow in updated {
            guard let old = runs.first(where: { $0.id == flow.id }), old.state != flow.state || old.current.id != flow.current.id else { continue }
            switch flow.state {
            case .waiting, .reviewing: Notifier.send(title: flow.goal, body: String(localized: "有工作流等待你决定。"))
            case .completed, .failed, .unmatched: Notifier.send(title: flow.goal, body: String(localized: "工作流已结束，请查看结果。"))
            default: break
            }
        }
    }

    private func advance(_ flow: inout TeamWorkflow, db: ToolulaDatabase, store: WorkflowStore, chat: ChatStore?) throws {
        for id in flow.steps.map(\.id) where !flow.state.terminal {
            guard let step = flow.steps.first(where: { $0.id == id }) else { continue }
            try advance(step, &flow, db: db, store: store, chat: chat)
        }
    }

    private func advance(_ step: TeamWorkflow.Step, _ flow: inout TeamWorkflow, db: ToolulaDatabase, store: WorkflowStore, chat: ChatStore?) throws {
        switch step.phase {
        case .ready:
            guard flow.mayBegin(step.id) else { return }
            let roster = TeamMember.roster(try Positions(store: db).all(), try db.listBots())
            guard let member = roster.first(where: { $0.id == step.member }),
                  try member.configuration() == step.configuration else {
                flow.fail(String(localized: "成员设置已变更，请重新规划。"))
                try store.save(&flow)
                return
            }
            // Left for the app, which has the chat or terminal this Bot works in.
            guard chat != nil || WorkflowKeeper.reaches(member) else { return }
            try flow.begin(step.id)
            try store.save(&flow)
            do {
                let receipt = try chat.map { try member.dispatch(step.task, detail: member.pack(step, db: db), workflow: true, chat: $0) } ?? WorkflowKeeper.dispatch(step, to: member, db: db)
                try flow.accepted(receipt, step.id)
            }
            catch { flow.fail(error.localizedDescription) }
        case .running:
            guard let result = try Self.result(step, db: db) else { return }
            if result.ok { try flow.finish(result.text, step.id, files: Self.files(step, db: db)) }
            else { try flow.stumble(result.text, step.id) }
            try store.save(&flow)
            if let next = flow.steps.first(where: { $0.id == step.id }), next.phase == .checking { check(next, of: flow.id, db: db) }
            return
        case .checking:
            check(step, of: flow.id, db: db)
            return
        default: return
        }
        try store.save(&flow)
    }

    private func check(_ step: TeamWorkflow.Step, of flow: UUID, db: ToolulaDatabase) {
        guard checks[step.id] == nil else { return }
        checks[step.id] = Task {
            defer { checks[step.id] = nil }
            do {
                guard let outcome = try await WorkflowChecker.run(step, of: flow, db: db) else { return }
                let store = try WorkflowStore(db)
                // The owner may have stopped the workflow in the meantime.
                guard var fresh = try store.list(activeOnly: true).first(where: { $0.id == flow }),
                      fresh.steps.contains(where: { $0.id == step.id && $0.phase == .checking && $0.receipt == step.receipt }) else { return }
                try fresh.judge(step.id, outcome)
                try store.save(&fresh)
                tick()
            } catch { problem = error.localizedDescription }
        }
    }

    private static func files(_ step: TeamWorkflow.Step, db: ToolulaDatabase) -> [TeamWorkflow.File] {
        guard let receipt = step.receipt else { return [] }
        let key = Int64(receipt).flatMap { step.member.hasPrefix("task-") ? WorkflowFiles.key(task: $0) : nil } ?? WorkflowFiles.key(run: receipt)
        return WorkflowFiles(db).files(key)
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
    var again: ((TeamWorkflow) -> Void)?
    @ObservedObject private var center = WorkflowCenter.shared

    /// What waits for the owner comes first.
    static func ordered(_ runs: [TeamWorkflow]) -> [TeamWorkflow] { runs.filter(\.state.needsOwner) + runs.filter { !$0.state.needsOwner } }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                if let problem = center.problem { Text(verbatim: problem).foregroundStyle(PelorusTheme.amber) }
                if center.runs.isEmpty { Text("暂无工作流") }
                else {
                    Button { PhoneShare.shared.scope = .all; WindowOpener.open?(id: "remote") } label: { Label("在手机上批准和验收…", systemImage: "iphone") }
                        .buttonStyle(.studioSoft)
                }
                ForEach(Self.ordered(center.runs)) { WorkflowCard(run: $0, again: again) }
            }.padding(2)
        }.onAppear { center.tick() }
    }
}

struct WorkflowCard: View {
    let run: TeamWorkflow
    var again: ((TeamWorkflow) -> Void)?
    @ObservedObject private var center = WorkflowCenter.shared

    static func status(_ state: TeamWorkflow.State) -> LocalizedStringKey {
        switch state {
        case .ready: "准备中"
        case .waiting: "待确认"
        case .sending: "提交状态待核对，不会自动重发"
        case .running: "等待结果"
        case .checking: "正在验收"
        case .reviewing: "等你验收"
        case .failed: "失败"
        case .unmatched: "上一步结果不符合条件"
        case .completed: "已完成"
        case .stopped: "已停止"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(verbatim: run.goal).font(.headline)
                Spacer()
                Text(Self.status(run.state)).foregroundStyle(run.state.needsOwner ? PelorusTheme.amber : PelorusTheme.accent)
            }
            ForEach(run.steps) { step in
                WorkflowStepRow(run: run, step: step)
            }
            if let issue = run.issue { Text(verbatim: issue).foregroundStyle(PelorusTheme.amber) }
            if !run.state.terminal {
                Button("停止后续步骤") { center.change(run) { $0.stop() } }.buttonStyle(.studioSoft)
            } else if let again {
                Button("再来一次") { again(run) }.buttonStyle(.studioSoft)
            }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(14).pelorusCard()
    }
}

private struct WorkflowStepRow: View {
    let run: TeamWorkflow
    let step: TeamWorkflow.Step
    @ObservedObject private var center = WorkflowCenter.shared
    @State private var reason = ""

    private var active: Bool { !run.state.terminal }
    private var icon: String {
        switch step.phase {
        case .done: "checkmark.circle.fill"
        case .blocked: "circle"
        case .skipped: "minus.circle"
        case .waiting, .reviewing: "hand.raised.circle.fill"
        default: "arrow.right.circle.fill"
        }
    }

    var body: some View {
        HStack(alignment: .top) {
            Image(systemName: icon).foregroundStyle(active && [.waiting, .reviewing].contains(step.phase) ? PelorusTheme.amber : PelorusTheme.subtle)
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: "\(number(step.id)). " + step.name + " · " + step.task)
                if let brief = step.brief { DisclosureGroup("完整要求") { text(brief) } }
                if step.phase == .skipped { Text("条件不符，已跳过").font(.caption).foregroundStyle(.secondary) }
                else if step.phase == .blocked { Text("等第 \(step.after.map { "\(number($0))" }.formatted(.list(type: .and, width: .narrow))) 步").font(.caption).foregroundStyle(.secondary) }
                if let receipt = step.receipt { Text(verbatim: "#" + receipt).font(.caption).foregroundStyle(.secondary) }
                if step.attempt > 1 { Text("第 \(step.attempt) 次尝试").font(.caption).foregroundStyle(.secondary) }
                if step.phase == .done, let verdict = step.verdict { DisclosureGroup("验收记录") { text(verdict) } }
                if let result = step.result, !result.isEmpty, step.phase != .reviewing { DisclosureGroup("成果") { MarkdownText(text: result).frame(maxWidth: .infinity, alignment: .leading) } }
                if step.phase != .reviewing { files(step.files) }
                if active, step.phase == .waiting { approval }
                if active, step.phase == .reviewing { review }
            }
        }
    }

    private func number(_ id: UUID) -> Int { (run.steps.firstIndex { $0.id == id } ?? 0) + 1 }

    private func text(_ value: String) -> some View {
        Text(verbatim: value).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Members answer in Markdown. What the owner wrote is shown as it is.
    private func quote(_ title: LocalizedStringKey, _ value: String, answer: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            if answer { MarkdownText(text: value).frame(maxWidth: .infinity, alignment: .leading) } else { text(value) }
        }.padding(10).background(PelorusTheme.canvas, in: RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder private func files(_ files: [TeamWorkflow.File]?) -> some View {
        ForEach(files ?? [], id: \.self) { WorkflowFileRow(file: $0) }
    }

    @ViewBuilder private var approval: some View {
        if let feedback = step.feedback { quote("退回原因，会一起发给成员", feedback) }
        if let input = step.input { quote("上一步的结果，会一起发给成员", input, answer: true) }
        if let handed = step.inputFiles {
            Text("前面的文件，会一起交给成员").font(.caption).foregroundStyle(.secondary)
            files(handed)
        }
        HStack {
            Button("拒绝") { center.change(run) { try $0.decide(step.id, allow: false) } }.buttonStyle(.studioSoft)
            Button("批准此步骤") { center.change(run) { try $0.decide(step.id, allow: true) } }.buttonStyle(.pelorusPrimary)
        }
    }

    @ViewBuilder private var review: some View {
        if !step.check.criteria.isEmpty { quote("怎样才算完成", step.check.criteria) }
        if step.failed { quote("没做成", step.verdict ?? "") } else { finished }
        TextField("要改什么？退回时会发给成员", text: $reason, axis: .vertical).lineLimit(1...4).studioField()
        HStack {
            if step.check.automatic, !step.failed { Button("重新检查") { center.change(run) { try $0.recheck(step.id) } } }
            Button(step.failed ? "再试一次" : "退回重做") {
                center.change(run) { try $0.sendBack(step.id, reason: reason.isEmpty ? step.verdict ?? "" : reason) }
                reason = ""
            }.disabled(!step.failed && reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            if !step.failed { Button("通过") { center.change(run) { try $0.accept(step.id) } }.buttonStyle(.pelorusPrimary) }
        }.buttonStyle(.studioSoft)
    }

    @ViewBuilder private var finished: some View {
        if step.result?.isEmpty == false || step.files == nil {
            quote("成果", step.result?.isEmpty == false ? step.result! : String(localized: "成员没有写明结果。"), answer: true)
        }
        files(step.files)
        if let verdict = step.verdict { quote("验收记录", verdict) }
    }
}

/// Shows the copy in Finder. Files made by a member are never opened from here.
private struct WorkflowFileRow: View {
    let file: TeamWorkflow.File

    var body: some View {
        Button { NSWorkspace.shared.activateFileViewerSelecting([WorkflowFiles(CoreBridge.shared.layout).url(file)]) } label: {
            HStack(spacing: 8) {
                Image(nsImage: NSWorkspace.shared.icon(for: UTType(filenameExtension: (file.name as NSString).pathExtension) ?? .data))
                    .resizable().frame(width: 20, height: 20)
                Text(verbatim: file.name).lineLimit(1).truncationMode(.middle)
                Text(verbatim: file.size.formatted(.byteCount(style: .file))).font(.caption).foregroundStyle(.secondary)
            }.contentShape(Rectangle())
        }.buttonStyle(.plain).help("在访达中显示")
    }
}
