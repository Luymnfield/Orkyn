import SwiftUI
import ToolulaCore

struct ProjectMemoryButton: View {
    let projectId: String
    var compact = false
    @State private var visible = false

    var body: some View {
        Button { visible = true } label: {
            if compact {
                Image(systemName: "book.closed").frame(width: 22, height: 22)
            } else {
                Label("项目记忆", systemImage: "book.closed")
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("项目记忆")).help(Text("项目记忆"))
        .sheet(isPresented: $visible) {
            if let db = CoreBridge.shared.database {
                ProjectMemoryEditor(projectId: projectId, db: db).id(projectId)
            }
        }
    }
}

struct ProjectMemoryEditor: View {
    let projectId: String
    let db: ToolulaDatabase
    @Environment(\.dismiss) private var dismiss
    @State private var project = ""
    @State private var history: [ProjectMemory] = []
    @State private var base: ProjectMemory?
    @State private var draft = ""
    @State private var issue: String?
    @State private var confirming = false
    @State private var conflict: ProjectMemory?
    @State private var showCandidates = false
    @State private var candidateCount = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("项目记忆", systemImage: "book.closed").font(.title2.bold())
                Text(verbatim: project).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                if candidateCount > 0 {
                    Button { showCandidates = true } label: {
                        Label("记忆候选 (\(String(candidateCount)))", systemImage: "sparkles")
                    }
                    .buttonStyle(.studioSoft)
                    .controlSize(.small)
                }
                if !history.isEmpty {
                    Menu("历史版本") {
                        ForEach(history) { version in
                            Button("#\(version.revision) · \(version.updatedAt?.formatted() ?? "")") { draft = version.text }
                        }
                    }.fixedSize()
                }
            }
            Text("保存后，本项目所有工作区的新编程请求都会附带这些内容，所选助手可见。请勿填写密钥。")
                .font(.callout).foregroundStyle(.secondary)
            TextEditor(text: $draft).font(.body.monospaced()).scrollContentBackground(.hidden)
                .padding(10).background(PelorusTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: 10))
                .overlay(alignment: .topLeading) {
                    if draft.isEmpty {
                        Text("记录架构约定、关键决策和验收命令…").foregroundStyle(.secondary)
                            .padding(14).allowsHitTesting(false)
                    }
                }
            if let issue {
                Text(verbatim: issue).foregroundStyle(PelorusTheme.amber).textSelection(.enabled)
            }
            if let conflict {
                ScrollView {
                    Text(verbatim: conflict.text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: 90)
                Button("保留草稿，基于最新版本编辑") {
                    base = conflict
                    self.conflict = nil
                    issue = nil
                }
            }
            HStack {
                if let base { Text(verbatim: "#\(base.revision)  ·  \(draft.count) / \(ProjectMemory.limit)").monospacedDigit() }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    if draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { confirming = true }
                    else { save() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(base == nil || draft == base?.text || draft.count > ProjectMemory.limit || conflict != nil)
                .confirmationDialog("清空项目记忆及历史版本？", isPresented: $confirming, titleVisibility: .visible) {
                    Button("清空", role: .destructive) { save() }
                }
            }
        }
        .padding(22).frame(width: 580, height: 490)
        .onAppear { reload() }
        .sheet(isPresented: $showCandidates) {
            ProjectMemoryCandidatesSheet(projectId: projectId, db: db) { updated in
                base = updated
                draft = updated.text
                conflict = nil
                issue = nil
                reload()
            }
        }
    }

    private func reload() {
        do {
            project = try db.project(id: projectId)?.name ?? ""
            base = try db.projectMemory(projectId: projectId)
            draft = base?.text ?? ""
            history = try db.memoryHistory(projectId: projectId)
            candidateCount = (try? db.memoryCandidates(projectId: projectId).count) ?? 0
        } catch { issue = error.localizedDescription }
    }

    private func save() {
        guard let base else { return }
        do {
            try db.saveProjectMemory(draft, projectId: projectId, revision: base.revision)
            dismiss()
        } catch {
            issue = error.localizedDescription
            if let latest = try? db.projectMemory(projectId: projectId), latest.revision != base.revision {
                conflict = latest
                history = (try? db.memoryHistory(projectId: projectId)) ?? []
            }
        }
    }
}

