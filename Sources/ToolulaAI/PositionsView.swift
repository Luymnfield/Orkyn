import Charts
import SwiftUI
import ToolulaCore

/// Starts shifts on time, closes finished ones and feeds the page.
@MainActor
final class PositionCenter: ObservableObject {
    static let shared = PositionCenter()

    struct Detail {
        var tasks: [PositionTask] = [], metrics: [PositionMetric] = [], proposals: [PositionProposal] = [], shifts: [PositionShift] = [], messages: [PositionMessage] = [], questions: [PositionComment] = [], quoted: [Int64: PositionComment] = [:]
        var spent = 0.0, broke = false
    }

    @Published private(set) var positions: [Position] = []
    @Published private(set) var detail = Detail()
    @Published private(set) var working = Set<String>()
    @Published var selected: String? { didSet { if selected != oldValue { reload() } } }
    @Published var error: String?
    @Published private(set) var publishing = false
    /// Connected services.
    @Published private(set) var channels = ServicePoster.connected()
    @Published private(set) var google = ChatCredentials().google()
    @Published private(set) var social = ChatCredentials().social()
    var connected: Bool { !channels.isEmpty }
    private var clock: Task<Void, Never>?
    private var measuring = false
    private var followAgain = Date.distantPast
    private var hearAgain = Date.distantPast
    /// Why the questions on GitHub could not be read, by position.
    @Published private(set) var deaf: [String: String] = [:]
    @Published private(set) var starting = Set<String>()
    private var measureAgain = Date.distantPast
    private var core: Positions? { CoreBridge.shared.database.map { Positions(store: $0, channels: channels) } }

    var current: Position? { positions.first { $0.id == selected } ?? positions.first }

    func start() {
        guard clock == nil else { return }
        reload()
        clock = Task { [weak self] in
            while !Task.isCancelled {
                self?.tick()
                try? await Task.sleep(for: .seconds(30))
            }
        }
    }

    private func tick() {
        guard let core else { return }
        do {
            let ended = try core.sync()
            try core.settleAnswers()
            for shift in ended {
                guard let position = try core.position(shift.position) else { continue }
                if shift.kind == .check, shift.status != .failed { continue }
                let waiting = try core.proposals(position.id).filter { $0.status == .pending || $0.status == .published && $0.waits && !$0.repairs }.count
                Notifier.send(title: position.name, body: shift.status == .failed ? (position.active ? "" : String(localized: "连续失败，已暂停排班。") + " ") + String(localized: "这一班没有完成：\(shift.report)")
                              : waiting > 0 ? String(localized: "下班了，有 \(waiting) 条内容等你决定。") : String(localized: "下班了，可以看报告。"),
                              link: "toolula://positions/\(position.id)")
            }
            let due = try core.due()
            for position in due { launch(position.id) }
            var started = false
            if connected {
                for position in try core.toCheck() { begin { try core.start(position.id, .check) }; started = true }
                if let next = try core.toPublish().first { publish(next) }
            }
            if !ended.isEmpty || started { reload() }
        } catch { self.error = error.localizedDescription }
        measure()
        follow()
        hear()
    }

    /// One position that cannot start must not keep the others from working.
    private func begin(_ work: () throws -> Void) { do { try work() } catch { self.error = error.localizedDescription } }

    /// Downloads and results of posts, read in the background. After an error it waits ten minutes.
    private func measure() {
        guard !measuring, Date() > measureAgain, let core else { return }
        guard let positions = try? core.toMeasure(), let posts = try? core.toReview() else { return }
        let store = ChatCredentials(), keys = store.x(), google = store.google(), social = store.social()
        // Comments can only be read where the account is still connected.
        let heard = ((try? core.toListen()) ?? []).compactMap { post in SocialService(rawValue: post.channel).flatMap { social[$0] }.map { (post, $0) } }
        guard !positions.isEmpty || !posts.isEmpty || !heard.isEmpty else { return }
        measuring = true
        Task {
            let failure = await Task.detached { () -> String? in
                var failure: String?
                for position in positions { do { try core.measure(position) } catch { failure = "\(position.name): \(error.localizedDescription)" } }
                func look(_ channel: String, _ read: ([PositionProposal]) throws -> [String: String]) {
                    let own = posts.filter { $0.channel == channel }
                    guard !own.isEmpty else { return }
                    do { try core.saveStats(try read(own), for: own) } catch { failure = error.localizedDescription }
                }
                if let keys { look(Positions.x) { try XPoster(keys: keys).stats($0.map(Positions.serviceID)) } }
                if let google { look(Positions.youtube) { try GoogleAccount(keys: google).stats($0.map(Positions.serviceID)) } }
                for (service, keys) in social { look(service.rawValue, keys.stats) }
                for (post, keys) in heard { do { try core.listen(post, keys: keys) } catch { failure = error.localizedDescription } }
                return failure
            }.value
            measuring = false
            if let failure { error = failure; measureAgain = Date().addingTimeInterval(600) }
            reload()
        }
    }

    func reload() {
        guard let core else { return }
        do {
            positions = try core.all()
            working = Set(try positions.filter { try core.running($0.id) != nil }.map(\.id))
            guard let current else { detail = Detail(); return }
            detail = Detail(tasks: try core.tasks(current.id), metrics: try core.metrics(current.id), proposals: try core.proposals(current.id),
                            shifts: try core.shifts(current.id), messages: try core.messages(current.id), questions: current.answers ? try core.questions(current.id) : [], quoted: try core.quoted(current.id), spent: try core.spent(current.id),
                            broke: try core.outOfBudget(current))
        } catch { self.error = error.localizedDescription }
    }

    @discardableResult
    func act(_ work: (Positions) throws -> Void) -> Bool {
        guard let core else { return false }
        defer { reload() }
        do { try work(core); error = nil; return true } catch { self.error = error.localizedDescription; return false }
    }

    func save(_ position: Position) -> Bool {
        let done = act { try $0.save(position) }
        if done { selected = position.id; WorkbenchState.shared.reload(); measureAgain = .distantPast; if clock != nil { measure(); if position.answers { hear(position.id) } } }
        return done
    }

    /// Off the main thread, one at a time.
    func publish(_ id: Int64) {
        guard !publishing, let core else { return }
        publishing = true
        Task {
            let failure = await Task.detached { () -> String? in
                do { try core.publish(id, with: ServicePoster()); return nil } catch { return error.localizedDescription }
            }.value
            publishing = false
            if let failure { error = failure }
            reload()
            if let done = try? core.proposals(limit: 10_000).first(where: { $0.id == id }) {
                Notifier.send(title: done.status == .published ? String(localized: "已发布到 \(done.channel)") : String(localized: "没有发布成功"),
                              body: done.status == .published ? done.body : done.feedback, link: "toolula://positions/\(done.position)")
            }
        }
    }

    /// Saves the keys only after X has accepted them.
    func connect(_ keys: XKeys) async -> String? {
        do {
            let name = try await Task.detached { try XPoster(keys: keys).account() }.value
            try ChatCredentials().setX(keys)
            UserDefaults.standard.set(name, forKey: "positions.x.account")
            refreshChannels()
            return nil
        } catch { return error.localizedDescription }
    }

    func connect(_ keys: GoogleKeys) async -> String? {
        do {
            try ChatCredentials().setGoogle(try await GoogleSignIn.run(keys))
            refreshChannels()
            measureAgain = .distantPast
            NSApp.activate(ignoringOtherApps: true)
            return nil
        } catch { return error.localizedDescription }
    }

