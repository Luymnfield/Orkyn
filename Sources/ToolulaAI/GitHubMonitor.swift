import SwiftUI
import ToolulaCore

/// App-owned jobs survive window changes. Cancelling removes the job before an in-flight read can enqueue work.
@MainActor
final class GitHubMonitor: ObservableObject {
    static let shared = GitHubMonitor()
    struct Subscription: Identifiable, Codable, Equatable {
        let repo: String
        let number: Int?
        var cursor: Int64?
        var snapshot: PullRequestWatch?
        var changes: [PullRequestWatch.Change] = []
        var id: String { repo.lowercased() + (number.map { "#\($0)" } ?? "") }
        var finished: Bool { snapshot?.finished == true }
        var ready: Bool { cursor != nil || snapshot != nil }
    }
    private static let key = "github.subscriptions.v1"
    @Published private(set) var entries: [String: Subscription] = [:]
    @Published private(set) var errors: [String: String] = [:]
    private var jobs: [String: Task<Void, Never>] = [:]
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.key),
           let saved = try? JSONDecoder().decode([String: Subscription].self, from: data) {
            entries = saved.filter { $0.key == $0.value.id }
        }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(entries) { defaults.set(data, forKey: Self.key) }
    }

    func resume() {
        for entry in entries.values where !entry.finished { start(entry) }
    }

    func stop(_ id: String) {
        jobs.removeValue(forKey: id)?.cancel()
        entries[id] = nil
        errors[id] = nil
        persist()
    }

    func start(_ entry: Subscription) {
        let id = entry.id
        guard jobs[id] == nil, !entry.finished,
              let repo = GitHubRepository(remote: "https://github.com/" + entry.repo),
              repo.name == entry.repo else { return }
        entries[id] = entry
        persist()
        jobs[id] = Task {
            let client = GitHubClient(repo: repo)
            while !Task.isCancelled, let current = entries[id] {
                do {
                    if let number = current.number {
                        let fresh = try await client.watchSnapshot(number: number)
                        try Task.checkCancellation()
                        let changes = fresh.changes(since: current.snapshot)
                        entries[id]?.snapshot = fresh.baseline(after: current.snapshot)
                        if !changes.isEmpty {
                            entries[id]?.changes = changes
                            let message = changes.map(\.label).joined(separator: " · ")
                            Notifier.send(title: id, body: message)
                            ToastCenter.shared.show("\(id) · \(message)")
                        }
                    } else {
                        guard let db = CoreBridge.shared.database else { throw GitHubIssue.failed }
                        guard try db.githubTrigger(repo: entry.repo) != nil else { stop(id); return }
                        let batch = try await client.newComments(after: current.cursor)
                        try Task.checkCancellation()
                        let count = batch.cursor == current.cursor ? 0 : try db.ingestGitHub(batch)
                        entries[id]?.cursor = batch.cursor
                        if count > 0 {
                            BotOrchestrator.shared.reload()
                            Notifier.send(title: entry.repo, body: String(localized: "\(count) 件事在等你"))
                        }
                    }
                    if errors[id] != nil { errors[id] = nil }
                    if entries[id] != current { persist() }
                    if entries[id]?.finished == true { jobs[id] = nil; return }
                } catch {
                    guard !Task.isCancelled else { return }
                    errors[id] = error.localizedDescription
                }
                try? await Task.sleep(for: .seconds(errors[id] == nil ? 60 : 300))
            }
        }
    }
}

private extension PullRequestWatch.Change {
    var label: String {
        switch self {
        case .merged: return String(localized: "PR 已合并")
        case .closed: return String(localized: "PR 已关闭")
        case .conflict: return String(localized: "与目标分支有冲突")
        case .failed: return String(localized: "检查未通过")
        case .passed: return String(localized: "检查已通过")
        case .approved: return String(localized: "评审已批准")
        case .changesRequested: return String(localized: "评审要求修改")
        case .review: return String(localized: "有新评审")
        case .comment: return String(localized: "有新评论")
        case .commit: return String(localized: "有新提交")
        case .ready: return String(localized: "可审查")
        case .draft: return String(localized: "PR 草稿")
        }
    }
}

struct GitHubWatchControl: View {
    let repo: String
    let number: Int?
    @ObservedObject private var monitor = GitHubMonitor.shared
    var body: some View {
        let target = GitHubMonitor.Subscription(repo: repo, number: number)
        let active = monitor.entries[target.id]
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Toggle(isOn: Binding(get: { active != nil }, set: { on in
                    if on {
                        Notifier.requestPermission()
                        monitor.start(target)
                    } else { monitor.stop(target.id) }
                })) {
                    Text(number == nil ? "自动接收新留言" : "跟踪这个 PR")
                }.toggleStyle(.switch).controlSize(.small).fixedSize()
                if active != nil && active?.ready != true && monitor.errors[target.id] == nil {
                    ProgressView().controlSize(.mini)
                }
                if let active, !active.changes.isEmpty {
                    Text(verbatim: active.changes.map(\.label).joined(separator: " · ")).font(.caption)
                }
            }
            if let error = monitor.errors[target.id] {
                Text(verbatim: error).foregroundStyle(PelorusTheme.amber).font(.caption)
                Button("重试") {
                    if let active { monitor.stop(target.id); monitor.start(active) }
                }
            } else if number == nil {
                Text("需要已登录的 gh。首次同步跳过历史留言，之后每分钟检查一次。只接收未编辑的新留言，任务仍需批准。")
                    .font(.caption).foregroundStyle(PelorusTheme.subtle).fixedSize(horizontal: false, vertical: true)
            } else if active != nil {
                Text("Orkyn 运行时每分钟检查一次，合并或关闭后停止。").font(.caption).foregroundStyle(PelorusTheme.subtle)
            }
        }
    }
}

struct GitHubWatchMenu: View {
    @ObservedObject private var monitor = GitHubMonitor.shared
    var body: some View {
        let items = monitor.entries.values.filter { $0.number != nil }.sorted { $0.id < $1.id }
        if !items.isEmpty {
            Menu {
                ForEach(items) { item in
                    Section {
                        if let url = URL(string: "https://github.com/\(item.repo)/pull/\(item.number ?? 0)") {
                            Link(destination: url) { Text(verbatim: item.id) }
                        }
                        if let error = monitor.errors[item.id] { Text(verbatim: error) }
                        else if !item.changes.isEmpty { Text(verbatim: item.changes.map(\.label).joined(separator: " · ")) }
                        Button(item.finished ? "移除记录" : "停止跟踪") { monitor.stop(item.id) }
                    }
                }
            } label: { Image(systemName: "bell.badge") }
                .fixedSize().accessibilityLabel(Text("跟踪的 PR"))
        }
    }
}
