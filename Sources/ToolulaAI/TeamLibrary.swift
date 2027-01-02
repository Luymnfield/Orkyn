import SwiftUI
import ToolulaCore

struct TeamArtifact: Identifiable {
    let id: String, member: String, name: String, title: String, text: String
    let date: Date
    var file: URL?

    func matches(_ search: String, owner: String) -> Bool {
        (owner.isEmpty || owner == member) && (search.isEmpty || [name, title, text, id].contains { $0.localizedCaseInsensitiveContains(search) })
    }

    static func collect(_ db: ToolulaDatabase, history: MemberHistory) throws -> [Self] {
        let positions = Positions(store: db)
        let chats = try history.read()
        let members = try positions.all().map(TeamMember.job) + db.listBots().map(TeamMember.bot)
        var results: [Self] = []
        for m in members {
            func append(_ key: String, _ title: String, _ text: String, _ date: Date, file: URL? = nil) {
                results.append(Self(id: m.id + "/" + key, member: m.id, name: m.name, title: title, text: text, date: date, file: file))
            }
            // Work that was handed over has its result in the workflow, not in the conversation.
            for turn in chats[m.id] ?? [] where turn.workflow == nil { append(turn.id.uuidString, turn.question, turn.reply, turn.date) }
            switch m {
            case .job(let job):
                for shift in try positions.shifts(job.id) where !shift.report.isEmpty {
                    append(shift.id, String(localized: "工作报告"), shift.report, shift.finishedAt ?? shift.startedAt)
                }
                let folder = positions.folder(job)
                let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]
                if let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: Array(keys),
                                                             options: [.skipsHiddenFiles, .skipsPackageDescendants]) {
                    for case let file as URL in files.prefix(500) {
                        guard let attrs = try? file.resourceValues(forKeys: keys), attrs.isRegularFile == true,
                              attrs.isSymbolicLink != true, file.resolvingSymlinksInPath().path.hasPrefix(folder.resolvingSymlinksInPath().path + "/") else { continue }
                        let path = String(file.path.dropFirst(folder.path.count + 1))
                        append("file/" + path, file.lastPathComponent, path, attrs.contentModificationDate ?? .distantPast, file: file)
                    }
                }
            case .bot(let bot):
                for run in try db.listBotRuns(botId: bot.id, limit: 100) where run.status == .completed {
                    append(run.id, run.triggerReason, run.summary, run.finishedAt ?? run.startedAt)
                }
            }
        }
        return results.sorted { $0.date > $1.date }
    }
}

struct TeamKnowledge {
    var memory = false
    var personal = false
    var skill: UUID?

    func reference(shared: Bool, preferences: String, journal: String, skills: [Skill]) -> String {
        var pieces: [String] = []
        if memory && shared { pieces.append(String(preferences.prefix(1800))) }
        if personal { pieces.append(String(journal.prefix(2000))) }
        if let skill, let chosen = skills.first(where: { $0.enabled && $0.id == skill }) {
            pieces.append(chosen.name + "\n" + chosen.instructions.prefix(4000))
        }
        return pieces.filter { !$0.isEmpty }.joined(separator: "\n\n")
    }
}

extension TeamMember {
    func journal(_ db: ToolulaDatabase) throws -> String {
        switch self {
        case .bot(let b): return try db.getBot(selector: b.id)?.memoryJournal ?? ""
        case .job(let p):
            let roles = Positions(store: db)
            return try (roles.messages(p.id).map(\.text) + roles.notes(p.id)).joined(separator: "\n")
        }
    }
}

struct TeamLibrary: View {
    @Environment(\.dismiss) private var dismiss
    @State var owner = ""
    @State private var section = 0
    @State private var search = ""
    @State private var results: [TeamArtifact] = []
    @State private var loading = true
    @State private var problem: String?
    @ObservedObject private var positions = PositionCenter.shared
    @ObservedObject private var bots = BotOrchestrator.shared

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Text("团队资料").font(TypeScale.title)
                Spacer()
                Picker("", selection: $section) {
                    Text("成果").tag(0)
                    Text("记忆").tag(1)
                    Text("技能").tag(2)
                }.labelsHidden().pickerStyle(.segmented).frame(width: 290)
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if section == 0 {
                HStack {
                    TextField("搜索成果", text: $search).studioField()
                    Picker("成员", selection: $owner) {
                        Text("全部成员").tag("")
                        ForEach(positions.positions.map(TeamMember.job) + bots.bots.map(TeamMember.bot)) { m in
                            Text(verbatim: m.label).tag(m.id)
                        }
                    }.frame(width: 270)
                }
                if let problem { Text(verbatim: problem).foregroundStyle(PelorusTheme.amber) }
                let filtered = results.filter { $0.matches(search, owner: owner) }
                if loading { ProgressView() }
                else if filtered.isEmpty { Text("暂无成果").foregroundStyle(.secondary) }
                ScrollView {
                    LazyVStack(alignment: .leading) {
                        ForEach(filtered) { item in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(verbatim: item.name + " · " + item.date.formatted() + " · " + item.id)
                                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                                DisclosureGroup {
                                    Text(verbatim: item.text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                                } label: { Text(verbatim: item.title).lineLimit(2).font(.headline) }
                                if let file = item.file {
                                    Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([file]) }
                                }
                            }.padding(14).pelorusCard()
                        }
                    }.padding(2)
                }
            } else if section == 1 {
                MemoryView()
            } else {
                HStack { SkillList().frame(width: 210); Divider(); SkillsView() }
            }
        }.padding(22).frame(width: 750, height: 565).task {
            defer { loading = false }
            guard let db = CoreBridge.shared.database else { return }
            let history = MemberHistory(file: AppPaths.dataFile("member-chats.json"))
            do { results = try await Task.detached(priority: .utility) { try TeamArtifact.collect(db, history: history) }.value }
            catch { problem = error.localizedDescription }
        }
    }
}