    /// Saves the access data only after the service has accepted it.
    func connect(_ keys: SocialKeys) async -> String? {
        do {
            let checked = try await Task.detached { try keys.checked() }.value
            try ChatCredentials().setSocial(keys.service, checked)
            refreshChannels()
            return nil
        } catch { return error.localizedDescription }
    }
    func disconnect(_ service: SocialService) { act { _ in try ChatCredentials().setSocial(service, nil) }; refreshChannels() }

    private func refreshChannels() { channels = ServicePoster.connected(); google = ChatCredentials().google(); social = ChatCredentials().social() }
    func disconnect() { act { _ in try ChatCredentials().setX(nil) }; refreshChannels() }
    func disconnectGoogle() { act { _ in try ChatCredentials().setGoogle(nil) }; refreshChannels() }

    func work(_ id: String) { launch(id) }

    /// The first shift of an engineer checks out the project, which can take a while.
    private func launch(_ id: String) {
        guard let core, starting.insert(id).inserted else { return }
        error = nil
        Task {
            let failure = await Task.detached { () -> String? in
                do { try core.start(id); return nil } catch { return error.localizedDescription }
            }.value
            starting.remove(id)
            if let failure { error = failure }
            WorkbenchState.shared.reload()
            reload()
        }
    }

    /// Pushes an engineer's branch and opens the pull request that the owner agreed to.
    func openPull(_ id: Int64) {
        guard !publishing, let core else { return }
        publishing = true
        error = nil
        Task {
            do { try await Task.detached { try await core.openPull(id) }.value } catch { self.error = error.localizedDescription }
            publishing = false
            reload()
        }
    }

    /// Whether the owner has merged a pull request, every five minutes and when the page opens.
    func follow(now: Bool = false) {
        guard now || Date() > followAgain, let core, let pulls = try? core.openPulls(), !pulls.isEmpty else { return }
        followAgain = Date().addingTimeInterval(300)
        Task {
            // Being offline is no news here. The next look follows in five minutes.
            try? await Task.detached { try await core.follow(pulls) }.value
            reload()
        }
    }

    /// New questions on GitHub, every ten minutes and for the open position when its page appears.
    func hear(_ id: String? = nil) {
        guard id != nil || Date() > hearAgain, let core else { return }
        if id == nil { hearAgain = Date().addingTimeInterval(600) }
        guard let ids = id.map({ [$0] }) ?? (try? core.toHear()), !ids.isEmpty else { return }
        Task {
            for id in ids {
                do { _ = try await Task.detached { try await core.hear(id) }.value; deaf[id] = nil } catch { deaf[id] = error.localizedDescription }
            }
            reload()
        }
    }

    /// Sends an answer that the owner has agreed to.
    func sendAnswer(_ id: Int64) {
        guard !publishing, let core else { return }
        publishing = true
        error = nil
        Task {
            do { try await Task.detached { try await core.sendAnswer(id) }.value } catch { self.error = error.localizedDescription }
            publishing = false
            reload()
        }
    }

    func workspace(_ position: Position) -> WorktreeRecord? { try? core?.workspace(position) }

    func stop(_ id: String) {
        act { core in
            guard let shift = try core.running(id), let db = CoreBridge.shared.database else { return }
            try AgentRuntime(store: db).cancel(shift.session)
        }
    }
}

struct PositionsView: View {
    @ObservedObject var workbench: WorkbenchState
    @ObservedObject private var center = PositionCenter.shared
    @EnvironmentObject private var app: AppState
    @State private var editing: Position?
    @State private var deleting: Position?
    @State private var connecting = false
    @State private var connectingGoogle = false
    @State private var connectingSocial: SocialService?
    @State private var message = ""

