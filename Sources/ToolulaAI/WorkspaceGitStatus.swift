import SwiftUI
import ToolulaCore

/// Branch, pull request and port state of every workspace in the sidebar.
@MainActor
final class WorkspaceGitStatus: ObservableObject {
    static let shared = WorkspaceGitStatus()
    @Published private(set) var facts: [String: WorkspaceGitFacts] = [:]
    @Published private(set) var pulls: [String: [PullRequestStatus]] = [:]
    @Published private(set) var ports: [String: [ListeningPort]] = [:]

    private struct Remote { var asked: [String]; var date: Date; var wait: TimeInterval; var found: [PullRequestStatus] }
    private var remotes: [String: Remote] = [:]

    /// Git and ports come from this Mac. GitHub is asked once a minute, or at once after a push or a branch change.
    func observe(_ workbench: WorkbenchState) async {
        while !Task.isCancelled {
            let active = NSApplication.shared.isActive
            if active || !workbench.activeAgents.isEmpty || facts.isEmpty {
                await refresh(workbench)
                await WorkspaceTidier.tick(workbench)
            }
            try? await Task.sleep(for: .seconds(active ? 10 : 30))
        }
    }

    func refresh(_ workbench: WorkbenchState, now: Bool = false) async {
        let projects = workbench.projects, trees = workbench.worktrees
        let git = Set(projects.filter { $0.kind == .git }.map(\.id))
        let (latest, open) = await Task.detached(priority: .utility) {
            var latest: [String: WorkspaceGitFacts] = [:]
            for tree in trees where git.contains(tree.projectId) { latest[tree.id] = try? GitWorkbench(root: tree.path).facts() }
            return (latest, TerminalManager.shared.detectListeningPorts(in: trees))
        }.value
        guard !Task.isCancelled else { return }
        let before = facts
        if latest != facts { facts = latest }
        if open != ports { ports = open }

        await withTaskGroup(of: Void.self) { group in
            for project in projects where git.contains(project.id) {
                let mine = trees.filter { $0.projectId == project.id }
                let pushed = mine.contains { tree in
                    guard let old = before[tree.id], let new = latest[tree.id] else { return false }
                    return new.branch == old.branch && new.ahead < old.ahead
                }
                group.addTask { await self.lookUp(project, trees: mine, now: now || pushed) }
            }
        }
    }

    private func lookUp(_ project: ProjectRecord, trees: [WorktreeRecord], now: Bool) async {
        #if TOOLULA_SELFTEST
        guard ProcessInfo.processInfo.arguments.contains("--github-test") else { return }
        #endif
        let current = Set(trees.compactMap { facts[$0.id]?.branch })
        var branches: [String: [String]] = [:]
        for tree in trees {
            guard let state = facts[tree.id] else { continue }
            // The main folder visits many branches. Only its current one says something about it.
            branches[tree.id] = [state.branch].compactMap { $0 } + (tree.isMain ? [] : state.earlier.filter { !current.contains($0) })
        }
        // Current branches first: the request has room for a limited number.
        let asked = current.sorted() + Set(branches.values.joined()).subtracting(current).sorted()
        let old = remotes[project.id]
        let due = old.map { now || $0.asked != asked && $0.wait <= 60 || Date().timeIntervalSince($0.date) >= $0.wait } ?? true
        guard !asked.isEmpty else { return }
        var found = old?.found ?? []
        if due {
            remotes[project.id] = Remote(asked: asked, date: Date(), wait: 60, found: found)
            let root = project.rootPath
            do {
                let repositories = try await Task.detached(priority: .utility) { try GitWorkbench(root: root).githubRepositories() }.value
                if let own = repositories.first {
                    found = try await GitHubClient(repo: own).pullRequests(branches: asked, also: Array(repositories.dropFirst()))
                } else { found = [] }
                remotes[project.id]?.found = found
            } catch is CancellationError {
                remotes[project.id] = old
                return
            } catch {
                // Offline, signed out or over the limit: keep what is known and ask again later.
                remotes[project.id]?.wait = 300
            }
        }
        for tree in trees {
            let mine = PullRequestStatus.ordered(found, branches: branches[tree.id] ?? [])
            if pulls[tree.id, default: []] != mine { pulls[tree.id] = mine.isEmpty ? nil : mine }
        }
    }
}

