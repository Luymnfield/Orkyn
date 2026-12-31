import SwiftUI
import ToolulaCore

enum TaskArchive {
    static func keys(_ data: Data) -> Set<String> {
        (try? JSONDecoder().decode(Set<String>.self, from: data)) ?? []
    }

    static func partition(_ snapshot: TaskHubSnapshot, data: Data, archived: Bool) -> TaskHubSnapshot {
        let hidden = keys(data)
        let items = snapshot.items.filter { ($0.archiveKey.map(hidden.contains) ?? false) == archived }
        var counts = Dictionary(grouping: items, by: \.bucket).mapValues(\.count)
        counts[.all] = items.count
        return TaskHubSnapshot(items: items, counts: counts, pendingCount: snapshot.pendingCount)
    }
}

enum BatchOperation: String, CaseIterable, Identifiable {
    case pause, resume, retry, archive, unarchive
    var id: String { rawValue }
    var title: LocalizedStringKey {
        switch self {
        case .pause: return "暂停"
        case .resume: return "恢复"
        case .retry: return "重试"
        case .archive: return "归档"
        case .unarchive: return "取消归档"
        }
    }
}

struct BatchRequest: Identifiable {
    enum Target {
        case turn(UUID, UUID, Bool)
        case retry(UUID, String, String)
        case check(String, String)
        case archive(String, Bool)
    }
    let id = UUID()
    let operation: BatchOperation
    let entries: [(TaskHubItem, Target)]
    let skipped: Int

    @MainActor
    init(_ operation: BatchOperation, items: [TaskHubItem], active: [AgentRuntime.Active], fleet: FleetOrchestrator) {
        self.operation = operation
        entries = items.compactMap { item in
            if operation == .archive || operation == .unarchive {
                guard let key = item.archiveKey else { return nil }
                return (item, .archive(key, operation == .archive))
            }
            let session: UUID, tree: String
            switch item.source {
            case .worker(let id):
                guard let worker = fleet.workers.first(where: { $0.id == id }) else { return nil }
                if operation == .retry, case .retryCheck = item.primaryAction.kind, let current = fleet.checks[id] {
                    return (item, .check(id, current.id))
                }
                if operation == .retry && worker.status != .failed { return nil }
                guard let native = worker.nativeSessionID else { return nil }
                session = native
                tree = worker.worktreeId
            case .session(let worktree, let id):
                session = id
                tree = worktree
            default: return nil
            }
            let job = active.first { $0.id == session }
            if operation == .retry {
                guard job == nil, let turn = item.failedTurn else { return nil }
                return (item, .retry(session, tree, turn))
            }
            guard let job, let turn = job.turnID else { return nil }
            let pause = operation == .pause
            guard pause ? (job.manuallyPaused != true && [.running, .queued].contains(job.state)) : job.manuallyPaused == true
            else { return nil }
            return (item, .turn(session, turn, pause))
        }
        skipped = items.count - entries.count
    }

    func execute(database: ToolulaDatabase, archive: inout Data) -> [String] {
        let runtime = AgentRuntime(store: database)
        var keys = TaskArchive.keys(archive), errors = [String]()
        var checks = false
        for (item, target) in entries {
            do {
                switch target {
                case .turn(let id, let turn, let pause): try runtime.setPaused(pause, session: id, turn: turn)
                case .retry(let id, let tree, let turn): try runtime.retryFailed(session: id, tree: tree, turn: turn)
                case .check(let worker, let check):
                    try database.recheck(worker, expectedCheck: check)
                    checks = true
                case .archive(let key, let hide):
                    if hide { keys.insert(key) } else { keys.remove(key) }
                }
            } catch { errors.append(item.title + " · " + error.localizedDescription) }
        }
        do {
            if checks { try database.startFleetChecks() }
            if keys != TaskArchive.keys(archive) { archive = try JSONEncoder().encode(keys) }
        } catch { errors.append(error.localizedDescription) }
        return errors
    }
}