struct AutomaticProgressRow: View {
    let item: AgentProgress
    var role: String? = nil

    private var status: LocalizedStringKey {
        switch item.state {
        case .running: return "运行中"
        case .returned: return "已回复，待核实"
        case .waitingCredit: return "等待 Claude 余额恢复"
        case .failed: return "执行失败"
        case .interrupted: return "执行器中断，请核对改动"
        case .cancelled: return "已取消"
        case .declined: return "已拒绝"
        case .transferred: return "已交接"
        }
    }

    var body: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 6) {
                if !item.lastResponse.isEmpty { Text(verbatim: item.lastResponse).fixedSize(horizontal: false, vertical: true) }
                if !item.files.isEmpty { Text(verbatim: item.files.joined(separator: "\n")).monospaced() }
                Text("工具调用成功 \(String(item.succeeded)) · 失败 \(String(item.failed)) · 结果未知 \(String(item.unresolved))")
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(10).textSelection(.enabled)
            .background(PelorusTheme.surfaceMuted, in: RoundedRectangle(cornerRadius: 8))
        } label: {
            HStack {
                if let role { Text(verbatim: role).fontWeight(.semibold).lineLimit(1) }
                Label("自动进度", systemImage: "clock.arrow.circlepath").foregroundStyle(.secondary)
                Text(verbatim: item.provider.name)
                Text(status).foregroundStyle([.failed, .interrupted].contains(item.state) ? PelorusTheme.amber : PelorusTheme.accentText)
                Spacer()
                Text(item.date, style: .relative).foregroundStyle(.secondary)
            }
        }.font(.caption)
    }
}

struct SessionProgressView: View {
    let session: UUID
    @State private var entries: [AgentProgress] = []
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("自动进度").font(.headline)
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if let error { Text(verbatim: error).foregroundStyle(PelorusTheme.amber) }
            ScrollView {
                if entries.isEmpty { Text("等待助手输出…").foregroundStyle(.secondary) }
                VStack(spacing: 12) {
                    ForEach(entries) { AutomaticProgressRow(item: $0) }
                }
            }
        }.padding(20).frame(width: 560, height: 410)
        .task(id: session) {
            while !Task.isCancelled {
                do {
                    entries = try CoreBridge.shared.database?.agentProgress(session: session) ?? []
                    try await Task.sleep(for: .seconds(2))
                } catch is CancellationError { return }
                catch { self.error = error.localizedDescription; return }
            }
        }
    }
}

