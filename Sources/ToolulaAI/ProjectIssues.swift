import Foundation
import ToolulaCore

/// The open GitHub issues of each project, for `#` in a message. Read when first asked for, and kept for a minute.
@MainActor
final class ProjectIssues {
    static let shared = ProjectIssues()
    struct NoRepository: LocalizedError {
        var errorDescription: String? { String(localized: "这个项目没有关联 GitHub 仓库，所以没有议题可以引用。") }
    }
    private var lists: [String: (begun: Date, task: Task<[IssueMention], Error>)] = [:]
    private var repositories: [String: [GitHubRepository]] = [:]

    func list(in path: String) async throws -> [IssueMention] {
        if let known = lists[path], Date().timeIntervalSince(known.begun) < 60 {
            do { return try await known.task.value }
            catch { if Date().timeIntervalSince(known.begun) < 5 { throw error } }
        }
        // Not tied to the caller: typing on must not start it all over.
        let task = Task {
            // The issues of a fork are usually where it came from. More than two is rare.
            let found = Array(((try? await Task.detached { try GitWorkbench(root: path).githubRepositories() }.value) ?? []).prefix(2))
            repositories[path] = found
            guard !found.isEmpty else { throw NoRepository() }
            var issues: [IssueMention] = [], failure: Error?, answered = false
            for repository in found {
                do { issues += try await GitHubClient(repo: repository).openIssues(); answered = true } catch { failure = error }
            }
            if !answered, let failure { throw failure }
            return issues
        }
        lists[path] = (Date(), task)
        return try await task.value
    }

    /// For a number that is not in the list: a closed issue or a pull request.
    func find(_ number: Int, in path: String) async -> [IssueMention] {
        var found: [IssueMention] = []
        for repository in repositories[path] ?? [] {
            if let one = try? await GitHubClient(repo: repository).mention(number: number) { found.append(one) }
        }
        return found
    }
}
