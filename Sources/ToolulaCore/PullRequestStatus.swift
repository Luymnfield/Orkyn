import Foundation

/// What the sidebar shows for a branch on GitHub.
public struct PullRequestStatus: Identifiable, Equatable, Sendable {
    public enum State: Equatable, Sendable { case open, draft, merged, closed }
    public enum Checks: Equatable, Sendable { case passed, failed, running }
    public enum Review: Equatable, Sendable { case approved, changesRequested, required }

    public var number: Int
    public var title: String
    public var url: URL
    public var branch: String
    public var state: State
    public var checks: Checks?
    public var review: Review?
    public var conflicting: Bool
    /// The last commit GitHub has seen on its branch.
    public var head: String?
    public var id: URL { url }
    public var live: Bool { state == .open || state == .draft }

    /// The pull requests of a workspace, the one to show first. `branches` starts with the current branch.
    public static func ordered(_ found: [PullRequestStatus], branches: [String]) -> [PullRequestStatus] {
        func rank(_ item: PullRequestStatus) -> (Int, Int, Int) {
            (item.live ? 0 : 1, branches.firstIndex(of: item.branch) ?? branches.count, -item.number)
        }
        var seen = Set<URL>()
        return found.filter { branches.contains($0.branch) && seen.insert($0.url).inserted }.sorted { rank($0) < rank($1) }
    }
}

/// Local Git facts about one workspace.
public struct WorkspaceGitFacts: Equatable, Sendable {
    public var branch: String?
    /// Branches this workspace used before the current one, newest first.
    public var earlier: [String]
    public var changes: Int
    public var ahead: Int
    public var behind: Int
}

extension GitWorkbench {
    public func facts() throws -> WorkspaceGitFacts {
        let state = try snapshot()
        let counts = (state.divergence ?? "").split(separator: " ").compactMap { Int($0) }
        let log = (try? git(["reflog", "show", "--format=%gs", "-n", "200", "HEAD"])).map { String(decoding: $0, as: UTF8.self) } ?? ""
        return WorkspaceGitFacts(branch: state.branch, earlier: Self.earlierBranches(log, current: state.branch),
                                 changes: state.changes.count, ahead: max(0, counts.first ?? 0),
                                 behind: counts.count > 1 ? abs(counts[1]) : 0)
    }

    /// Each worktree has its own HEAD log. It still names the branches whose pull requests were merged and deleted.
    static func earlierBranches(_ log: String, current: String?) -> [String] {
        var names: [String] = []
        for line in log.split(separator: "\n") where line.hasPrefix("checkout: moving from ") {
            let parts = line.dropFirst("checkout: moving from ".count).components(separatedBy: " to ")
            guard parts.count == 2 else { continue }
            for name in [parts[1], parts[0]] where name != current && !names.contains(name)
                && name.range(of: #"^([0-9a-f]{40}|[0-9a-f]{64}|HEAD.*)$"#, options: .regularExpression) == nil {
                names.append(name)
            }
        }
        return Array(names.prefix(8))
    }
}

extension GitHubClient {
    private struct Reply: Decodable {
        struct Name: Decodable { let nameWithOwner: String }
        struct Ref: Decodable { let name: String }
        struct Rollup: Decodable { let state: String }
        struct Commit: Decodable { let statusCheckRollup: Rollup? }
        struct CommitNode: Decodable { let commit: Commit }
        struct Commits: Decodable { let nodes: [CommitNode] }
        struct Pull: Decodable {
            let number: Int, title: String, url: URL, state: String, isDraft: Bool, headRefName: String
            let headRefOid: String?
            let headRepository: Name?
            let mergeable: String?, reviewDecision: String?
            let commits: Commits?
        }
        struct Pulls: Decodable { let nodes: [Pull] }
        /// One repository: its fixed fields and one `b<n>` list for each branch.
        struct Repository: Decodable {
            struct Key: CodingKey {
                let stringValue: String
                var intValue: Int? { nil }
                init(stringValue: String) { self.stringValue = stringValue }
                init?(intValue: Int) { nil }
            }
            var name = "", main: String?, pulls: [Pull] = []
            init(from decoder: Decoder) throws {
                let box = try decoder.container(keyedBy: Key.self)
                name = try box.decode(String.self, forKey: Key(stringValue: "nameWithOwner"))
                main = try box.decodeIfPresent(Ref.self, forKey: Key(stringValue: "defaultBranchRef"))?.name
                for key in box.allKeys where key.stringValue.range(of: #"^b\d+$"#, options: .regularExpression) != nil {
                    pulls += try box.decode(Pulls.self, forKey: key).nodes
                }
            }
        }
        let data: [String: Repository]
    }

