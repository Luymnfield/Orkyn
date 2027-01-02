import SwiftUI
import ToolulaCore

/// A workflow to start again with one click, or by itself on chosen days.
struct WorkflowTemplate: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var goal: String
    var steps: [TeamStep]
    /// The model that checks work, as chosen when this was saved.
    var model: String
    /// Weekdays as in `Calendar`. Empty: only when the owner starts it.
    var days: Set<Int> = []
    var minute = 540
    /// Times before this moment do not count.
    var since = Date()
    /// The workflow it started last.
    var last: UUID?
    var problem: String?
    fileprivate(set) var revision = 0

    /// Today's time once it has passed. A Mac that slept starts late, but only on the same day.
    func due(_ now: Date = Date(), _ calendar: Calendar = .current) -> Date? {
        guard days.contains(calendar.component(.weekday, from: now)),
              let slot = calendar.date(bySettingHour: minute / 60, minute: minute % 60, second: 0, of: now) else { return nil }
        return slot <= now && slot > since ? slot : nil
    }

    /// The same plan with identities of its own, so that two runs never mix.
    func fresh() -> [TeamStep] {
        let ids = Dictionary(uniqueKeysWithValues: steps.map { ($0.id, UUID()) })
        return steps.map { old in
            var step = old
            step.id = ids[old.id] ?? UUID()
            if let after = old.after {
                let known = Set(after.compactMap { ids[$0] })
                // Steps it waited for were removed: it follows the one above, as in `waits`.
                step.after = known.isEmpty && !after.isEmpty ? nil : known
            }
            step.receipt = nil
            step.error = nil
            return step
        }
    }

    var schedule: String? { days.isEmpty ? nil : PlainTime.days(days) + " " + PlainTime.clock(minute) }
}

struct WorkflowTemplates {
    private let sql: SQLiteDB
    init(_ db: ToolulaDatabase) throws {
        sql = db.db
        try sql.run("CREATE TABLE IF NOT EXISTS workflow_templates(id TEXT PRIMARY KEY, rev INTEGER NOT NULL, data TEXT NOT NULL)")
    }

    func list() throws -> [WorkflowTemplate] {
        try sql.query("SELECT data FROM workflow_templates ORDER BY rowid").map {
            try JSONDecoder().decode(WorkflowTemplate.self, from: Data(($0.string("data") ?? "").utf8))
        }
    }

    /// Fails when it was changed elsewhere. That way one time starts one workflow.
    func save(_ template: inout WorkflowTemplate) throws {
        var next = template
        next.revision += 1
        let data = String(decoding: try JSONEncoder().encode(next), as: UTF8.self)
        let args: [SQLValue] = [.int(Int64(next.revision)), .text(data), .text(next.id.uuidString)]
        if template.revision == 0 { try sql.run("INSERT INTO workflow_templates(rev,data,id) VALUES(?,?,?)", args) }
        else {
            guard try sql.run("UPDATE workflow_templates SET rev=?,data=? WHERE id=? AND rev=?", args + [.int(Int64(template.revision))]) == 1
            else { throw AgentRunError.wrongSession }
        }
        template = next
    }

    func delete(_ id: UUID) throws { try sql.run("DELETE FROM workflow_templates WHERE id=?", [.text(id.uuidString)]) }

    /// Starts what is due. Returns news for the owner.
    func startDue(_ db: ToolulaDatabase, now: Date = Date()) throws -> [(name: String, problem: String?)] {
        var news: [(String, String?)] = []
        for var template in try list() {
            guard let slot = template.due(now) else { continue }
            let store = try WorkflowStore(db)
            let busy = try template.last.map { id in try store.list(activeOnly: true).contains { $0.id == id } } ?? false
            // First the note, then the start. After a crash in between it is missed once, but never runs twice.
            template.since = slot
            template.problem = busy ? String(localized: "上一次还没做完，所以这次没有启动。") : nil
            try save(&template)
            if !busy {
                do { try start(&template, db) } catch {
                    template.problem = String(localized: "没能启动。请检查成员和步骤。")
                    try save(&template)
                }
            }
            news.append((template.name, template.problem))
        }
        return news
    }

    func start(_ template: inout WorkflowTemplate, _ db: ToolulaDatabase) throws {
        let roster = TeamMember.roster(try Positions(store: db).all(), try db.listBots())
        var run = try TeamWorkflow(goal: template.goal, steps: template.fresh(), roster: roster, model: template.model)
        try WorkflowStore(db).save(&run)
        template.last = run.id
        template.problem = nil
        try save(&template)
    }
}

