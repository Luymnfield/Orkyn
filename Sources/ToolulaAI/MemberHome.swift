import SwiftUI
import ToolulaCore

/// How a member is set up, in one place and in plain words. Editing stays in the forms that check the values.
struct MemberSettings: View {
    let member: TeamMember
    let projects: [ProjectRecord]
    let edit: () -> Void
    let remember: () -> Void
    @ObservedObject private var skills = SkillStore.shared
    @ObservedObject private var memory = MemoryStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("设置", systemImage: "slider.horizontal.3").font(.headline)
                Spacer()
                Button("修改设置", action: edit).buttonStyle(.studioSoft)
            }
            Grid(alignment: .topLeading, horizontalSpacing: 18, verticalSpacing: 9) {
                switch member {
                case .job(let job): rows(job)
                case .bot(let bot): rows(bot)
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(18).pelorusCard()
    }

    private func name(_ key: LocalizedStringKey) -> some View {
        Text(key).foregroundStyle(PelorusTheme.subtle).gridColumnAlignment(.leading)
    }

    @ViewBuilder private func rows(_ job: Position) -> some View {
        GridRow { name("模型"); Text(verbatim: "Claude " + (job.model ?? "").capitalized) }
        GridRow {
            name("花费上限")
            Text("每班 \(job.shiftUSD.formatted(.currency(code: "USD")))，每月 \(job.monthUSD.formatted(.currency(code: "USD")))")
        }
        GridRow { name("负责项目"); Text(verbatim: job.projectPath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "—") }
        GridRow { name("可以做"); Text(verbatim: Self.abilities(job).joined(separator: " · ")) }
        if job.codes {
            GridRow { name("代码改动"); Text(Self.code(job)) }
            GridRow { name("测试命令"); Text(verbatim: job.testCommand.isEmpty ? "—" : job.testCommand).font(.callout.monospaced()) }
        }
        // Shifts keep to their own instructions. See `SharedKnowledge`.
        GridRow { name("记忆和技能"); Text("只用自己的岗位记忆，不读你的全局记忆和技能") }
        GridRow { name("对外发布"); Text(!job.publishes ? "不发布" : job.autonomous ? "检查后自动发布" : "每次都等你确认") }
    }

    @ViewBuilder private func rows(_ bot: BotRecord) -> some View {
        GridRow { name("模型"); Text(verbatim: bot.runner.displayName + (bot.modelId.isEmpty ? "" : " · " + TeamModel.name(bot.modelId))) }
        GridRow { name("负责项目"); Text(verbatim: projects.first { $0.id == bot.projectId }?.name ?? "—") }
        GridRow {
            name("工作区")
            switch bot.workspaceMode {
            case .mainCheckout: Text("直接在项目文件夹里改")
            case .boundWorktree: Text("固定的独立工作区")
            case .isolatedChildWorktree: Text("每次新建独立工作区")
            }
        }
        GridRow { name("开始和操作"); Text(bot.autoApprove ? "不用问你" : "先问你") }
        if [.claudeCode, .gemini].contains(bot.runner) {
            GridRow { name("项目文件"); Text(bot.editsFiles == true ? "可以改工作区里的文件" : "只能读，不能改") }
        }
        GridRow {
            name("长期记忆")
            HStack {
                // Orkyn's own assistant works in a chat of the app, which has its own switch.
                Text(memory.enabled && (bot.runner == .pelorusLocal || memory.forAgents == true) ? "会带上你的偏好" : "不带你的偏好")
                Button("查看 Bot 记忆", action: remember).buttonStyle(.link)
            }
        }
        GridRow {
            name("技能")
            if bot.runner == .pelorusLocal { Text("需要时会用已启用的技能") }
            else {
                let named = SkillMention.find(in: bot.preamble, names: skills.skills.filter(\.enabled).map(\.name)).map(\.name)
                if named.isEmpty { Text("没有。在说明里写 /技能名 就会用") } else { Text(verbatim: named.joined(separator: " · ")) }
            }
        }
        if bot.office == true { GridRow { name("可以做"); Text("读取邮件和日历，保存草稿") } }
    }

    static func abilities(_ job: Position) -> [String] {
        [(job.web, String(localized: "上网查资料")), (job.codes, String(localized: "改代码")), (job.publishes, String(localized: "写对外内容")),
         (job.makesMedia, String(localized: "做图和视频")), (job.answers, String(localized: "起草用户回复"))].filter(\.0).map(\.1)
    }

    static func code(_ job: Position) -> LocalizedStringKey {
        switch job.codeAutonomy {
        case .draft: "只提交到分支，由你开 PR"
        case .pullRequest: "自动开 PR，由你合并"
        case .autoMergeLowRisk: "低风险改动可自动合并"
        }
    }
}

/// Offers the owner's own corrections as memory. One click keeps or dismisses each.
struct MemberLessons: View {
    let member: TeamMember
    @State private var lessons: [MemberLesson] = []
    @State private var problem: String?
    @AppStorage("memberLessonsDismissed") private var dismissed = ""

    var body: some View {
        // A plain group would never appear while it is empty, and so never load.
        VStack(alignment: .leading, spacing: 12) {
            if !lessons.isEmpty || problem != nil {
                Label("要记住这些吗？", systemImage: "lightbulb").font(.headline)
                Text("你退回工作时说过这些话。记住后，它下次工作会先读到。").font(.callout).foregroundStyle(PelorusTheme.subtle)
                if let problem { Text(verbatim: problem).foregroundStyle(PelorusTheme.amber) }
                ForEach(lessons) { lesson in
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: lesson.text).textSelection(.enabled)
                            Text(verbatim: lesson.task).font(.caption).foregroundStyle(PelorusTheme.subtle).lineLimit(1)
                        }
                        Spacer()
                        Button("不用") { dismiss(lesson) }.buttonStyle(.studioSoft)
                        Button("记住") { keep(lesson) }.buttonStyle(.pelorusPrimary)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(lessons.isEmpty && problem == nil ? 0 : 18)
        .background { if !lessons.isEmpty || problem != nil { Color.clear.pelorusCard() } }
        .onAppear(perform: load)
    }

    private func load() {
        guard let db = CoreBridge.shared.database else { return }
        do { lessons = try WorkflowStore(db).lessons(for: member.id, known: member.remembered(db), dismissed: Set(dismissed.split(separator: " ").map(String.init))) }
        catch { problem = error.localizedDescription }
    }

    private func keep(_ lesson: MemberLesson) {
        guard let db = CoreBridge.shared.database else { return }
        do {
            try member.remember(lesson.text, db)
            problem = nil
            PositionCenter.shared.reload()
            load()
        } catch { problem = error.localizedDescription }
    }

    private func dismiss(_ lesson: MemberLesson) {
        dismissed = (dismissed.split(separator: " ").map(String.init) + [lesson.id]).suffix(500).joined(separator: " ")
        load()
    }
}

extension TeamMember {
    @MainActor func remembered(_ db: ToolulaDatabase) throws -> String {
        switch self {
        case .job(let job): try Positions(store: db).messages(job.id, limit: 1000).map(\.text).joined(separator: "\n")
        case .bot(let bot): try BotOrchestrator.shared.memory(for: bot).read(.memory).text
        }
    }

    /// A job reads the owner's messages first in every shift; a Bot reads its memory file before every task.
    @MainActor func remember(_ text: String, _ db: ToolulaDatabase) throws {
        switch self {
        case .job(let job): try Positions(store: db).tell(job.id, text)
        case .bot(let bot): try BotOrchestrator.shared.memory(for: bot).remember(text)
        }
    }
}
