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
        var worktreeId: String?
        var autoFix: Bool?
        var provider: NativeAgent?
        var id: String { repo.lowercased() + (number.map { "#\($0)" } ?? "") }
        var finished: Bool { snapshot?.finished == true }
        var ready: Bool { cursor != nil || snapshot != nil }
        var isAutoFix: Bool { autoFix == true }
        var repairProvider: NativeAgent { provider ?? .claude }
    }
    private static let key = "github.subscriptions.v1"
    @Published private(set) var entries: [String: Subscription] = [:]
    @Published private(set) var errors: [String: String] = [:]
    @Published private(set) var repairs: [GitHubRepair] = []
    @Published private(set) var repairProgress: [String: GitHubRepairProgress] = [:]
    @Published private(set) var approvingRepairs: Set<String> = []
    @Published var repairError: String?
    private var jobs: [String: Task<Void, Never>] = [:]
    private let defaults: UserDefaults
    private let injectedDatabase: ToolulaDatabase?
    private var database: ToolulaDatabase? { injectedDatabase ?? CoreBridge.shared.database }

    init(defaults: UserDefaults = .standard, database: ToolulaDatabase? = nil) {
        self.defaults = defaults
        self.injectedDatabase = database
        if let data = defaults.data(forKey: Self.key),
           let saved = try? JSONDecoder().decode([String: Subscription].self, from: data) {
            entries = saved.filter { $0.key == $0.value.id }
        }
        reloadRepairs()
    }

    var pendingRepairs: [GitHubRepair] {
        repairs.filter { $0.status == .pending || $0.status == .preparing }
    }

    func repair(for repo: String, number: Int) -> GitHubRepair? {
        let matches = repairs.filter {
            $0.repo.caseInsensitiveCompare(repo) == .orderedSame && $0.number == number
        }
        return matches.first(where: { $0.status == .pending || $0.status == .preparing })
            ?? matches.first(where: { $0.status == .approved })
            ?? matches.first
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(entries) { defaults.set(data, forKey: Self.key) }
    }

    func reloadRepairs() {
        guard let db = database else { return }
        do {
            let list = try db.githubRepairs()
            var progress: [String: GitHubRepairProgress] = [:]
            for item in list where item.status == .approved {
                if let state = try? db.githubRepairProgress(for: item) {
                    progress[item.id] = state
                }
            }
            if list != repairs { repairs = list }
            if progress != repairProgress { repairProgress = progress }
        } catch {
            repairError = error.localizedDescription
        }
    }

    func resume() {
        if let watches = try? database?.githubWatches() {
            for watch in watches {
                let id = watch.id
                if var existing = entries[id] {
                    existing.worktreeId = watch.worktreeId ?? existing.worktreeId
                    existing.autoFix = watch.autoFix
                    existing.provider = watch.provider
                    if let snap = watch.snapshot { existing.snapshot = snap }
                    entries[id] = existing
                } else {
                    entries[id] = Subscription(
                        repo: watch.repo, number: watch.number,
                        snapshot: watch.snapshot, worktreeId: watch.worktreeId,
                        autoFix: watch.autoFix, provider: watch.provider
                    )
                }
            }
            persist()
        }
        reloadRepairs()
        for entry in entries.values where !entry.finished { start(entry, persistWatch: false) }
    }

    func stop(_ id: String) {
        let removed = entries[id]
        jobs.removeValue(forKey: id)?.cancel()
        entries[id] = nil
        errors[id] = nil
        persist()
        if let removed, let number = removed.number {
            try? database?.removeGitHubWatch(repo: removed.repo, number: number)
            reloadRepairs()
        }
    }

    func setAutoFix(_ enabled: Bool, for repo: String, number: Int, worktreeId: String?, provider: NativeAgent) {
        let id = GitHubWatch.id(repo: repo, number: number)
        guard var current = entries[id] else { return }
        current.autoFix = enabled
        current.provider = provider
        if let worktreeId { current.worktreeId = worktreeId }
        entries[id] = current
        persist()
        let watch = GitHubWatch(
            repo: current.repo, number: number,
            worktreeId: current.worktreeId, autoFix: enabled,
            provider: provider, snapshot: current.snapshot
        )
        try? database?.saveGitHubWatch(watch)
        reloadRepairs()
        // Restart so enabling auto-fix evaluates the current CI state immediately.
        if enabled {
            jobs.removeValue(forKey: id)?.cancel()
            start(current, persistWatch: false)
        }
    }

    func approveRepair(_ repair: GitHubRepair, provider: NativeAgent, worktreeId: String?,
                       onOpened: ((AgentSession) -> Void)? = nil) {
        guard let db = database, let manager = CoreBridge.shared.workspaces,
              approvingRepairs.insert(repair.id).inserted else { return }
        repairError = nil
        Task {
            defer {
                approvingRepairs.remove(repair.id)
                reloadRepairs()
            }
            do {
                let session = try await db.approveGitHubRepair(
                    id: repair.id, provider: provider, worktreeId: worktreeId, manager: manager
                )
                WorkbenchState.shared.reload()
                if let onOpened { onOpened(session) }
                ToastCenter.shared.show("已在隔离工作区开始修复", icon: "wrench.and.screwdriver")
            } catch {
                repairError = error.localizedDescription
            }
        }
    }

    func dismissRepair(_ repair: GitHubRepair) {
        do {
            try database?.dismissGitHubRepair(id: repair.id)
            repairError = nil
            reloadRepairs()
        } catch {
            repairError = error.localizedDescription
        }
    }

    func start(_ entry: Subscription, persistWatch: Bool = true) {
        let id = entry.id
        guard jobs[id] == nil, !entry.finished,
              let repo = GitHubRepository(remote: "https://github.com/" + entry.repo),
              repo.name == entry.repo else { return }
        var initial = entry
        if let number = entry.number, let db = database {
            if let existing = try? db.githubWatch(repo: entry.repo, number: number) {
                if !persistWatch {
                    initial.snapshot = existing.snapshot ?? initial.snapshot
                    initial.autoFix = existing.autoFix
                    initial.provider = existing.provider
                    initial.worktreeId = existing.worktreeId ?? initial.worktreeId
                } else {
                    try? db.saveGitHubWatch(GitHubWatch(
                        repo: entry.repo, number: number,
                        worktreeId: entry.worktreeId ?? existing.worktreeId,
                        autoFix: entry.autoFix ?? existing.autoFix,
                        provider: entry.provider ?? existing.provider,
                        snapshot: entry.snapshot ?? existing.snapshot
                    ))
                }
            } else {
                try? db.saveGitHubWatch(GitHubWatch(
                    repo: entry.repo, number: number,
                    worktreeId: entry.worktreeId,
                    autoFix: entry.isAutoFix,
                    provider: entry.repairProvider,
                    snapshot: entry.snapshot
                ))
            }
        }
        entries[id] = initial
        persist()
        jobs[id] = Task {
            let client = GitHubClient(repo: repo)
            while !Task.isCancelled, let current = entries[id] {
                do {
                    if let number = current.number {
                        let fresh = try await client.watchSnapshot(number: number)
                        try Task.checkCancellation()
                        guard entries[id] != nil else { jobs[id] = nil; return }
                        let changes: [PullRequestWatch.Change]
                        let createdRepair: GitHubRepair?
                        if let db = database {
                            var title = ""
                            var failedChecks: [String] = []
                            if db.shouldFetchRepairDetails(repo: current.repo, number: number, fresh: fresh) {
                                if let item = try? await client.item(number: number) {
                                    title = item.heading
                                    if let detail = try? await client.detail(item) {
                                        failedChecks = GitHubRepair.failedCheckSummaries(from: detail)
                                    }
                                }
                                try Task.checkCancellation()
                                guard entries[id] != nil else { jobs[id] = nil; return }
                            }
                            let outcome = try db.recordPullRequestWatchUpdate(
                                repo: current.repo, number: number, fresh: fresh,
                                title: title, failedChecks: failedChecks
                            )
                            _ = try? Positions(store: db).ingestWatchEvents(
                                repo: current.repo, number: number, fresh: fresh,
                                changes: outcome.changes
                            )
                            changes = outcome.changes
                            createdRepair = outcome.repair
                            entries[id]?.snapshot = (try? db.githubWatch(repo: current.repo, number: number))?.snapshot ?? fresh.baseline(after: current.snapshot)
                            reloadRepairs()
                        } else {
                            changes = fresh.changes(since: current.snapshot)
                            createdRepair = nil
                            entries[id]?.snapshot = fresh.baseline(after: current.snapshot)
                        }
                        if !changes.isEmpty {
                            entries[id]?.changes = changes
                            let message = changes.map(\.label).joined(separator: " · ")
                            Notifier.send(title: id, body: message)
                            ToastCenter.shared.show("\(id) · \(message)")
                        }
                        if createdRepair != nil {
                            let message = String(localized: "检查未通过，已生成待审批修复任务")
                            Notifier.send(title: id, body: message)
                            ToastCenter.shared.show("\(id) · \(message)")
                        }
                    } else {
                        guard let db = database else { throw GitHubIssue.failed }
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
    var worktreeId: String? = nil
    @ObservedObject private var monitor = GitHubMonitor.shared
    var body: some View {
        let target = GitHubMonitor.Subscription(repo: repo, number: number, worktreeId: worktreeId)
        let active = monitor.entries[target.id]
        VStack(alignment: .leading, spacing: 6) {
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
            if let number, let active, !active.finished {
                HStack(spacing: 10) {
                    Toggle(isOn: Binding(
                        get: { active.isAutoFix },
                        set: { on in
                            if on { Notifier.requestPermission() }
                            monitor.setAutoFix(on, for: repo, number: number,
                                               worktreeId: worktreeId, provider: active.repairProvider)
                        }
                    )) {
                        Text("CI 失败时生成修复任务")
                    }.toggleStyle(.switch).controlSize(.small).fixedSize()
                    if active.isAutoFix {
                        Picker("编程助手", selection: Binding(
                            get: { active.repairProvider },
                            set: { chosen in
                                monitor.setAutoFix(true, for: repo, number: number,
                                                   worktreeId: worktreeId, provider: chosen)
                            }
                        )) {
                            ForEach(AgentPreferences.offered, id: \.self) { cli in
                                Text(verbatim: cli.name).tag(cli)
                            }
                        }.labelsHidden().controlSize(.small).fixedSize()
                    }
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
                if active?.isAutoFix == true {
                    Text("检查失败时只生成一条待审批任务；批准后再创建隔离工作区修复并复测。换提交、合并、关闭或关闭开关会自动停止。")
                        .font(.caption).foregroundStyle(PelorusTheme.subtle).fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("Orkyn 运行时每分钟检查一次，合并或关闭后停止。")
                        .font(.caption).foregroundStyle(PelorusTheme.subtle).fixedSize(horizontal: false, vertical: true)
                }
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