extension PullRequestStatus {
    var tint: Color {
        switch state {
        case .open: return PelorusTheme.live
        case .draft: return PelorusTheme.subtle
        case .merged: return PelorusTheme.merged
        case .closed: return PelorusTheme.danger
        }
    }
    var stateTitle: String {
        switch state {
        case .open: return String(localized: "进行中的 PR")
        case .draft: return String(localized: "PR 草稿")
        case .merged: return String(localized: "PR 已合并")
        case .closed: return String(localized: "PR 已关闭")
        }
    }
    /// What needs the user, in the colour of the small dot. Nil when nothing does.
    var alert: Color? {
        if checks == .failed || conflicting || review == .changesRequested { return PelorusTheme.danger }
        return checks == .running ? PelorusTheme.amber : nil
    }
    var summary: String {
        var parts = ["#\(number) \(title)", stateTitle]
        if conflicting { parts.append(String(localized: "与目标分支有冲突")) }
        switch checks {
        case .passed: parts.append(String(localized: "检查已通过"))
        case .failed: parts.append(String(localized: "检查未通过"))
        case .running: parts.append(String(localized: "检查进行中"))
        case nil: break
        }
        switch review {
        case .approved: parts.append(String(localized: "评审已批准"))
        case .changesRequested: parts.append(String(localized: "评审要求修改"))
        case .required: parts.append(String(localized: "等待评审"))
        case nil: break
        }
        return parts.joined(separator: " · ")
    }
}

/// Two commits and a branch: joined when merged, crossed out when closed, broken while a draft.
struct PullRequestIcon: Shape {
    let state: PullRequestStatus.State

    func path(in rect: CGRect) -> Path {
        let unit = min(rect.width, rect.height) / 13
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: rect.minX + x * unit, y: rect.minY + y * unit) }
        var path = Path()
        func commit(_ x: CGFloat, _ y: CGFloat) {
            path.addEllipse(in: CGRect(origin: point(x - 1.6, y - 1.6), size: CGSize(width: 3.2 * unit, height: 3.2 * unit)))
        }
        func line(_ points: (CGFloat, CGFloat)...) {
            path.move(to: point(points[0].0, points[0].1))
            for next in points.dropFirst() { path.addLine(to: point(next.0, next.1)) }
        }
        commit(3, 2.5)
        commit(3, 10.5)
        line((3, 4.1), (3, 8.9))
        if state == .merged {
            commit(10, 7.5)
            path.move(to: point(3, 4.1))
            path.addQuadCurve(to: point(8.4, 7.5), control: point(3.6, 7.5))
            return path
        }
        commit(10, 10.5)
        switch state {
        case .draft:
            line((10, 2.4), (10, 2.6))
            line((10, 5.6), (10, 5.8))
        case .closed:
            line((8.4, 1), (11.6, 4.2))
            line((11.6, 1), (8.4, 4.2))
            line((10, 6.6), (10, 8.9))
        default:
            path.move(to: point(10, 8.9))
            path.addLine(to: point(10, 4.5))
            path.addQuadCurve(to: point(8, 2.5), control: point(10, 2.5))
            path.addLine(to: point(6.6, 2.5))
            line((8.2, 0.9), (6.6, 2.5), (8.2, 4.1))
        }
        return path
    }
}

/// Opens the pull request of a workspace. The number appears when there is more than one.
struct PullRequestBadge: View {
    let items: [PullRequestStatus]

    var body: some View {
        if let first = items.first {
            Button { NSWorkspace.shared.open(first.url) } label: {
                HStack(alignment: .top, spacing: 1) {
                    PullRequestIcon(state: first.state)
                        .stroke(style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round))
                        .frame(width: 13, height: 13)
                        .overlay(alignment: .bottomTrailing) {
                            if let alert = first.alert {
                                Circle().fill(alert).frame(width: 5, height: 5)
                                    .overlay(Circle().strokeBorder(PelorusTheme.sidebar, lineWidth: 0.5))
                                    .offset(x: 2, y: 2)
                            }
                        }
                    if items.count > 1 {
                        Text(verbatim: "\(items.count)").font(.system(size: 9, weight: .semibold)).offset(y: -4)
                    }
                }
                .foregroundStyle(first.tint)
                .frame(minWidth: 22, minHeight: 24, alignment: .leading).padding(.leading, 4).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(Text(verbatim: items.map(\.summary).joined(separator: "\n")))
            .accessibilityLabel(Text(verbatim: first.summary))
        }
    }
}

struct PortBadge: View {
    let ports: [ListeningPort]

    var body: some View {
        if !ports.isEmpty {
            let names = ports.map { "\($0.processName) :\($0.port)" }.joined(separator: "\n")
            Image(systemName: "powerplug").font(.system(size: 10, weight: .medium)).foregroundStyle(PelorusTheme.subtle)
                .frame(width: 16)
                .help(Text(verbatim: names))
                .accessibilityLabel(Text(verbatim: names))
        }
    }
}