    /// Pull requests for many branches in one request. `also` holds further remotes, such as the project a fork came from.
    public func pullRequests(branches: [String], also: [GitHubRepository] = []) async throws -> [PullRequestStatus] {
        let branches = Array(branches.prefix(60))
        guard !branches.isEmpty else { return [] }
        do { return try await pullRequests(branches, in: [repo] + also.prefix(2), checks: true) }
        catch let issue as GitHubIssue {
            switch issue {
            // One closed-off remote, or a token without access to checks, must not hide everything else.
            case .failed, .uncertain, .inaccessible, .invalid: return try await pullRequests(branches, in: [repo], checks: false)
            default: throw issue
            }
        }
    }

    private func pullRequests(_ branches: [String], in repositories: [GitHubRepository], checks: Bool) async throws -> [PullRequestStatus] {
        var variables: [String: String] = [:], names: [String] = [], body = ""
        for (n, branch) in branches.enumerated() { variables["b\(n)"] = branch; names.append("$b\(n):String!") }
        let extra = checks ? " mergeable reviewDecision commits(last:1){nodes{commit{statusCheckRollup{state}}}}" : ""
        for (n, repository) in repositories.enumerated() {
            let parts = repository.name.split(separator: "/").map(String.init)
            variables["o\(n)"] = parts[0]; variables["n\(n)"] = parts[1]
            names += ["$o\(n):String!", "$n\(n):String!"]
            body += "r\(n):repository(owner:$o\(n),name:$n\(n)){nameWithOwner defaultBranchRef{name}"
            for b in branches.indices {
                body += " b\(b):pullRequests(headRefName:$b\(b),first:5,orderBy:{field:CREATED_AT,direction:DESC}){nodes{"
                    + "number title url state isDraft headRefName headRefOid headRepository{nameWithOwner}\(extra)}}"
            }
            body += "}"
        }
        let query = "query(\(names.joined(separator: ","))){\(body)}"
        let payload = try JSONSerialization.data(withJSONObject: ["query": query, "variables": variables])
        let data = try await cli.request("graphql", payload)
        try Task.checkCancellation()
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data) else { throw GitHubIssue.invalid }
        // GitHub follows renames, so compare the names it returns. A branch of the same name in a stranger's fork is not ours.
        let own = Set(reply.data.values.map { $0.name.lowercased() }), mains = Set(reply.data.values.compactMap(\.main))
        return reply.data.values.flatMap(\.pulls).compactMap { pull in
            guard !mains.contains(pull.headRefName), let head = pull.headRepository, own.contains(head.nameWithOwner.lowercased()),
                  pull.url.scheme == "https", pull.url.host == "github.com" else { return nil }
            let state: PullRequestStatus.State
            switch pull.state {
            case "OPEN": state = pull.isDraft ? .draft : .open
            case "MERGED": state = .merged
            default: state = .closed
            }
            var item = PullRequestStatus(number: pull.number, title: pull.title, url: pull.url, branch: pull.headRefName,
                                         state: state, conflicting: false, head: pull.headRefOid)
            guard item.live else { return item }
            item.conflicting = pull.mergeable == "CONFLICTING"
            switch pull.commits?.nodes.first?.commit.statusCheckRollup?.state {
            case "SUCCESS": item.checks = .passed
            case "FAILURE", "ERROR": item.checks = .failed
            case "PENDING", "EXPECTED": item.checks = .running
            default: break
            }
            switch pull.reviewDecision {
            case "APPROVED": item.review = .approved
            case "CHANGES_REQUESTED": item.review = .changesRequested
            case "REVIEW_REQUIRED": item.review = .required
            default: break
            }
            return item
        }
    }
}
