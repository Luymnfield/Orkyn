import Foundation

/// An issue or pull request that a message can point to.
public struct IssueMention: Identifiable, Equatable, Sendable {
    public let repository: GitHubRepository
    public let number: Int
    public let title: String
    public let url: URL
    /// Closed, merged, or a pull request: worth saying, because the list has only open issues.
    public let note: String?
    public var id: String { url.absoluteString }
    /// Number and address. The title is somebody else's text and stays out of the message.
    public var reference: String { "#\(number) (\(url.absoluteString))" }

    /// For titles: `#12` without the address behind it.
    static func short(_ text: String) -> String {
        text.replacingOccurrences(of: #"#(\d+) \(https://github\.com/[\w.-]+/[\w.-]+/(?:issues|pull)/\1\)"#, with: "#$1", options: .regularExpression)
    }

    init?(_ item: GitHubItem, in repository: GitHubRepository) {
        guard let number = item.number, number > 0 else { return nil }
        self.repository = repository
        self.number = number
        title = item.heading
        url = item.url(in: repository)
        let words = [item.section == .pulls ? "PR" : nil, item.result == "open" ? nil : item.result].compactMap { $0 }
        note = words.isEmpty ? nil : words.joined(separator: " · ")
    }

    /// The number that is typed comes first, then numbers that begin with it, then titles.
    public static func search(_ query: String, in issues: [IssueMention], limit: Int = 7) -> [IssueMention] {
        guard !query.isEmpty else { return Array(issues.prefix(limit)) }
        let exact = issues.filter { String($0.number) == query }
        let begins = issues.filter { String($0.number) != query && String($0.number).hasPrefix(query) }
        let titles = issues.filter { !String($0.number).hasPrefix(query) && $0.title.localizedCaseInsensitiveContains(query) }
        return Array((exact + begins + titles).prefix(limit))
    }
}

extension GitHubClient {
    /// Open issues, the latest change first, from the 100 most recent issues and pull requests.
    public func openIssues() async throws -> [IssueMention] {
        struct Row: Decodable {
            struct Pull: Decodable {}
            enum Key: CodingKey { case pullRequest }
            let item: GitHubItem, isPull: Bool
            init(from decoder: Decoder) throws {
                item = try GitHubItem(from: decoder)
                isPull = try decoder.container(keyedBy: Key.self).decodeIfPresent(Pull.self, forKey: .pullRequest) != nil
            }
        }
        let rows: [Row] = try await request("\(root)/issues?state=open&sort=updated&per_page=100")
        return rows.filter { !$0.isPull }.compactMap { IssueMention($0.item, in: repo) }
    }

    /// Whatever has this number, open or not. Nil if there is nothing.
    public func mention(number: Int) async throws -> IssueMention? {
        do { return IssueMention(try await item(number: number), in: repo) }
        catch GitHubIssue.inaccessible { return nil }
    }
}