    var body: some View {
        StudioPage {
            header
            if let error = center.error {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(PelorusTheme.amber)
                    Text(verbatim: error).font(.callout).textSelection(.enabled)
                    Spacer()
                    Button("关闭") { center.error = nil }.buttonStyle(.studioSoft).controlSize(.small)
                }
                .padding(12).pelorusCard()
            }
            if let position = center.current {
                if center.positions.count > 1 {
                    HStack(spacing: 8) {
                        ForEach(center.positions) { item in
                            Button { center.selected = item.id } label: { Text(verbatim: item.name) }
                                .foregroundStyle(item.id == position.id ? PelorusTheme.accentText : PelorusTheme.ink)
                                .accessibilityAddTraits(item.id == position.id ? .isSelected : [])
                        }
                    }
                }
                summary(position)
                proposals(position)
                if position.answers { questions(position) }
                messages(position)
                tasks
                shifts(position)
            } else {
                CanvasEmpty(icon: "person.text.rectangle", title: "还没有岗位",
                            subtitle: "给 AI 一个岗位：目标、预算和上班时间。它按时上班、记录数字、准备内容，要对外发布的都先等你同意。") {
                    HStack(spacing: 10) {
                        Button("新建岗位") { editing = Position(name: "", mission: "") }.buttonStyle(.pelorusPrimary)
                        Button("用市场部经理模板") { editing = .marketing(workbench) }
                        Button("用工程师模板") { editing = .engineer(workbench) }
                        Button("用客服模板") { editing = .support(workbench) }
                    }
                }
                .frame(maxWidth: .infinity).padding(.vertical, 60)
            }
        }
        .tint(PelorusTheme.accent)
        .sheet(item: $editing) { position in PositionEditor(position: position, projects: workbench.projects, open: workbench.selectedWorktree) }
        .sheet(isPresented: $connecting) { XConnectSheet() }
        .sheet(isPresented: $connectingGoogle) { GoogleConnectSheet() }
        .sheet(item: $connectingSocial) { SocialConnectSheet(service: $0) }
        .confirmationDialog("删除这个岗位？", isPresented: Binding { deleting != nil } set: { if !$0 { deleting = nil } }, presenting: deleting) { position in
            Button("删除岗位", role: .destructive) { center.act { try $0.delete(position.id) } }
        } message: { _ in Text("目标、任务、数字和待批内容会删除。对话和它写的文件保留。") }
        #if TOOLULA_SELFTEST
        .onAppear { if SelfTest.isActive, CommandLine.arguments.contains("--position-editor") { editing = center.current ?? .marketing(workbench) }
            if SelfTest.isActive, CommandLine.arguments.contains("--position-new") { editing = Position(name: "", mission: "") }
            if SelfTest.isActive, CommandLine.arguments.contains("--position-connect") { connecting = true }
            if SelfTest.isActive, CommandLine.arguments.contains("--position-google") { connectingGoogle = true }
            if SelfTest.isActive { connectingSocial = SocialService.allCases.first { CommandLine.arguments.contains("--position-\($0.rawValue.lowercased())") } } }
        #endif
        .task {
            center.follow(now: true)
            if let position = center.current, position.answers { center.hear(position.id) }
            while !Task.isCancelled {
                center.reload()
                try? await Task.sleep(for: .seconds(center.working.isEmpty ? 15 : 4))
            }
        }
    }

    private var header: some View {
        HStack {
            Text("岗位").font(TypeScale.display).accessibilityAddTraits(.isHeader)
            Spacer()
            Menu("平台") {
                Button(center.channels.contains(Positions.x) ? "X 已连接" : "连接 X") { connecting = true }
                Button(center.google != nil ? "YouTube 和 Google Analytics 已连接" : "连接 YouTube 和 Google Analytics") { connectingGoogle = true }
                Divider()
                ForEach(SocialService.allCases) { service in
                    Button(center.social[service] != nil ? "\(service.rawValue) 已连接" : "连接 \(service.rawValue)") { connectingSocial = service }
                }
            }
            .menuStyle(.button).fixedSize()
            if !center.positions.isEmpty {
                Menu {
                    Button("用一句话说明…") { editing = Position(name: "", mission: "") }
                    Divider()
                    Button("市场部经理") { editing = .marketing(workbench) }
                    Button("工程师") { editing = .engineer(workbench) }
                    Button("客服") { editing = .support(workbench) }
                } label: { Label("新建岗位", systemImage: "plus") }
                .menuStyle(.button).fixedSize()
            }
        }
    }

    // MARK: Goal

    private func summary(_ position: Position) -> some View {
        let working = center.working.contains(position.id)
        let numbers = center.detail.metrics.filter { $0.name.localizedCaseInsensitiveCompare(position.metric) == .orderedSame }
        let trend = Array(numbers.reversed())
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Circle().fill(working ? PelorusTheme.live : position.active ? PelorusTheme.accent : PelorusTheme.disabledText).frame(width: 8, height: 8)
                Text(verbatim: position.name).font(TypeScale.title)
                Group {
                    if center.starting.contains(position.id) { Text("正在准备工作区") }
                    else if working { Text("正在上班") }
                    else if let next = position.next() { Text("下次上班 \(next.formatted(.dateTime.weekday().hour().minute()))") }
                    else { Text("没有排班") }
                }
                .font(.callout).foregroundStyle(PelorusTheme.subtle)
                Spacer()
                if working { Button("停止这一班", role: .destructive) { center.stop(position.id) } }
                else { Button("现在上班") { center.work(position.id) }.buttonStyle(.pelorusPrimary).disabled(center.starting.contains(position.id)) }
                Button(position.active ? "暂停排班" : "开始排班") {
                    var next = position
                    next.active.toggle()
                    center.act { try $0.save(next) }
                }
                Menu {
                    Button("编辑…") { editing = position }
                    Button("打开它写的文件") {
                        if let db = CoreBridge.shared.database { NSWorkspace.shared.open(Positions(store: db).folder(position)) }
                    }
                    Button("删除岗位…", role: .destructive) { deleting = position }
                } label: { Image(systemName: "ellipsis") }
                .menuStyle(.button).menuIndicator(.hidden).fixedSize().accessibilityLabel(Text("更多"))
            }
            if position.autonomous {
                Label(!center.connected ? "自主发布已打开，但还没有连接平台" : position.active ? "自主发布到 \(center.channels.joined(separator: "、"))：核对通过后自动发出，每个平台每天最多 \(position.postsPerDay) 条" : "自主发布在排班开始后生效",
                      systemImage: center.connected && position.active ? "paperplane.fill" : "paperplane")
                    .font(.callout).foregroundStyle(center.connected && position.active ? PelorusTheme.live : PelorusTheme.amber)
            }
            if let tree = center.workspace(position) {
                HStack(spacing: 8) {
                    Label(position.testCommand.isEmpty ? "在自己的分支上写代码。还没有测试命令，PR 会是草稿。" : position.opensPulls ? "在自己的分支上写代码，测试通过后开 PR，由你合并。" : "在自己的分支上写代码，测试通过后先问你，再开 PR。",
                          systemImage: "chevron.left.forwardslash.chevron.right").font(.callout).foregroundStyle(position.testCommand.isEmpty ? PelorusTheme.amber : PelorusTheme.subtle)
                    Button("看代码") {
                        workbench.reload()
                        workbench.selectedWorktreeId = tree.id
                        app.section = .workspace
                        workbench.openInspector(.changes)
                    }.buttonStyle(.studioSoft).controlSize(.small)
                }
            }
            if position.answers {
                Label("读 GitHub 上还没人回答的问题并起草回复，你点了才会发出。", systemImage: "bubble.left.and.text.bubble.right").font(.callout).foregroundStyle(PelorusTheme.subtle)
            }
            if center.detail.broke {
                Label("本月预算不够再上一班了。下个月会自动继续，或者在“编辑”里提高预算。", systemImage: "exclamationmark.triangle.fill").font(.callout).foregroundStyle(PelorusTheme.amber)
            } else if !position.active, center.detail.shifts.count >= 3, center.detail.shifts.prefix(3).allSatisfy({ $0.status == .failed }) {
                Label("连续 3 班失败，排班已暂停。看看下面的原因，修好后再开始排班。", systemImage: "exclamationmark.triangle.fill").font(.callout).foregroundStyle(PelorusTheme.amber)
            }
            Text(verbatim: position.mission).font(.callout).foregroundStyle(PelorusTheme.subtle).lineLimit(3).textSelection(.enabled)
            PaneLine()
            HStack(alignment: .top, spacing: 28) {
                if !position.metric.isEmpty {
                    fact(Text(verbatim: position.metric)) {
                        HStack(alignment: .firstTextBaseline, spacing: 5) {
                            if let latest = numbers.first { Text(latest.value, format: .number) } else { Text("还没有数字").foregroundStyle(PelorusTheme.subtle) }
                            if let target = position.target { Text(verbatim: "/ \(target.formatted(.number))").font(.callout).foregroundStyle(PelorusTheme.subtle) }
                        }
                    }
                }
                if let deadline = position.deadline { fact(Text("截止")) { Text(deadline, format: .dateTime.month().day()) } }
                fact(Text("本月花费")) {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Text(verbatim: money(center.detail.spent))
                        Text(verbatim: "/ \(money(position.monthUSD))").font(.callout).foregroundStyle(PelorusTheme.subtle)
                    }
                }
                .help(Text("由 Claude Code 估算。使用订阅时不会另外扣款，但会占用订阅额度。"))
                if trend.count > 1 {
                    Spacer(minLength: 0)
                    Chart(trend) { LineMark(x: .value("", $0.at), y: .value("", $0.value)).foregroundStyle(PelorusTheme.accent) }
                        .chartXAxis(.hidden).chartYAxis(.hidden).chartYScale(domain: .automatic(includesZero: false))
                        .frame(maxWidth: 220).frame(height: 40)
                        .accessibilityLabel(Text(verbatim: position.metric))
                        .help(Text(verbatim: "\(trend[0].value.formatted()) → \(trend[trend.count - 1].value.formatted())"))
                }
            }
            if let target = position.target, target > 0, let latest = numbers.first {
                ProgressView(value: min(max(latest.value / target, 0), 1)).accessibilityLabel(Text(verbatim: position.metric))
                (Text(verbatim: latest.source + " · ") + Text(latest.at, format: .relative(presentation: .named)))
                    .font(.caption).foregroundStyle(PelorusTheme.subtle).lineLimit(1)
            }
        }
        .padding(18).pelorusCard()
    }

    private func money(_ value: Double) -> String { value.formatted(.currency(code: "USD")) }

    private func fact<Value: View>(_ title: Text, @ViewBuilder _ value: () -> Value) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            title.font(.caption).foregroundStyle(PelorusTheme.subtle).lineLimit(1)
            value().font(.title3.monospacedDigit().weight(.semibold))
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: Decisions

    @ViewBuilder private func proposals(_ position: Position) -> some View {
        let open = center.detail.proposals.filter { [.pending, .approved, .publishing, .failed].contains($0.status) || $0.status == .published && $0.waits && !$0.repairs }
        let repairs = center.detail.proposals.filter(\.repairs)
        let decided = center.detail.proposals.filter { $0.status == .rejected || $0.status == .published && !$0.waits }
        section("等你决定", open.count) {
            if open.isEmpty { empty("没有等你决定的内容。") }
            ForEach(open) { ProposalCard(proposal: $0) }
        }
        if !repairs.isEmpty { section("它在处理的 PR", repairs.count) { ForEach(repairs) { ProposalCard(proposal: $0) } } }
        if !decided.isEmpty {
            DisclosureGroup {
                VStack(spacing: 10) { ForEach(decided.prefix(20)) { ProposalCard(proposal: $0) } }.padding(.top, 8)
            } label: { Text("已经决定的内容 (\(decided.count))").font(.callout).foregroundStyle(PelorusTheme.subtle) }
        }
    }

    private func questions(_ position: Position) -> some View {
        section("还没起草回复的问题", center.detail.questions.count) {
            if let problem = center.deaf[position.id] {
                HStack(spacing: 8) {
                    Label { Text(verbatim: problem).textSelection(.enabled) } icon: { Image(systemName: "exclamationmark.triangle.fill") }.font(.callout).foregroundStyle(PelorusTheme.amber)
                    Button("再试一次") { center.hear(position.id) }.buttonStyle(.studioSoft).controlSize(.small)
                }
            } else if center.detail.questions.isEmpty { empty("GitHub 上没有等回复的新问题。") }
            if !center.detail.questions.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(center.detail.questions.prefix(8)) { item in
                        HStack(alignment: .firstTextBaseline, spacing: 9) {
                            Image(systemName: "bubble.left").foregroundStyle(PelorusTheme.subtle).accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: item.text.components(separatedBy: "\n").first ?? "").font(.callout).lineLimit(1)
                                (Text(verbatim: item.author + " · ") + Text(item.at, format: .relative(presentation: .named))).font(.caption).foregroundStyle(PelorusTheme.subtle)
                            }
                            Spacer(minLength: 0)
                            if let url = URL(string: item.url), !item.url.isEmpty { Link("在 GitHub 打开", destination: url).font(.caption) }
                        }
                    }
                }
                .padding(14).pelorusCard()
            }
        }
    }

    private func messages(_ position: Position) -> some View {
        section("给它留言", nil) {
            HStack(alignment: .bottom) {
                TextField("告诉它方向、事实或你的回答，下一班会先看", text: $message, axis: .vertical).lineLimit(1...6).studioField()
                Button("留言") { if center.act({ try $0.tell(position.id, message) }) { message = "" } }
                    .disabled(message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            ForEach(center.detail.messages.prefix(5)) { item in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(item.at, format: .dateTime.month().day()).font(.caption).foregroundStyle(PelorusTheme.subtle)
                    Text(verbatim: item.text).font(.callout).textSelection(.enabled)
                    Spacer(minLength: 0)
                    Button { center.act { try $0.forget(item.id) } } label: { Image(systemName: "xmark") }
                        .buttonStyle(.plain).foregroundStyle(PelorusTheme.subtle).accessibilityLabel(Text("删除留言")).help(Text("删除留言，之后的班不再看到它"))
                }
            }
        }
    }

    @ViewBuilder private var tasks: some View {
        let all = center.detail.tasks
        let shown = all.filter { $0.status == .doing } + all.filter { $0.status == .todo } + all.filter { $0.status == .done }.prefix(8)
        section("任务", all.filter { $0.status == .todo || $0.status == .doing }.count) {
            if shown.isEmpty { empty("上第一班后，它会自己列出任务。") } else {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(shown) { task in
                        HStack(alignment: .firstTextBaseline, spacing: 9) {
                            Image(systemName: task.status == .done ? "checkmark.circle.fill" : task.status == .doing ? "circle.dotted.circle" : "circle")
                                .foregroundStyle(task.status == .done ? PelorusTheme.live : task.status == .doing ? PelorusTheme.accent : PelorusTheme.subtle)
                                .accessibilityLabel(Text(task.status == .done ? "完成" : task.status == .doing ? "进行中" : "待办"))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: task.title).font(.callout)
                                if let sender = center.positions.first(where: { $0.id == task.sender }) { Text("\(sender.name) 交来的").font(.caption).foregroundStyle(PelorusTheme.accentText) }
                                let more = task.result.isEmpty ? task.detail : task.result
                                if !more.isEmpty { Text(verbatim: more).font(.caption).foregroundStyle(PelorusTheme.subtle).lineLimit(2) }
                            }
                            Spacer(minLength: 0)
                        }
                    }
                }
                .padding(14).pelorusCard()
            }
        }
    }

    @ViewBuilder private func shifts(_ position: Position) -> some View {
        let shifts = center.detail.shifts
        if !shifts.isEmpty {
            section("上班记录", nil) {
                ForEach(shifts.prefix(10)) { shift in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            if shift.kind == .check { Text("核对").foregroundStyle(PelorusTheme.accentText) }
                            Text(shift.startedAt, format: .dateTime.month().day().hour().minute()).font(.callout.weight(.medium))
                            switch shift.status {
                            case .running: Text("正在上班").foregroundStyle(PelorusTheme.live)
                            case .done: Text("完成").foregroundStyle(PelorusTheme.subtle)
                            case .failed: Text("失败").foregroundStyle(PelorusTheme.danger)
                            case .stopped: Text("已停止").foregroundStyle(PelorusTheme.amber)
                            }
                            if shift.usd > 0 { Text(verbatim: money(shift.usd)).foregroundStyle(PelorusTheme.subtle).monospacedDigit() }
                            Spacer()
                            Button("查看对话") {
                                workbench.reload()
                                workbench.navigate(.session(position.worktreeId, .claude, shift.session), app: app)
                            }
                            .controlSize(.small)
                        }
                        .font(.caption)
                        if !shift.report.isEmpty { ReportText(text: shift.report, open: shift.id == shifts.first { $0.kind == .work }?.id) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14).pelorusCard()
                }
            }
        }
    }

    private func empty(_ text: LocalizedStringKey) -> some View { Text(text).font(.callout).foregroundStyle(PelorusTheme.subtle) }

    private func section<Content: View>(_ title: LocalizedStringKey, _ count: Int?, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text(title).font(TypeScale.section).accessibilityAddTraits(.isHeader)
                if let count, count > 0 { Text(verbatim: String(count)).font(.callout.monospacedDigit()).foregroundStyle(PelorusTheme.subtle) }
            }
            content()
        }
        .padding(.top, 8)
    }
}

