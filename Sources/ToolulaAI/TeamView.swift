import SwiftUI
import ToolulaCore

/// Management stays in the existing boards. The overview keeps only the member's identity,
/// current work and the two actions that can be started without opening a settings page.
struct TeamView: View {
    @ObservedObject var workbench: WorkbenchState
    @ObservedObject private var center = PositionCenter.shared
    @ObservedObject private var bots = BotOrchestrator.shared
    @ObservedObject private var workflows = WorkflowCenter.shared
    @EnvironmentObject private var app: AppState
    @EnvironmentObject private var chat: ChatStore
    @State private var editing: Position?
    @State private var newBot = false
    @State private var editingBot: BotRecord?
    @State private var templates = false
    @State private var memory: BotRecord?
    @State private var library = false
    @State private var planning = false
    @State private var talking: TeamMember?
    @State private var composing: TeamRequest?
    private var selected: WorkbenchState.MemberID? {
        if case .member(let member) = workbench.board { return member }
        return nil
    }


    private var working: Int {
        center.working.count + Set(bots.runs.filter { $0.status == .running }.map(\.botId)).count
    }

    private var pending: Int {
        center.workItems.filter(\.review).count + bots.pendingRequests.count + bots.unpublishedReplies + workflows.waiting.count
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                if let problem = center.error ?? bots.lastError {
                    HStack {
                        Text(verbatim: problem).foregroundStyle(PelorusTheme.amber)
                        Spacer()
                        Button("关闭") { center.error = nil; bots.lastError = nil }
                    }
                }
                if case .job(let id) = selected, let job = center.positions.first(where: { $0.id == id }) {
                    jobDetail(job)
                } else if case .bot(let id) = selected, let bot = bots.bots.first(where: { $0.id == id }) {
                    botDetail(bot)
                } else {
                    header
                    jobs
                    botList
                }
            }
            .padding(28).frame(maxWidth: 1050).frame(maxWidth: .infinity)
        }
        .id(selected)
        .background(PelorusTheme.canvas)
        .sheet(item: $editing) { PositionEditor(position: $0, projects: workbench.projects, open: workbench.selectedWorktree) }
        .sheet(isPresented: $templates) {
            PodPickerSheet(bots: bots, projects: workbench.projects,
                           preferredProject: workbench.projects.first { $0.id == workbench.selectedWorktree?.projectId }) {
                newBot = true
            }
        }
        .sheet(isPresented: $newBot) {
            BotEditor(existing: nil, projects: workbench.projects, project: workbench.selectedWorktree?.projectId, model: ModelManager.shared.chatModel)
        }
        .sheet(item: $editingBot) { bot in
            BotEditor(existing: bot, projects: workbench.projects, project: nil, model: ModelManager.shared.chatModel)
        }
        .sheet(isPresented: $library) { TeamLibrary(owner: libraryOwner) }
        .sheet(isPresented: $planning) { TeamPlanner() }
        .sheet(item: $talking) { MemberChat(member: $0) }
        .sheet(item: $memory) { bot in BotMemorySheet(bot: bot) { memory = nil } }
        .sheet(item: $composing) { request in
            TeamComposer(request: request) { text, detail in submit(request, text: text, detail: detail) }
        }
        .task {
            bots.reload()
            while !Task.isCancelled {
                center.reload()
                try? await Task.sleep(for: .seconds(center.working.isEmpty ? 15 : 4))
            }
        }
    }

    private var libraryOwner: String {
        switch selected {
        case .job(let id): "task-" + id
        case .bot(let id): "bot-" + id
        default: ""
        }
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 6) {
                Text("AI 团队").font(TypeScale.display).accessibilityAddTraits(.isHeader)
                HStack {
                    Text("\(String(working)) 位成员正在工作").foregroundStyle(PelorusTheme.subtle)
                    if pending > 0 {
                        Button("\(String(pending)) 项待确认") { app.openTasks() }
                            .buttonStyle(.plain).foregroundStyle(PelorusTheme.amber)
                    }
                }.font(.callout)
            }
            Spacer()
            Button("团队资料") { library = true }.buttonStyle(.studioSoft)
            Button("AI 总管") { planning = true }.buttonStyle(.studioSoft)
            Menu {
                Button("新建岗位") { editing = Position(name: "", mission: "") }
                Button("新建 Bot") { newBot = true }
                Button("浏览 Bot 模板") { templates = true }
                Divider()
                Button("用市场部经理模板") { editing = .marketing(workbench) }
                Button("用工程师模板") { editing = .engineer(workbench) }
                Button("用客服模板") { editing = .support(workbench) }
            } label: { Label("新建成员", systemImage: "plus") }
                .menuStyle(.button).buttonStyle(.pelorusPrimary)
        }
    }

    private func heading(_ page: WorkbenchState.TeamPage, _ hint: LocalizedStringKey) -> some View {
        HStack(spacing: 10) {
            Button { app.openTeam(page) } label: {
                HStack(spacing: 5) {
                    Text(page.rawValue.locKey).font(TypeScale.title)
                    Image(systemName: "chevron.right").font(.caption)
                }
            }.buttonStyle(.plain)
            Text(hint).font(.callout).foregroundStyle(PelorusTheme.subtle)
        }
    }

    private var jobs: some View {
        VStack(alignment: .leading, spacing: 12) {
            let empty = center.positions.isEmpty
            heading(.positions, empty ? "从模板创建第一个岗位" : "按职责和排班工作")
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 248), spacing: 14)], spacing: 14) {
                if empty {
                    ForEach([Position.marketing(workbench), .engineer(workbench), .support(workbench)], id: \.name) { job in
                        Button { editing = job } label: {
                            VStack(alignment: .leading, spacing: 10) {
                                TeamPortrait(position: job)
                                Text(verbatim: job.name).font(.headline)
                                Text(verbatim: job.mission).lineLimit(2, reservesSpace: true).foregroundStyle(PelorusTheme.subtle)
                                Label("使用模板", systemImage: "plus").foregroundStyle(PelorusTheme.accentText)
                            }.frame(maxWidth: .infinity, alignment: .leading).padding(18).pelorusCard()
                        }.buttonStyle(.plain)
                    }
                } else {
                    ForEach(center.positions) { job in jobCard(job) }
                }
            }
        }
    }

    private func jobCard(_ job: Position) -> some View {
        let work = center.workItems.filter { $0.position.id == job.id }
        let latest = work.first(where: \.review) ?? work.first(where: { !$0.done }) ?? work.first
        return VStack(alignment: .leading, spacing: 14) {
            Button { select(job) } label: {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top) {
                        TeamPortrait(position: job)
                        Spacer()
                        jobStatus(job)
                    }
                    Text(verbatim: job.name).font(.headline).lineLimit(1)
                    Text(verbatim: String(job.mission.prefix(while: { !$0.isNewline }))).lineLimit(1).font(.callout).foregroundStyle(PelorusTheme.subtle)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain)
            FineRule()
            Button { manage(job) } label: {
                HStack {
                    Image(systemName: latest?.review == true ? "tray.full" : "checklist")
                    if let latest { Text(verbatim: latest.title) }
                    else if let next = job.next() { Text("下次上班 \(next.formatted(.dateTime.weekday().hour().minute()))") }
                    else { Text("没有排班") }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.caption)
                }.lineLimit(1).font(.callout).foregroundStyle(latest?.review == true ? PelorusTheme.amber : PelorusTheme.subtle)
            }.buttonStyle(.plain)
            jobActions(job)
        }.padding(17).pelorusCard()
    }

    private func jobStatus(_ job: Position) -> some View {
        let review = center.workItems.contains { $0.position.id == job.id && $0.review }
        let busy = center.working.contains(job.id) || center.starting.contains(job.id)
        return status(review ? "待确认" : busy ? "工作中" : job.active ? "空闲" : "没有排班", review: review, busy: busy)
    }

    private func jobActions(_ job: Position) -> some View {
        HStack {
            action("对话", "bubble.left", accent: true) { talking = .job(job) }
            action("分配任务", "plus") { composing = .task(job) }
        }
    }

    private func select(_ job: Position) {
        center.selected = job.id
        workbench.board = .member(.job(job.id))
    }

    private func manage(_ job: Position) {
        center.selected = job.id
        app.openTeam(.positions)
    }

    private var botList: some View {
        VStack(alignment: .leading, spacing: 12) {
            heading(.bots, "定时或按事件触发")
            VStack(spacing: 0) {
                if bots.bots.isEmpty {
                    HStack {
                        TeamMark(kind: .bot).frame(width: 20, height: 20)
                        Button("新建 Bot") { newBot = true }.buttonStyle(.studioSoft)
                        Spacer()
                        Button("浏览 Bot 模板") { templates = true }.buttonStyle(.plain)
                    }.padding(18)
                }
                ForEach(bots.bots) { bot in
                    if bot.id != bots.bots.first?.id { FineRule() }
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 18) {
                            botIdentity(bot).frame(minWidth: 270)
                            botActions(bot)
                        }
                        VStack(alignment: .leading, spacing: 12) { botIdentity(bot); botActions(bot) }
                    }.padding(16)
                }
            }.pelorusCard()
        }
    }

    private func botIdentity(_ bot: BotRecord) -> some View {
        let runs = bots.runs(for: bot.id)
        let busy = runs.contains { $0.status == .running }
        let review = runs.contains { $0.status == .needsUser } || bots.pendingRequests.contains { $0.botId == bot.id }
        return Button { workbench.board = .member(.bot(bot.id)) } label: {
            HStack(spacing: 12) {
                BotFace(bot: bot, size: 50)
                VStack(alignment: .leading, spacing: 5) {
                    Text(verbatim: bot.name).font(.headline)
                    Group {
                        if let member = PodMember.member(bot.species), member.local { Text(member.rhythm) }
                        else { Text(verbatim: Self.schedule(bot)) }
                    }.font(.callout).foregroundStyle(PelorusTheme.subtle)
                }.lineLimit(1)
                Spacer()
                status(review ? "待确认" : busy ? "工作中" : !bot.enabled ? "已暂停" : runs.contains { $0.status == .queued } ? "排队中" : "待命",
                       review: review, busy: busy)
            }.contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    static func schedule(_ bot: BotRecord) -> String {
        let triggers = Set(bot.connectors.filter { $0.enabled && !$0.isOutbound }.map { PlainTime.service($0.kind.rawValue) })
        var parts = triggers.sorted()
        if bot.scheduleKind != .manual || parts.isEmpty { parts.insert(PlainTime.schedule(bot), at: 0) }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private func botActions(_ bot: BotRecord) -> some View {
        if PodMember.member(bot.species)?.local == true {
            Button("管理 Bot") { app.openTeam(.bots) }.buttonStyle(.studioSoft)
        } else {
            HStack {
                action("对话", "bubble.left", accent: true) { talking = .bot(bot) }
                action("分配任务", "plus") { composing = .bot(bot) }.disabled(!bot.enabled)
            }.frame(width: 224)
        }
    }

    private func conversation(_ bot: BotRecord) -> Conversation? {
        let ids = Set(bots.runs(for: bot.id).compactMap(\.conversationId))
        return chat.conversations.first { ids.contains($0.id) }
    }

    private func action(_ title: LocalizedStringKey, _ symbol: String, accent: Bool = false, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Label(title, systemImage: symbol).font(.callout.weight(.medium)).lineLimit(1).minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity, minHeight: 34)
                .foregroundStyle(accent ? PelorusTheme.accentText : PelorusTheme.ink)
                .background(accent ? PelorusTheme.navSelected : PelorusTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: 8))
        }.buttonStyle(.plain)
    }

    private func status(_ label: LocalizedStringKey, review: Bool, busy: Bool) -> some View {
        HStack(spacing: 6) {
            Circle().frame(width: 7, height: 7)
            Text(label).font(.callout)
        }.foregroundStyle(review ? PelorusTheme.amber : busy ? PelorusTheme.accentText : PelorusTheme.subtle).fixedSize()
    }

    private var back: some View {
        Button { app.openTeam() } label: { Label("返回 AI 团队", systemImage: "chevron.left") }
            .buttonStyle(.plain).foregroundStyle(PelorusTheme.accentText)
    }

    @ViewBuilder private func jobDetail(_ job: Position) -> some View {
        HStack { back; Spacer(); Button("团队资料") { library = true }.buttonStyle(.studioSoft) }
        HStack(spacing: 14) {
            TeamPortrait(position: job)
            VStack(alignment: .leading) { Text(verbatim: job.name).font(TypeScale.title); jobStatus(job) }
            Spacer()
            jobActions(job).frame(width: 224)
        }
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: job.mission).textSelection(.enabled)
            HStack {
                if let next = job.next() { Text("下次上班 \(next.formatted(.dateTime.weekday().hour().minute()))") }
                else { Text("没有排班") }
                Text(verbatim: "·  Claude " + (job.model ?? ""))
                Spacer()
                Button("留言") { composing = .message(job) }.buttonStyle(.studioSoft)
                Button("文件") {
                    if let db = CoreBridge.shared.database { NSWorkspace.shared.open(Positions(store: db).folder(job)) }
                }.buttonStyle(.studioSoft)
                Button("查看岗位") { manage(job) }.buttonStyle(.studioSoft)
            }.foregroundStyle(PelorusTheme.subtle)
        }.padding(18).pelorusCard()
        MemberLessons(member: .job(job))
        let items = center.workItems.filter { $0.position.id == job.id }
        VStack(alignment: .leading, spacing: 12) {
            Text("最近工作").font(TypeScale.title)
            if items.isEmpty, let shift = center.detail.shifts.first {
                Text(verbatim: shift.report).lineLimit(4)
            } else if items.isEmpty { Text("暂无任务").foregroundStyle(PelorusTheme.subtle) }
            ForEach(items.prefix(6)) { item in
                HStack {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(verbatim: item.title).font(.headline)
                        Text(verbatim: item.detail).foregroundStyle(PelorusTheme.subtle).lineLimit(2)
                    }
                    Spacer()
                    Button(item.review ? "待确认" : "查看任务") { manage(job) }.buttonStyle(.studioSoft)
                }.padding(16).pelorusCard()
            }
        }
        let notes = center.detail.notes
        VStack(alignment: .leading, spacing: 10) {
            Label("岗位记忆", systemImage: "book.closed").font(.headline)
            if notes.isEmpty && center.detail.messages.isEmpty { Text("暂无记忆").foregroundStyle(PelorusTheme.subtle) }
            ForEach(center.detail.messages.prefix(3)) { message in Text(verbatim: message.text).textSelection(.enabled) }
            ForEach(notes.prefix(3).indices, id: \.self) { i in Text(verbatim: notes[i]).textSelection(.enabled) }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(18).pelorusCard()
        MemberSettings(member: .job(job), projects: workbench.projects) { editing = job } remember: {}
    }

    @ViewBuilder private func botDetail(_ bot: BotRecord) -> some View {
        HStack { back; Spacer(); Button("团队资料") { library = true }.buttonStyle(.studioSoft) }
        botIdentity(bot)
        if let failures = bots.restingAfter(bot) {
            HStack(spacing: 12) {
                Image(systemName: "pause.circle.fill").foregroundStyle(PelorusTheme.amber)
                VStack(alignment: .leading, spacing: 4) {
                    Text("连续失败 \(failures) 次，已暂停").font(.headline)
                    Text("先看看下面最近的失败原因，处理好再让它继续。").font(.callout).foregroundStyle(PelorusTheme.subtle)
                }
                Spacer()
                Button("让它继续工作") { bots.toggleEnabled(bot) }.buttonStyle(.pelorusPrimary)
            }.padding(16).pelorusCard()
        }
        if let member = PodMember.member(bot.species), member.local {
            Text(member.duty)
        } else {
            Text(verbatim: bot.preamble).textSelection(.enabled)
        }
        HStack {
            if PodMember.member(bot.species)?.local != true {
                Button("对话") { talking = .bot(bot) }
                if let conv = conversation(bot) { Button("运行记录") { app.openChat(conv, chat: chat) } }
                Button("分配任务") { composing = .bot(bot) }.disabled(!bot.enabled)
                Button("Bot 记忆") { memory = bot }
            }
            Spacer()
            Button("管理 Bot") { app.openTeam(.bots) }
        }.buttonStyle(.studioSoft)
        if PodMember.member(bot.species)?.local != true { MemberLessons(member: .bot(bot)) }
        Text("最近工作").font(TypeScale.title)
        let runs = bots.runs(for: bot.id)
        if runs.isEmpty { Text("暂无任务").foregroundStyle(PelorusTheme.subtle) }
        ForEach(runs.prefix(6)) { run in
            HStack {
                Text(verbatim: run.summary).lineLimit(3)
                Spacer()
                Button("查看任务") { workbench.navigate(.bot(run.id), app: app) }.buttonStyle(.studioSoft)
            }.padding(16).pelorusCard()
        }
        if PodMember.member(bot.species)?.local != true {
            MemberSettings(member: .bot(bot), projects: workbench.projects) { editingBot = bot } remember: { memory = bot }
        }
    }

    private func submit(_ request: TeamRequest, text: String, detail: String) -> String? {
        if let error = request.submit(text, detail: detail, chat: chat) { return error }
        switch request {
        case .message(let job), .task(let job): select(job)
        case .bot(let bot): workbench.board = .member(.bot(bot.id))
        }
        return nil
    }
}
