import Foundation

/// Small, persistable baseline. No title, author or comment body is recorded.
public struct PullRequestWatch: Codable, Equatable, Sendable {
    public enum Change: String, Codable, Sendable {
        case merged, closed, conflict, failed, passed, approved, changesRequested, review, comment, commit, ready, draft
    }
    let state: String
    let isDraft: Bool
    let headRefOid: String
    let mergeable: String
    let reviewDecision: String?
    let checks: String?
    let comment: String?
    let review: String?
    let threads: Int
    public var finished: Bool { state == "MERGED" || state == "CLOSED" }

    public init(state: String, isDraft: Bool, headRefOid: String, mergeable: String,
                reviewDecision: String?, checks: String?, comment: String?, review: String?, threads: Int) {
        self.state = state
        self.isDraft = isDraft
        self.headRefOid = headRefOid
        self.mergeable = mergeable
        self.reviewDecision = reviewDecision
        self.checks = checks
        self.comment = comment
        self.review = review
        self.threads = threads
    }

    public func changes(since old: Self?) -> [Change] {
        if finished { return old?.state == state ? [] : [state == "MERGED" ? .merged : .closed] }
        guard let old else { return [] }
        var events: [Change] = []
        if mergeable == "CONFLICTING", old.mergeable != mergeable { events.append(.conflict) }
        if old.checks != checks || old.headRefOid != headRefOid {
            if checks == "FAILURE" || checks == "ERROR" { events.append(.failed) }
            if checks == "SUCCESS" { events.append(.passed) }
        }
        if reviewDecision == "CHANGES_REQUESTED", reviewDecision != old.reviewDecision { events.append(.changesRequested) }
        else if reviewDecision == "APPROVED", reviewDecision != old.reviewDecision { events.append(.approved) }
        else if review != nil && review != old.review { events.append(.review) }
        if comment != nil && comment != old.comment || threads > old.threads { events.append(.comment) }
        if headRefOid != old.headRefOid { events.append(.commit) }
        if isDraft != old.isDraft { events.append(isDraft ? .draft : .ready) }
        return events
    }

    /// GitHub reports UNKNOWN while recomputing mergeability. Do not double-notify on recovery.
    public func baseline(after old: Self?) -> Self {
        guard mergeable == "UNKNOWN", let old, old.headRefOid == headRefOid else { return self }
        return Self(state: state, isDraft: isDraft, headRefOid: headRefOid, mergeable: old.mergeable,
                    reviewDecision: reviewDecision, checks: checks, comment: comment, review: review, threads: threads)
    }
}

extension GitHubClient {
    private struct WatchReply: Decodable {
        struct DataField: Decodable { let repository: Repository }
        struct Repository: Decodable { let pullRequest: Pull }
        struct Last: Decodable {
            struct Node: Decodable { let id: String }
            let nodes: [Node]
        }
        struct Counts: Decodable { let totalCount: Int }
        struct Commits: Decodable {
            struct Node: Decodable { let commit: Commit }
            struct Commit: Decodable { let statusCheckRollup: Rollup? }
            struct Rollup: Decodable { let state: String }
            let nodes: [Node]
        }
        struct Pull: Decodable {
            let state: String, isDraft: Bool, headRefOid: String, mergeable: String, reviewDecision: String?
            let reviews: Last, comments: Last, reviewThreads: Counts, commits: Commits
        }
        let data: DataField
    }

    public func watchSnapshot(number: Int) async throws -> PullRequestWatch {
        guard number > 0 else { throw GitHubIssue.invalid }
        let names = repo.name.split(separator: "/").map(String.init)
        let query = """
        query OrkynWatch($owner:String!,$name:String!,$number:Int!) {
          repository(owner:$owner,name:$name) {
            pullRequest(number:$number) {
              state isDraft headRefOid mergeable reviewDecision
              comments(last:1){nodes{id}} reviews(last:1){nodes{id}} reviewThreads{totalCount}
              commits(last:1){nodes{commit{statusCheckRollup{state}}}}
            }
          }
        }
        """
        let variables: [String: Any] = ["owner": names[0], "name": names[1], "number": number]
        let reply: WatchReply = try await request("graphql", payload: ["query": query, "variables": variables], reads: true)
        let pr = reply.data.repository.pullRequest
        return PullRequestWatch(state: pr.state, isDraft: pr.isDraft, headRefOid: pr.headRefOid,
            mergeable: pr.mergeable, reviewDecision: pr.reviewDecision,
            checks: pr.commits.nodes.first?.commit.statusCheckRollup?.state,
            comment: pr.comments.nodes.first?.id, review: pr.reviews.nodes.first?.id, threads: pr.reviewThreads.totalCount)
    }
}
