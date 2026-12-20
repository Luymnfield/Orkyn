import SwiftUI
import ToolulaCore

struct BotDelegationSheet: View {
    let bot: BotRecord
    @ObservedObject var bots: BotOrchestrator
    @Environment(\.dismiss) private var dismiss
    @State private var allowed: Set<String> = []
    @State private var issue: String?

    private var candidates: [BotRecord] {
        bots.bots.filter {
            $0.id != bot.id && bot.projectId != nil && $0.projectId == bot.projectId &&
            $0.runner.executableName != nil && ($0.enabled || allowed.contains($0.id))
        }.sorted { $0.name < $1.name }
    }

    private var groups: [[BotDelegation]] {
        let rows = bots.delegations.filter { $0.sourceID == bot.id && !$0.superseded }
        return Dictionary(grouping: rows, by: \.parent).values.sorted {
            ($0.first?.run.startedAt ?? .distantPast) > ($1.first?.run.startedAt ?? .distantPast)
        }
    }

    private func refresh() {
        do { allowed = try bots.teamIDs(bot.id) }
        catch { issue = error.localizedDescription }
    }

    private func membership(_ target: BotRecord) -> Binding<Bool> {
        Binding(get: { allowed.contains(target.id) }, set: { value in
            do {
                try bots.setTeammate(bot.id, target: target.id, allowed: value)
                issue = nil
            } catch { issue = error.localizedDescription }
            refresh()
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label("任务委派", systemImage: "person.2").font(.title2.weight(.semibold))
                Text(verbatim: bot.name).foregroundStyle(PelorusTheme.subtle).lineLimit(1)
                Spacer()
                SheetCloseButton()
            }
            Text("勾选同一项目的接收方。每项委派都需你确认，接收方只使用自己的记忆和权限。")
                .font(.callout).foregroundStyle(PelorusTheme.subtle).fixedSize(horizontal: false, vertical: true)
            AdaptiveScroll {
                VStack(alignment: .leading, spacing: 12) {
                    if candidates.isEmpty {
                        Text("请先在同一项目启用另一个命令行 Bot。").foregroundStyle(.secondary)
                    } else {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 240))], alignment: .leading, spacing: 8) {
                            ForEach(candidates) { target in
                                Toggle(isOn: membership(target)) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(verbatim: target.name).fontWeight(.medium)
                                        Text(verbatim: target.runner.displayName + " · " + target.id)
                                            .font(.caption).foregroundStyle(PelorusTheme.subtle)
                                    }.lineLimit(1)
                                }
                                .toggleStyle(.checkbox).frame(maxWidth: .infinity, alignment: .leading)
                                .padding(12).pelorusCard(elevated: false, cornerRadius: 10)
                            }
                        }
                    }
                    Text("委派汇总").font(.headline).padding(.top, 6)
                    if groups.isEmpty {
                        Text("主管 Bot 提出任务后，可在这里审阅和追踪结果。").foregroundStyle(.secondary)
                    }
                    ForEach(groups, id: \.first?.parent) { group in
                        report(group)
                    }
                }.padding(2)
            }
            if let error = issue ?? bots.lastError {
                Text(verbatim: error).foregroundStyle(PelorusTheme.danger).font(.caption).textSelection(.enabled)
            }
        }
        .padding(24).frame(width: 620).frame(minHeight: 240, maxHeight: 640)
        .background(PelorusTheme.canvas).tint(PelorusTheme.accent)
        .toastHost()
        .onAppear(perform: refresh)
        .onChange(of: bots.bots) { _, _ in refresh() }
    }

    private func report(_ rows: [BotDelegation]) -> some View {
        let finished = rows.allSatisfy { $0.run.finishedAt != nil }
        let completed = rows.filter { $0.run.status == .completed }.count
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(verbatim: rows.first?.parent ?? "").font(.caption.monospaced())
                Spacer()
                Text(finished ? "待验收" : "进行中").font(.caption.weight(.medium))
                Text("已完成").font(.caption)
                Text(verbatim: "\(completed)/\(rows.count)").font(.caption.monospacedDigit())
            }.foregroundStyle(PelorusTheme.subtle)
            if let summary = rows.first?.parentSummary, !summary.isEmpty {
                Text(verbatim: summary).font(.callout).lineLimit(3).textSelection(.enabled)
            }
            ForEach(rows) { item in
                Divider().opacity(0.35)
                HStack {
                    Text(verbatim: item.target).font(.headline)
                    Text(verbatim: item.run.botId).font(.caption.monospaced()).foregroundStyle(.secondary)
                    Spacer()
                    if item.awaitingApproval {
                        Text("待确认").font(.caption).foregroundStyle(PelorusTheme.amber)
                        Button("拒绝") { bots.rejectQueuedRun(item.run) }
                        Button("后台运行") { bots.approveBackground(item.run) }
                            .buttonStyle(.pelorusPrimary).disabled(!allowed.contains(item.run.botId) || !candidates.contains { $0.id == item.run.botId && $0.enabled })
                    } else {
                        Text(status(item)).font(.caption.weight(.medium))
                            .foregroundStyle(item.run.status == .failed ? PelorusTheme.danger : PelorusTheme.accentText)
                    }
                }.controlSize(.small)
                Text(verbatim: item.task).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                if item.run.summary != item.task && [.completed, .failed].contains(item.run.status) {
                    Text(verbatim: item.run.summary).textSelection(.enabled)
                        .font(.callout).foregroundStyle(PelorusTheme.subtle)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }.padding(16).pelorusCard(elevated: true, cornerRadius: 10)
    }

    private func status(_ item: BotDelegation) -> LocalizedStringKey {
        switch item.run.status {
        case .running: return "正在运行"
        case .queued: return item.waitingCredit ? "等待 Claude 余额恢复" : "排队中"
        case .needsUser: return "待确认"
        case .completed: return "已完成"
        case .failed: return "执行失败"
        case .cancelled: return "已取消"
        }
    }
}
