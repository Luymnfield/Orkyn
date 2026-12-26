import Foundation

/// Only GitHubClient can construct a batch. Webhooks have a separate, signed entry point.
public struct GitHubCommentBatch: Sendable {
    let repository: String
    let comments: [GitHubRequestComment]
    public let cursor: Int64
    fileprivate init(repository: String, comments: [GitHubRequestComment], cursor: Int64) {
        self.repository = repository
        self.comments = comments
        self.cursor = cursor
    }
}

struct GitHubRequestComment: Decodable, Sendable {
    let id: Int64
    let body: String?
    let user: GitHubItem.Author?
    let htmlUrl: String
    let createdAt: String
    let updatedAt: String

    func destination(in repo: String) -> (number: Int, pull: Bool)? {
        let prefix = "https://github.com/" + repo.lowercased() + "/"
        let url = htmlUrl.lowercased()
        guard url.hasPrefix(prefix) else { return nil }
        let parts = url.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, ["issues", "pull"].contains(parts[0]),
              let number = Int(parts[1].prefix(while: { $0.isNumber })), number > 0,
              parts[1] == "\(number)#issuecomment-\(id)" else { return nil }
        return (number, parts[0] == "pull")
    }
}

extension GitHubClient {
    /// The first successful read establishes a high-water mark without replaying old instructions.
    public func newComments(after cursor: Int64?) async throws -> GitHubCommentBatch {
        var pending: [Int64: GitHubRequestComment] = [:]
        let limit = cursor == nil ? 1 : 100
        for page in 1...10 {
            let rows: [GitHubRequestComment] = try await request(
                "\(root)/issues/comments?sort=created&direction=desc&per_page=\(limit)&page=\(page)")
            guard let cursor else {
                return .init(repository: repo.id, comments: [], cursor: rows.first?.id ?? 0)
            }
            for row in rows where row.id > cursor { pending[row.id] = row }
            if rows.count < limit || rows.contains(where: { $0.id <= cursor }) {
                let fresh = pending.values.sorted { $0.id < $1.id }
                return .init(repository: repo.id, comments: fresh, cursor: fresh.last?.id ?? cursor)
            }
        }
        // Never skip an unread page on a busy repository.
        throw GitHubIssue.failed
    }
}
