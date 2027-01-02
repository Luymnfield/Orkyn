#if TOOLULA_SELFTEST
import SwiftUI
import ToolulaCore

/// The plan form, a waiting workflow and both member pages, drawn without clicking. Needs `--team-fixture`.
@MainActor
enum TeamSelfTest {
    static func run(workbench: WorkbenchState, app: AppState, out: URL) async {
        guard let db = CoreBridge.shared.database, let chat = BotOrchestrator.shared.chatStore else { return }
        PositionCenter.shared.reload()
        BotOrchestrator.shared.reload()
        let roster = TeamMember.roster(PositionCenter.shared.positions, BotOrchestrator.shared.bots)
        guard roster.count >= 4 else { return }
        func shoot<V: View>(_ view: V, _ width: CGFloat, _ height: CGFloat, _ name: String) async {
            await ConversationSelfTest.picture(view.environmentObject(chat).environmentObject(app).frame(width: width, height: height).background(PelorusTheme.canvas),
                                               CGSize(width: width, height: height), out, name)
        }
        let first = TeamStep(member: roster[0].id, task: "写 1.9 的发布文案", criteria: "有标题、三个卖点和下载链接", checker: roster[2].id)
        let second = TeamStep(member: roster[1].id, task: "核对下载链接能打开", criteria: "列出每个链接的结果", checker: TeamStep.owner, after: [])
        let third = TeamStep(member: roster[3].id, task: "把文案整理成邮件草稿", handoff: true, after: [first.id, second.id])
        await shoot(TeamPlanner(steps: [first, second, third], height: 1180), 640, 1180, "planner")

        func step(_ i: Int, _ task: String, _ check: TeamWorkflow.Check = .init(), after: [UUID]? = nil) -> TeamWorkflow.Step {
            .init(member: roster[i].id, name: roster[i].name, task: task, configuration: "", approval: false, condition: "", check: check, after: after)
        }
        let a = step(0, first.task, .init(criteria: first.criteria, reviewer: roster[2].id, reviewerName: roster[2].name)), b = step(1, second.task, after: [])
        if var flow = try? TeamWorkflow(goal: "发布 1.9", steps: [a, b, step(3, third.task, after: [a.id, b.id])]) {
            for n in 1...3 {
                try? flow.begin(a.id); try? flow.accepted("\(40 + n)", a.id); try? flow.finish("标题：更快的照片整理", a.id)
                try? flow.judge(a.id, .failed("缺少下载链接，也只写了一个卖点。"))
            }
            try? flow.begin(b.id); try? flow.accepted("45", b.id)
            await shoot(WorkflowCard(run: flow).padding(16), 600, 560, "workflow")
        }
        let c = step(0, first.task, .init(owner: true))
        let d = TeamWorkflow.Step(member: roster[1].id, name: roster[1].name, task: third.task, configuration: "", approval: false, condition: "", check: .init(owner: true), handoff: true, after: [c.id])
        if var flow = try? TeamWorkflow(goal: "发布 1.9", steps: [c, d]) {
            let files = [("发布文案.md", 4_200), ("cover.png", 812_000), ("changes.patch", 18_300)].map { TeamWorkflow.File(name: $0.0, size: $0.1, sha: "", key: "task-41") }
            try? flow.begin(c.id); try? flow.accepted("41", c.id); try? flow.finish("标题：更快的照片整理", c.id, files: files)
            await shoot(WorkflowCard(run: flow).padding(16), 600, 520, "files-review")
            try? flow.accept(c.id)
            await shoot(WorkflowCard(run: flow).padding(16), 600, 480, "files-handover")
        }
        let member = roster[1]
        if let db = CoreBridge.shared.database,
           var run = try? member.assignment("核对 1.9 的下载链接", proposal: "1. 打开三个下载链接\n2. 记下文件大小和版本号\n3. 把打不开的列出来") {
            try? run.begin(); try? run.accepted("46"); try? run.finish("三个链接都能打开，版本号都是 1.9。")
            try? WorkflowStore(db).save(&run)
            WorkflowCenter.shared.tick()
            let history = MemberHistory(file: AppPaths.dataFile("member-chats.json"))
            try? history.update(member.id, adding: MemberTurn(question: "发布前要核对什么？", reply: "先核对三个下载链接，再看版本号。", model: "qwen"))
            try? history.update(member.id, adding: MemberTurn(question: run.goal, reply: "", model: "", workflow: run.id))
            await shoot(MemberChat(member: member), 580, 760, "member-chat")
        }
        for (name, days) in [("每周发布总结", Set([2])), ("整理用户反馈", [])] {
            _ = WorkflowCenter.shared.keep(WorkflowTemplate(name: name, goal: name, steps: [first, second, third], model: "", days: days))
        }
        await shoot(TeamPlanner(), 640, 590, "templates")
        await shoot(WorkflowTemplateSheet(template: WorkflowTemplate(name: "每周发布总结", goal: "", steps: [first], model: "", days: [2, 5])), 460, 330, "schedule")
        AgentUpdates.shared.check()
        for _ in 0..<100 where AgentUpdates.shared.checking { try? await Task.sleep(for: .milliseconds(150)) }
        await shoot(AgentInstallations().padding(16), 620, 620, "agents")
        if let job = PositionCenter.shared.positions.first, let bot = BotOrchestrator.shared.bots.first {
            if var flow = try? TeamWorkflow(goal: "g", steps: [step(0, first.task, .init(owner: true))]) {
                try? flow.begin(); try? flow.accepted("0"); try? flow.finish("draft")
                try? flow.sendBack(flow.current.id, reason: "标题短一点，不要用感叹号")
                flow.stop()
                try? WorkflowStore(db).save(&flow)
            }
            workbench.board = .member(.job(job.id))
            await shoot(TeamView(workbench: workbench), 900, 1150, "job")
            workbench.board = .member(.bot(bot.id))
            await shoot(TeamView(workbench: workbench), 900, 900, "bot")
            var tired = bot
            tired.scheduleKind = .interval
            try? db.upsertBot(tired)
            for n in 1...3 {
                let run = BotRunRecord(botId: bot.id, triggerReason: "interval", status: .failed, summary: "无法连接到邮箱",
                                       startedAt: Date(), finishedAt: Date().addingTimeInterval(Double(n)))
                try? db.upsertBotRun(run)
                _ = try? db.restAfterFailures(run)
            }
            BotOrchestrator.shared.reload()
            await shoot(TeamView(workbench: workbench), 900, 900, "resting")
        }
    }
}
#endif