extension TeamWorkflow {
    init(goal: String, steps: [TeamStep], roster: [TeamMember], model: String) throws {
        guard TeamProposal.valid(steps, roster: roster), steps.allSatisfy({ $0.receipt == nil }) else { throw AgentRunError.wrongSession }
        let waits = steps.indices.map { TeamStep.waits($0, in: steps) }
        let items = try steps.enumerated().map { i, step in
            guard let m = roster.first(where: { $0.id == step.member }) else { throw AgentRunError.wrongSession }
            return Step(member: m.id, name: m.name, task: step.task, configuration: try m.configuration(),
                        approval: step.approval, condition: waits[i].isEmpty ? "" : step.condition,
                        check: try step.check(roster, model: model), handoff: !waits[i].isEmpty && step.handoff, id: step.id, after: waits[i],
                        brief: step.brief?.isEmpty == false ? step.brief : nil)
        }
        try self.init(goal: goal.isEmpty ? items[0].task : goal, steps: items)
    }
}

extension TeamStep {
    /// A step of an earlier workflow, as it was planned.
    init(_ step: TeamWorkflow.Step) {
        self.init(id: step.id, member: step.member, task: step.task, approval: step.approval, condition: step.condition,
                  criteria: step.check.criteria, checker: step.check.reviewer ?? (step.check.owner ? Self.owner : ""),
                  test: step.check.test, handoff: step.handoff, after: Set(step.after), brief: step.brief)
    }
}

/// Saved workflows above an empty plan.
struct WorkflowTemplateList: View {
    let open: (WorkflowTemplate) -> Void
    let started: () -> Void
    @ObservedObject private var center = WorkflowCenter.shared
    @State private var timing: WorkflowTemplate?
    @State private var deleting: WorkflowTemplate?

    var body: some View {
        if !center.templates.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("常用工作流").font(.headline)
                ForEach(center.templates) { row($0) }
            }
            .sheet(item: $timing) { WorkflowTemplateSheet(template: $0) }
            .confirmationDialog("删除这个常用工作流？", isPresented: Binding { deleting != nil } set: { if !$0 { deleting = nil } }, presenting: deleting) { template in
                Button("删除", role: .destructive) { center.remove(template) }
            } message: { _ in Text("已经启动的工作流不受影响。") }
        }
    }

    private func row(_ template: WorkflowTemplate) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: template.name).lineLimit(1)
                HStack(spacing: 6) {
                    Text("\(template.steps.count) 个步骤")
                    if let schedule = template.schedule { Label { Text(verbatim: schedule) } icon: { Image(systemName: "clock") } }
                }.font(.caption).foregroundStyle(.secondary)
                if let problem = template.problem { Text(verbatim: problem).font(.caption).foregroundStyle(PelorusTheme.amber) }
            }
            Spacer()
            Menu {
                Button("修改步骤") { open(template) }
                Button("名称和时间…") { timing = template }
                Divider()
                Button("删除…", role: .destructive) { deleting = template }
            } label: { Image(systemName: "ellipsis") }.menuIndicator(.hidden).fixedSize().accessibilityLabel(Text("更多"))
            Button("启动") { if center.start(template) { started() } }.buttonStyle(.studioSoft)
        }.padding(12).pelorusCard()
    }
}

struct WorkflowTemplateSheet: View {
    @State var template: WorkflowTemplate
    var saved: () -> Void = {}
    @Environment(\.dismiss) private var dismiss
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("常用工作流").font(TypeScale.title)
            TextField("名称", text: $template.name).studioField()
            Toggle("到时间自动启动", isOn: Binding { !template.days.isEmpty } set: { template.days = $0 ? [2, 3, 4, 5, 6] : [] })
            if !template.days.isEmpty {
                DayPills(days: $template.days)
                DatePicker("几点", selection: PlainTime.picker($template.minute), displayedComponents: .hourAndMinute).fixedSize()
                Text("到时间时 Orkyn 要开着；当天晚些打开会补上。需要你批准或验收的步骤仍会停下来等你。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let problem { Text(verbatim: problem).foregroundStyle(PelorusTheme.amber) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    // A time that has already passed today counts from tomorrow.
                    template.since = Date()
                    template.problem = nil
                    problem = WorkflowCenter.shared.keep(template)
                    if problem == nil { dismiss(); saved() }
                }.buttonStyle(.pelorusPrimary).disabled(template.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(22).frame(width: 460)
    }
}