/// A report as the agent formatted it. Older ones start folded.
private struct ReportText: View {
    let text: String
    @State var open: Bool

    var body: some View {
        if open { MarkdownText(text: text).textSelection(.enabled) } else {
            Text(MarkdownText.inline(text.replacingOccurrences(of: "\n", with: " "))).font(.callout).foregroundStyle(PelorusTheme.subtle).lineLimit(2)
        }
        Button(open ? "收起" : "看报告") { open.toggle() }.buttonStyle(.studioSoft).controlSize(.small)
    }
}

private struct ProposalCard: View {
    let proposal: PositionProposal
    @ObservedObject private var center = PositionCenter.shared
    @State private var open = false
    @State private var returning = false
    @State private var feedback = ""
    @State private var draft: String?

    private var folder: URL? {
        guard let position = center.positions.first(where: { $0.id == proposal.position }), let db = CoreBridge.shared.database else { return nil }
        return Positions(store: db).folder(position)
    }

    /// Who gets the work of a handover.
    private var colleague: String { center.positions.first { $0.id == proposal.target }?.name ?? "" }

    /// The owner's yes. For answers and handovers it is also the last step.
    private func agree(_ text: String? = nil) {
        let done: Bool
        if proposal.target != nil { done = center.act { try $0.accept(proposal.id, body: text) } }
        else { done = center.act { core in if let text { try core.approve(proposal.id, body: text) } else { try core.decide(proposal.id, .approved) } } }
        guard done else { return }
        draft = nil
        if proposal.isAnswer { center.sendAnswer(proposal.id) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                (proposal.target == nil ? Text(verbatim: proposal.channel) : Text("交给 \(colleague)")).font(.caption.weight(.medium)).foregroundStyle(PelorusTheme.accentText)
                    .padding(.horizontal, 8).padding(.vertical, 3).background(PelorusTheme.navSelected, in: Capsule())
                Text(verbatim: proposal.title).font(.callout.weight(.semibold)).lineLimit(2)
                Spacer()
                if proposal.branch != nil, proposal.status == .published { pullState } else { switch proposal.status {
                case .pending: EmptyView()
                case .approved: Text(proposal.isAnswer ? "已同意，还没发送" : proposal.byChecker ? "核对通过，排队发布" : "已同意，等你发布").foregroundStyle(PelorusTheme.live)
                case .publishing: Text(proposal.isAnswer ? "正在发送" : "正在发布").foregroundStyle(PelorusTheme.accentText)
                case .failed: Text(proposal.isAnswer ? "没有发送成功" : "没有发布成功").foregroundStyle(PelorusTheme.danger)
                case .rejected: Text(proposal.byOrkyn ? "已不需要" : "已退回").foregroundStyle(PelorusTheme.amber)
                case .published: Text(proposal.isAnswer ? "已发送" : proposal.target != nil ? "已交接" : "已发布").foregroundStyle(PelorusTheme.live)
                } }
            }
            .font(.caption)
            if let comment = center.detail.quoted[proposal.replyTo] {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text("回复 \(comment.author)").font(.caption.weight(.medium))
                        if let url = URL(string: comment.url) { Link("查看留言", destination: url).controlSize(.small) }
                    }
                    Text(verbatim: comment.text).font(.callout).foregroundStyle(PelorusTheme.subtle).textSelection(.enabled).lineLimit(open ? nil : 3)
                }
                .padding(.leading, 10).overlay(alignment: .leading) { Capsule().fill(PelorusTheme.accentText.opacity(0.35)).frame(width: 3) }
            }
            if let text = draft {
                TextField("全文", text: Binding { text } set: { draft = $0 }, axis: .vertical).studioField()
            } else {
                Text(verbatim: proposal.body).font(.callout).textSelection(.enabled).lineLimit(open ? nil : 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let site = HandoffSite.of(proposal), site.ownWords, [.pending, .approved].contains(proposal.status) {
                Label(site == .hackerNews ? "Hacker News 禁止 AI 写的帖子和评论。上面是给你的素材，请用自己的话写。" : "DEV 不允许用 AI 辅助的文章推广产品。上面是给你的素材，请自己写。",
                      systemImage: "hand.raised").font(.caption).foregroundStyle(PelorusTheme.amber)
            }
            if !proposal.file.isEmpty, let folder {
                let video = folder.appendingPathComponent(proposal.file)
                if let image = NSImage(contentsOf: proposal.isPicture ? video : video.deletingPathExtension().appendingPathExtension("jpg")) {
                    Image(nsImage: image).resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: open ? 420 : 160, alignment: .leading)
                        .clipShape(RoundedRectangle(cornerRadius: 8)).accessibilityLabel(proposal.isPicture ? Text(verbatim: proposal.alt) : Text("视频画面总览"))
                }
                if !proposal.isPicture { Button { NSWorkspace.shared.open(video) } label: { Label("播放视频", systemImage: "play.fill") }.controlSize(.small) }
                else if open { Text("图片说明：\(proposal.alt)").font(.caption).foregroundStyle(PelorusTheme.subtle).textSelection(.enabled) }
            }
            if !proposal.stats.isEmpty, proposal.branch == nil { Label { Text(verbatim: proposal.stats) } icon: { Image(systemName: "chart.bar") }.font(.caption).foregroundStyle(PelorusTheme.subtle) }
            if open {
                if proposal.target == nil { Text(proposal.branch == nil ? "理由：\(proposal.reason)" : "分支：\(proposal.reason)").font(.caption).foregroundStyle(PelorusTheme.subtle).textSelection(.enabled) }
            }
            if !proposal.feedback.isEmpty { Text(proposal.byChecker ? "核对意见：\(proposal.feedback)" : proposal.byOrkyn || proposal.status == .failed || proposal.branch != nil && proposal.status == .pending ? "原因：\(proposal.feedback)" : "你的意见：\(proposal.feedback)").font(.caption).foregroundStyle(PelorusTheme.subtle) }
            if returning {
                HStack {
                    TextField("哪里要改？它下一班会看到", text: $feedback, axis: .vertical).studioField().onSubmit(sendBack)
                    Button("退回", action: sendBack).disabled(feedback.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            HStack(spacing: 8) {
                Button(open ? "收起" : proposal.status == .pending ? "看全文再决定" : "全文和理由") { open.toggle() }
                Spacer()
                switch proposal.status {
                case .pending where draft != nil:
                    Button("取消") { draft = nil }
                    Button(proposal.isAnswer ? "保存并发送" : proposal.target != nil ? "保存并交给它" : "保存并同意") { agree(draft ?? "") }.buttonStyle(.pelorusPrimary).disabled(proposal.isAnswer && center.publishing)
                case .pending:
                    Button("退回修改") { returning.toggle() }
                    if open, proposal.branch == nil { Button("我来改") { returning = false; draft = proposal.body } }
                    // The whole text must have been on screen before it can be approved.
                    if open, proposal.branch != nil { Button("推送并开 PR") { center.openPull(proposal.id) }.buttonStyle(.pelorusPrimary).disabled(center.publishing) }
                    else if open { Button(proposal.isAnswer ? "同意并发送" : proposal.target != nil ? "交给 \(colleague)" : "同意") { agree() }.buttonStyle(.pelorusPrimary).disabled(proposal.isAnswer && center.publishing) }
                case .failed where proposal.isAnswer:
                    if let comment = center.detail.quoted[proposal.replyTo], let url = URL(string: comment.url), !comment.url.isEmpty { Link("在 GitHub 打开", destination: url) }
                    Button("再发一次") { if center.act({ try $0.retry(proposal.id) }) { center.sendAnswer(proposal.id) } }.disabled(center.publishing)
                    Button("我已发布") { center.act { try $0.decide(proposal.id, .published) } }
                case .approved where proposal.isAnswer:
                    Button("发送") { center.sendAnswer(proposal.id) }.buttonStyle(.pelorusPrimary).disabled(center.publishing)
                case .failed:
                    Button("再发一次") { center.act { try $0.retry(proposal.id) }; center.publish(proposal.id) }.disabled(center.publishing || !center.channels.contains(proposal.channel))
                    Button("我已发布") { center.act { try $0.decide(proposal.id, .published) } }
                case .approved:
                    if center.channels.contains(proposal.channel) { Button("现在发布") { center.publish(proposal.id) }.disabled(center.publishing) }
                    if let site = HandoffSite.of(proposal) {
                        Button("打开发布页") { handOff(site) }.buttonStyle(.pelorusPrimary)
                            .help(Text(site.ownWords ? "只打开页面，文字由你自己写" : "复制全文并打开页面，有视频时在访达里选中它"))
                    } else {
                        Button("复制全文") { copy() }
                    }
                    Button("我已发布") { center.act { try $0.decide(proposal.id, .published) } }
                case .published:
                    if let url = URL(string: proposal.url), !proposal.url.isEmpty { Link(proposal.isAnswer ? "在 GitHub 打开" : proposal.branch == nil ? "打开帖子" : "打开 PR", destination: url) }
                case .rejected, .publishing: EmptyView()
                }
            }
            .controlSize(.small)
        }
        .padding(14).pelorusCard()
    }

    /// What GitHub says about the pull request. The next step is the owner's.
    @ViewBuilder private var pullState: some View {
        switch proposal.stats {
        case "merged": Text("已合并").foregroundStyle(PelorusTheme.live)
        case "closed": Text("PR 已关闭").foregroundStyle(PelorusTheme.subtle)
        case "failed": Text("检查没有通过，它下一班会修").foregroundStyle(PelorusTheme.amber)
        case "conflict": Text("有冲突，它下一班会修").foregroundStyle(PelorusTheme.amber)
        case "running": Text("正在检查").foregroundStyle(PelorusTheme.subtle)
        case "passed": Text("检查通过，等你合并").foregroundStyle(PelorusTheme.accentText)
        default: Text("等你查看和合并").foregroundStyle(PelorusTheme.accentText)
        }
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(proposal.body, forType: .string)
    }

    /// Everything up to the last click, which the site wants from a person.
    private func handOff(_ site: HandoffSite) {
        if !site.ownWords { copy() }
        if !proposal.file.isEmpty, let folder { NSWorkspace.shared.activateFileViewerSelecting([folder.appendingPathComponent(proposal.file)]) }
        NSWorkspace.shared.open(site.page(proposal))
    }

    private func sendBack() {
        let text = feedback.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if center.act({ try $0.decide(proposal.id, .rejected, feedback: text) }) { returning = false }
    }
}

extension Position {
    /// A first job to adapt, prepared for the open project.
    @MainActor static func marketing(_ workbench: WorkbenchState) -> Position {
        var position = Position(name: String(localized: "市场部经理"), mission: String(localized: """
            负责这个产品的推广，让更多合适的人知道并下载它。
            先读懂项目，弄清它解决谁的什么问题、和同类产品有什么不同。
            每班选一两件最可能带来下载的事：改进项目介绍、写发布内容、找合适的社区和媒体、分析竞品。
            只说真实的功能和数字。宁可少发，也要对读者有用。
            """))
        position.deadline = Calendar.current.date(byAdding: .day, value: 30, to: Date())
        position.projectPath = workbench.selectedWorktree?.path
        return position
    }
}

extension Position {
    @MainActor static func engineer(_ workbench: WorkbenchState) -> Position {
        var position = Position(name: String(localized: "工程师"), mission: String(localized: """
            负责修复这个项目的问题，让它更稳定。
            先处理自己 PR 上的意见和失败的检查，再处理带 orkyn 标签的 Issue。没有任务时，找一个真实的小问题来修。
            每次只改一件事，改动要小、容易审查，并配上测试。
            不确定用户想要什么时先问，不要猜着做大改动。
            """))
        (position.codes, position.publishes, position.makesMedia) = (true, false, false)
        (position.shiftUSD, position.monthUSD) = (5, 100)
        if let tree = workbench.selectedWorktree, !tree.path.contains("/Positions/"), FileManager.default.fileExists(atPath: tree.path + "/.git") {
            position.projectPath = tree.path
            position.testCommand = Position.testCommand(in: tree.path)
        }
        return position
    }
}

extension Position {
    @MainActor static func support(_ workbench: WorkbenchState) -> Position {
        var position = Position(name: String(localized: "客服"), mission: String(localized: """
            负责回答用户在 GitHub 上提的问题，让他们尽快解决问题。
            先在项目的代码和文档里查清楚再回答，不猜。缺少信息时，一次问全。
            确认是 Bug 时，写清楚怎么重现，交给工程师。很多人问同一件事时，建议补充文档。
            语气友好、简短，用提问者的语言。
            """))
        (position.answers, position.publishes, position.makesMedia, position.web) = (true, false, false, false)
        position.shiftUSD = 1
        position.model = "sonnet"
        if let tree = workbench.selectedWorktree, !tree.path.contains("/Positions/"), FileManager.default.fileExists(atPath: tree.path + "/.git") { position.projectPath = tree.path }
        return position
    }
}

struct PositionEditor: View {
    private enum Source { case none, github, analytics }
    @State private var position: Position
    @State private var source: Source
    /// A new position begins with one sentence.
    @State private var asking: Bool
    @State private var gaps = ""
    let projects: [ProjectRecord]
    let open: WorktreeRecord?
    @ObservedObject private var center = PositionCenter.shared
    @Environment(\.dismiss) private var dismiss

    init(position: Position, projects: [ProjectRecord], open: WorktreeRecord?) {
        _asking = State(initialValue: position.name.isEmpty)
        self.open = open
        _position = State(initialValue: position)
        _source = State(initialValue: !position.analytics.isEmpty ? .analytics : !position.repository.isEmpty ? .github : .none)
        self.projects = projects
    }

    private var time: Binding<Date> {
        Binding { Calendar.current.date(bySettingHour: position.minute / 60, minute: position.minute % 60, second: 0, of: Date()) ?? Date() }
        set: { let c = Calendar.current.dateComponents([.hour, .minute], from: $0); position.minute = (c.hour ?? 9) * 60 + (c.minute ?? 0) }
    }

    private var usesGit: Bool { position.projectPath.map { FileManager.default.fileExists(atPath: $0 + "/.git") } ?? false }

    private var paths: [(name: String, path: String)] {
        var out = projects.map { ($0.name, $0.rootPath) }.filter { !$0.1.contains("/Positions/") }
        if let path = position.projectPath, !out.contains(where: { $0.1 == path }) { out.append(((path as NSString).lastPathComponent, path)) }
        return out
    }

    var body: some View {
        if asking {
            PositionWish(project: open.flatMap { tree in projects.first { $0.id == tree.projectId && !tree.path.contains("/Positions/") }.map { ($0.name, tree.path) } }) { draft in
                if let draft { position = draft.position; gaps = draft.gaps }
                asking = false
            }
        } else { form }
    }

    private var form: some View {
        VStack(spacing: 0) {
            Form {
                if !gaps.isEmpty {
                    Section { Label { Text(verbatim: gaps).textSelection(.enabled) } icon: { Image(systemName: "hand.raised").foregroundStyle(PelorusTheme.amber) }.font(.callout) }
                }
                Section {
                    TextField("岗位名称", text: $position.name)
                    LabeledContent("职责") {
                        TextEditor(text: $position.mission).font(.callout).multilineTextAlignment(.leading).frame(height: 120).scrollContentBackground(.hidden)
                    }
                    Picker(position.codes ? "所在项目" : "可以读的项目", selection: $position.projectPath) {
                        Text("无").tag(String?.none)
                        ForEach(paths, id: \.path) { Text(verbatim: $0.name).tag(String?.some($0.path)) }
                    }
                } footer: {
                    Text(position.codes ? "它在自己的工作区改代码，你的文件夹保持不变。密钥和 .env 文件读不到。" : "它只能读这个项目，不能修改。密钥和 .env 文件读不到。").font(.caption).foregroundStyle(PelorusTheme.subtle).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                }
                if position.codes { Section {
                    TextField("测试命令", text: $position.testCommand, prompt: Text(verbatim: "npm test"))
                    Toggle("测试时可以上网", isOn: $position.testsOnline)
                    Toggle("开 PR 前先问我", isOn: Binding { !position.opensPulls } set: { position.opensPulls = !$0 })
                } header: { Text("写代码") } footer: {
                    Text("测试通过才会提交和开 PR，合并永远由你来。测试在隔离环境里运行，读不到你的个人文件；只有下载依赖时才需要上网。在 GitHub 给 Issue 加上 orkyn 标签，它就会处理。")
                        .font(.caption).foregroundStyle(PelorusTheme.subtle).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                } }
                Section("目标") {
                    TextField("看哪个数字", text: $position.metric)
                    Picker("数字从哪里来", selection: $source) {
                        Text("它自己查，注明来源").tag(Source.none)
                        Text("GitHub 下载量").tag(Source.github)
                        Text("Google Analytics 使用人数").tag(Source.analytics)
                    }
                    if source == .github { TextField("GitHub 仓库", text: $position.repository, prompt: Text(verbatim: "owner/name")) }
                    if source == .analytics { TextField("媒体资源编号或网址", text: $position.analytics, prompt: Text(verbatim: "123456789")) }
                    TextField("要达到多少", value: $position.target, format: .number)
                    Toggle("有截止日期", isOn: Binding { position.deadline != nil } set: { position.deadline = $0 ? Date().addingTimeInterval(30 * 86400) : nil })
                    if position.deadline != nil {
                        DatePicker("截止", selection: Binding { position.deadline ?? Date() } set: { position.deadline = $0 }, displayedComponents: .date)
                    }
                }
                Section("上班时间") {
                    DatePicker("几点", selection: time, displayedComponents: .hourAndMinute)
                    LabeledContent("星期") {
                        HStack(spacing: 4) {
                            ForEach(0..<7, id: \.self) { offset in
                                let day = (Calendar.current.firstWeekday - 1 + offset) % 7 + 1
                                Toggle(isOn: Binding { position.weekdays.contains(day) } set: { on in
                                    if on { position.weekdays.insert(day) } else { position.weekdays.remove(day) }
                                }) { Text(verbatim: Calendar.current.shortStandaloneWeekdaySymbols[day - 1]) }
                                .toggleStyle(.button).controlSize(.small)
                            }
                        }
                    }
                }
                Section {
                    Picker("模型", selection: $position.model) {
                        ForEach(["opus", "sonnet", "haiku", "fable"], id: \.self) { Text(verbatim: "Claude \($0.capitalized)").tag(String?.some($0)) }
                    }
                    TextField("每班最多 (美元)", value: $position.shiftUSD, format: .number)
                    TextField("每月最多 (美元)", value: $position.monthUSD, format: .number)
                } header: { Text("预算") } footer: {
                    Text("电脑和 Orkyn 开着时才会上班。")
                        .font(.caption).foregroundStyle(PelorusTheme.subtle).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                }
                Section {
                    Toggle("写代码并开 PR", isOn: $position.codes).disabled(!usesGit && !position.codes).help(Text("先选一个使用 Git 的项目"))
                    Toggle("回答 GitHub 上的用户问题", isOn: $position.answers).disabled(!usesGit && !position.answers).help(Text("先选一个使用 Git 的项目"))
                    Toggle("上网搜索和读网页", isOn: $position.web)
                    Toggle("写对外发布的内容和回复", isOn: $position.publishes)
                    Toggle("制作图片和视频", isOn: $position.makesMedia)
                    if position.publishes || position.makesMedia {
                        TextField("允许的链接", text: $position.links, prompt: Text(verbatim: "example.com, github.com/me"))
                    }
                } header: { Text("能力") } footer: {
                    Text("只打开这个岗位需要的。任何岗位都没有命令行、鼠标键盘和你的账号，不能付款、发邮件、改密码、删数据或签合同。除了自主发布，要对外的内容都会先交给你。")
                        .font(.caption).foregroundStyle(PelorusTheme.subtle).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                }
                if position.publishes { Section {
                    Toggle("自主发布到已连接的平台", isOn: $position.autonomous)
                    if position.autonomous {
                        Stepper("每天最多 \(position.postsPerDay) 条", value: $position.postsPerDay, in: 1...10)
                    }
                } header: { Text("自主发布") } footer: {
                    Text("打开后不再逐条问你：另一个 AI 会独立核对事实，通过后原文直接发布。它只回复在它的帖子下留言的人，不会 @ 别人或私信，链接和网页截图只限上面的地址。暂停排班会同时停止发布。")
                        .font(.caption).foregroundStyle(PelorusTheme.subtle).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                } }
            }
            .formStyle(.grouped)
            .onChange(of: position.projectPath) { _, path in position.testCommand = path.map(Position.testCommand) ?? "" }
            .onChange(of: position.codes) { _, on in if on, position.testCommand.isEmpty { position.testCommand = position.projectPath.map(Position.testCommand) ?? "" } }
            PaneLine()
            HStack {
                if let error = center.error { Text(verbatim: error).font(.caption).foregroundStyle(PelorusTheme.danger).lineLimit(2) }
                Spacer()
                Button("取消", role: .cancel) { center.error = nil; dismiss() }.keyboardShortcut(.cancelAction).buttonStyle(.studioSoft)
                Button("保存") {
                    var next = position
                    if source != .github { next.repository = "" }
                    if source != .analytics { next.analytics = "" }
                    if center.save(next) { dismiss() }
                }.buttonStyle(.pelorusPrimary)
                    .disabled(position.name.trimmingCharacters(in: .whitespaces).isEmpty || position.mission.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (position.codes || position.answers) && !usesGit)
            }
            .padding(16)
        }
        .frame(width: 580, height: 680)
    }
}

/// The first step of a new position: say what is needed, the AI fills in the form.
private struct PositionWish: View {
    let project: (name: String, path: String)?
    let done: (PositionDraft?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var wish = ""
    @State private var error: String?
    @State private var work: Task<Void, Never>?
    @FocusState private var focused: Bool

    private var examples: [String] {
        [String(localized: "推广我的产品，让更多合适的人下载"), String(localized: "每周一整理竞品的新功能和价格"),
         String(localized: "修复项目里的 Bug，每次开一个 PR"), String(localized: "回答用户在 GitHub 上提的问题"), String(localized: "每天早上汇总我这个行业的重要新闻")]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("你需要一个什么样的员工？").font(TypeScale.title)
            Text("用一句话说明。AI 会写好职责、目标、上班时间和需要的能力，你检查后再保存。").font(.callout).foregroundStyle(PelorusTheme.subtle)
            TextEditor(text: $wish).font(.body).scrollContentBackground(.hidden).focused($focused)
                .padding(10).frame(height: 96)
                .background(PelorusTheme.surface, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(focused ? PelorusTheme.accent : PelorusTheme.border))
                .accessibilityLabel(Text("你需要一个什么样的员工？"))
            VStack(alignment: .leading, spacing: 6) {
                ForEach(examples, id: \.self) { text in
                    Button { wish = text; focused = true } label: { Label { Text(verbatim: text) } icon: { Image(systemName: "arrow.up.left").font(.caption) } }
                        .buttonStyle(.plain).font(.callout).foregroundStyle(PelorusTheme.subtle)
                }
            }
            if let error { Text(verbatim: error).font(.caption).foregroundStyle(PelorusTheme.danger).textSelection(.enabled) }
            Spacer(minLength: 0)
            HStack(spacing: 10) {
                Button("自己填写") { done(nil) }.disabled(work != nil)
                Spacer()
                if work != nil { ProgressView().controlSize(.small); Text("正在起草…").font(.callout).foregroundStyle(PelorusTheme.subtle) }
                Button("取消", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("起草") { draft() }.buttonStyle(.pelorusPrimary).keyboardShortcut(.return, modifiers: .command)
                    .disabled(work != nil || wish.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .buttonStyle(.studioSoft)
        .padding(22).frame(width: 520, height: 400)
        .onAppear { focused = true }
        .onDisappear { work?.cancel() }
    }

    private func draft() {
        error = nil
        let text = wish, project = project
        work = Task {
            let result = await Task.detached { Result { try PositionDraft.make(text, project: project) } }.value
            guard !Task.isCancelled else { return }
            work = nil
            switch result {
            case .success(let draft): done(draft)
            case .failure(let failure): error = failure.localizedDescription
            }
        }
    }
}

private struct XConnectSheet: View {
    @ObservedObject private var center = PositionCenter.shared
    @Environment(\.dismiss) private var dismiss
    @State private var values = ["", "", "", ""]
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("连接 X").font(TypeScale.title)
            if center.channels.contains(Positions.x) {
                Text("已连接 @\(UserDefaults.standard.string(forKey: "positions.x.account") ?? "")")
                Button("断开连接", role: .destructive) { center.disconnect() }
            } else {
                Text("在 X 开发者后台建一个应用，权限选“Read and write”，再把“Keys and tokens”里的四个值贴到这里。它们只保存在这台 Mac 的钥匙串里，AI 看不到。X 按条收费：普通帖约 $0.015，带链接约 $0.20。")
                    .font(.callout).foregroundStyle(PelorusTheme.subtle).fixedSize(horizontal: false, vertical: true)
                Link("打开 X 开发者后台", destination: URL(string: "https://console.x.com")!)
                ForEach(Array(["API Key", "API Key Secret", "Access Token", "Access Token Secret"].enumerated()), id: \.offset) { index, name in
                    SecureField(name, text: $values[index], prompt: Text(verbatim: name)).studioField()
                }
            }
            if let error { Text(verbatim: error).font(.caption).foregroundStyle(PelorusTheme.danger).textSelection(.enabled) }
            HStack {
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
                if !center.channels.contains(Positions.x) {
                    Button("检查并连接") {
                        do {
                            let keys = try XKeys(key: values[0], secret: values[1], token: values[2], tokenSecret: values[3])
                            busy = true
                            Task { error = await center.connect(keys); busy = false; if error == nil { values = ["", "", "", ""] } }
                        } catch { self.error = error.localizedDescription }
                    }
                    .buttonStyle(.pelorusPrimary).disabled(busy || values.contains(""))
                }
            }
        }
        .buttonStyle(.studioSoft)
        .padding(22).frame(width: 480)
    }
}

private struct GoogleConnectSheet: View {
    @ObservedObject private var center = PositionCenter.shared
    @Environment(\.dismiss) private var dismiss
    @State private var client = ""
    @State private var secret = ""
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("连接 YouTube 和 Google Analytics").font(TypeScale.title)
            if let google = center.google {
                Text(google.channel.isEmpty ? "已连接，但没有 YouTube 频道" : "已连接频道：\(google.channel)")
                Button("断开连接", role: .destructive) { center.disconnectGoogle() }
            } else {
                Text("1. 在 Google Cloud 建一个项目，启用 YouTube Data API v3 和 Google Analytics Data API。\n2. 在“Google Auth Platform”里把应用设为正式发布，否则授权 7 天后失效。\n3. 建一个“桌面应用”客户端，把编号和密钥贴到这里。\n4. 点“登录”，在浏览器里选择有频道和统计权限的账号。\n授权只允许上传视频、看频道和看统计，只保存在这台 Mac 的钥匙串里，AI 看不到。")
                    .font(.callout).foregroundStyle(PelorusTheme.subtle).fixedSize(horizontal: false, vertical: true)
                Link("打开 Google Cloud", destination: URL(string: "https://console.cloud.google.com/auth/clients")!)
                TextField("客户端编号", text: $client, prompt: Text(verbatim: "….apps.googleusercontent.com")).studioField()
                SecureField("客户端密钥", text: $secret).studioField()
            }
            if let error { Text(verbatim: error).font(.caption).foregroundStyle(PelorusTheme.danger).textSelection(.enabled) }
            HStack {
                if busy { ProgressView().controlSize(.small); Text("在浏览器里完成登录").font(.caption).foregroundStyle(PelorusTheme.subtle) }
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
                if center.google == nil {
                    Button("登录") {
                        do {
                            let keys = try GoogleKeys(client: client, secret: secret)
                            busy = true
                            Task { error = await center.connect(keys); busy = false; if error == nil { secret = "" } }
                        } catch { self.error = error.localizedDescription }
                    }
                    .buttonStyle(.pelorusPrimary).disabled(busy || client.isEmpty || secret.isEmpty)
                }
            }
        }
        .buttonStyle(.studioSoft)
        .padding(22).frame(width: 520)
    }
}

private struct SocialConnectSheet: View {
    let service: SocialService
    @ObservedObject private var center = PositionCenter.shared
    @Environment(\.dismiss) private var dismiss
    @State private var values: [String]
    @State private var busy = false
    @State private var error: String?

    init(service: SocialService) {
        self.service = service
        _values = State(initialValue: service.fields.map { _ in "" })
    }

    private var steps: LocalizedStringKey {
        switch service {
        case .bluesky: return "在 Bluesky 设置里建一个应用专用密码，不要用账号密码。建议在个人资料里写明这是产品的自动账号。"
        case .mastodon: return "登录你的服务器，在“偏好设置 → 开发”里新建应用，权限勾选 read、write:media 和 write:statuses，再复制访问令牌。请先看服务器规则是否允许推广，并把账号标为机器人。"
        case .telegram: return "向 @BotFather 发送 /newbot 建一个机器人，把它设为你频道的管理员并允许发消息，再贴上令牌和频道名。"
        case .discord: return "在你自己的服务器里打开频道设置 → 整合 → Webhook，新建一个并复制网址。知道网址的人都能在这个频道发消息。"
        case .linkedin: return "在 LinkedIn 开发者后台建应用，添加“Share on LinkedIn”和“Sign In with LinkedIn using OpenID Connect”，再用后台的令牌工具生成令牌，权限选 openid、profile 和 w_member_social。会发到你的个人账号，令牌约 60 天后要换新。"
        case .instagram: return "需要 Instagram 专业账号，并连接到你的 Facebook 主页。在 Meta 开发者后台建应用，生成带 instagram_basic、instagram_content_publish 和 pages_read_engagement 权限的令牌，再贴上 Instagram 账号编号。只发视频。"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("连接 \(service.rawValue)").font(TypeScale.title)
            if let keys = center.social[service] {
                Text("已连接：\(keys.account)")
                Button("断开连接", role: .destructive) { center.disconnect(service) }
            } else {
                Text(steps).font(.callout).foregroundStyle(PelorusTheme.subtle).fixedSize(horizontal: false, vertical: true)
                Text("访问数据只保存在这台 Mac 的钥匙串里，AI 看不到。").font(.caption).foregroundStyle(PelorusTheme.tertiary)
                Link("打开 \(service.rawValue) 的页面", destination: service.setupPage)
                ForEach(Array(service.fields.enumerated()), id: \.offset) { index, field in
                    Group {
                        if field.secret { SecureField(field.name, text: $values[index], prompt: Text(verbatim: field.name)) }
                        else { TextField(field.name, text: $values[index], prompt: Text(verbatim: field.name)) }
                    }
                    .studioField()
                }
            }
            if let error { Text(verbatim: error).font(.caption).foregroundStyle(PelorusTheme.danger).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) }
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
                if center.social[service] == nil {
                    Button("检查并连接") {
                        do {
                            let keys = try SocialKeys(service, values)
                            busy = true
                            Task { error = await center.connect(keys); busy = false; if error == nil { values = values.map { _ in "" } } }
                        } catch { self.error = error.localizedDescription }
                    }
                    .buttonStyle(.pelorusPrimary).disabled(busy || values.contains(""))
                }
            }
        }
        .buttonStyle(.studioSoft)
        .padding(22).frame(width: 500)
    }
}
