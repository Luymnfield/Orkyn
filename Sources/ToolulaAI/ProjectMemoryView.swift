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

private struct ProjectMemoryEditor: View {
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

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("项目记忆", systemImage: "book.closed").font(.title2.bold())
                Text(verbatim: project).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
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
        .onAppear {
            do {
                project = try db.project(id: projectId)?.name ?? ""
                base = try db.projectMemory(projectId: projectId)
                draft = base?.text ?? ""
                history = try db.memoryHistory(projectId: projectId)
            } catch { issue = error.localizedDescription }
        }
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