struct ProjectMemoryCandidatesSheet: View {
    let projectId: String
    let db: ToolulaDatabase
    var onSaved: ((ProjectMemory) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var projectName = ""
    @State private var base: ProjectMemory?
    @State private var candidates: [ProjectMemoryCandidate] = []
    @State private var drafts: [String: String] = [:]
    @State private var selected: Set<String> = []
    @State private var issue: String?
    @State private var conflicted = false

    private func categoryLabel(_ category: ProjectMemoryCandidate.Category) -> String {
        switch category {
        case .verification: return String(localized: "验收命令")
        case .decision: return String(localized: "关键决策")
        case .convention: return String(localized: "项目约定")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("记忆候选", systemImage: "sparkles").font(.title2.bold())
                if !projectName.isEmpty {
                    Text(verbatim: projectName).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Button("刷新") { load() }.buttonStyle(.studioSoft).controlSize(.small)
            }
            Text("以下候选提炼自已合并的验收成果，仅供参考。确认加入后才会写入项目记忆，共享给本项目所有助手。")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let issue {
                HStack(spacing: 8) {
                    Text(verbatim: issue).foregroundStyle(PelorusTheme.amber).textSelection(.enabled)
                    if conflicted {
                        Spacer()
                        Button("重新加载") { load() }.buttonStyle(.studioSoft).controlSize(.small)
                    }
                }
                .font(.caption)
            }
            if candidates.isEmpty {
                ContentUnavailableView(
                    "暂无待确认的项目记忆候选",
                    systemImage: "checkmark.circle",
                    description: Text("合并新的 Fleet 任务后，这里会自动提取可复用的决策和验收命令。")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(spacing: 10) {
                        ForEach(candidates) { item in
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(spacing: 8) {
                                    Toggle(isOn: Binding(
                                        get: { selected.contains(item.id) },
                                        set: { on in
                                            if on { selected.insert(item.id) } else { selected.remove(item.id) }
                                        }
                                    )) {
                                        Text(verbatim: categoryLabel(item.category))
                                            .font(.caption2.weight(.semibold))
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 2)
                                            .background(PelorusTheme.accent.opacity(0.12), in: Capsule())
                                            .foregroundStyle(PelorusTheme.accentText)
                                    }
                                    .toggleStyle(.checkbox)
                                    Text(verbatim: item.source)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                    Spacer()
                                    Button("忽略") { dismissCandidate(item) }
                                        .buttonStyle(.plain)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                TextField("编辑后再加入项目记忆", text: Binding(
                                    get: { drafts[item.id] ?? item.text },
                                    set: { drafts[item.id] = $0 }
                                ), axis: .vertical)
                                .textFieldStyle(.plain)
                                .font(.callout)
                                .padding(8)
                                .background(PelorusTheme.canvas, in: RoundedRectangle(cornerRadius: 8))
                                .overlay(RoundedRectangle(cornerRadius: 8).stroke(PelorusTheme.border))
                            }
                            .padding(12)
                            .pelorusCard(elevated: true, cornerRadius: 10)
                        }
                    }
                    .padding(2)
                }
            }
            HStack {
                if let base {
                    Text(verbatim: "#\(base.revision) · \(base.text.count) / \(ProjectMemory.limit)")
                        .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("加入所选 (\(String(selected.count)))") { saveSelected() }
                    .buttonStyle(.pelorusPrimary)
                    .disabled(selected.isEmpty || base == nil || conflicted)
            }
        }
        .padding(22)
        .frame(width: 620, height: 500)
        .onAppear { load() }
    }

    private func load() {
        do {
            projectName = try db.project(id: projectId)?.name ?? ""
            base = try db.projectMemory(projectId: projectId)
            let list = try db.memoryCandidates(projectId: projectId)
            candidates = list
            for item in list where drafts[item.id] == nil {
                drafts[item.id] = item.text
            }
            selected = selected.intersection(Set(list.map(\.id)))
            issue = nil
            conflicted = false
        } catch {
            issue = error.localizedDescription
        }
    }

    private func dismissCandidate(_ item: ProjectMemoryCandidate) {
        do {
            try db.dismissMemoryCandidate(projectId: projectId, fingerprint: item.id)
            candidates.removeAll { $0.id == item.id }
            selected.remove(item.id)
            drafts[item.id] = nil
            issue = nil
        } catch {
            issue = error.localizedDescription
        }
    }

    private func saveSelected() {
        guard let base else { return }
        let chosen = candidates.filter { selected.contains($0.id) }
            .map { (drafts[$0.id] ?? $0.text).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !chosen.isEmpty else { return }
        do {
            let updated = try db.appendProjectMemory(chosen, projectId: projectId, revision: base.revision)
            onSaved?(updated)
            dismiss()
        } catch {
            issue = error.localizedDescription
            if let latest = try? db.projectMemory(projectId: projectId), latest.revision != base.revision {
                conflicted = true
            }
        }
    }
}
