import Foundation

/// Numbers the program reads itself, so that progress never depends on what the agent claims.
extension Positions {
    /// Files that count as a download. Update feeds and checksums are fetched by programs.
    static func downloads(_ releases: Data) throws -> Int {
        guard let list = try JSONSerialization.jsonObject(with: releases) as? [[String: Any]] else { throw Failure("GitHub returned something unexpected.") }
        let skipped = [".xml", ".json", ".txt", ".sha256", ".sha512", ".sig", ".asc", ".yml", ".yaml", ".blockmap"]
        return list.flatMap { $0["assets"] as? [[String: Any]] ?? [] }
            .filter { asset in !skipped.contains { (asset["name"] as? String ?? "").lowercased().hasSuffix($0) } }
            .reduce(0) { $0 + ($1["download_count"] as? Int ?? 0) }
    }

    static func repositoryName(_ text: String) -> String? {
        var name = text.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["https://", "http://", "www.", "github.com/"] where name.lowercased().hasPrefix(prefix) { name.removeFirst(prefix.count) }
        let parts = name.split(separator: "/").prefix(2).map(String.init)
        guard parts.count == 2, parts.allSatisfy({ $0.range(of: #"^[A-Za-z0-9_][A-Za-z0-9._-]*\z"#, options: .regularExpression) != nil }) else { return nil }
        return parts.joined(separator: "/")
    }

    /// Positions whose number has not been read for `age` seconds.
    public func toMeasure(now: Date = Date(), age: TimeInterval = 6 * 3600) throws -> [Position] {
        try all().filter { position in
            guard !position.repository.isEmpty || !position.analytics.isEmpty else { return false }
            return try sql.query("SELECT 1 FROM position_metrics WHERE position_id=? AND name=? AND automatic=1 AND at>?",
                                 [.text(position.id), .text(position.metricName), .double(now.addingTimeInterval(-age).timeIntervalSince1970)]).isEmpty
        }
    }

    /// Blocks while it talks to GitHub.
    public func measure(_ position: Position, session: URLSession = .shared, now: Date = Date()) throws {
        if !position.analytics.isEmpty {
            guard let keys = ChatCredentials().google() else { throw Failure("Connect Google to read Analytics.") }
            let (count, sources) = try GoogleAccount(keys: keys).users(property: position.analytics)
            return try record(position, count, source: "Google Analytics, last 7 days, only visitors who allowed it. By source: \(sources.isEmpty ? "none" : sources)", now: now)
        }
        guard let name = Self.repositoryName(position.repository) else { return }
        var total = 0
        for page in 1...10 {
            let address = "https://api.github.com/repos/\(name)/releases?per_page=100&page=\(page)"
            var request = URLRequest(url: URL(string: address)!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            let (data, response) = try ChatHTTPPoster.send(request, session: session)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else { throw Failure(status == 404 ? "GitHub does not show a public repository \(name)." : "GitHub returned HTTP \(status).") }
            total += try Self.downloads(data)
            if (try JSONSerialization.jsonObject(with: data) as? [Any])?.count ?? 0 < 100 { break }
        }
        try record(position, total, source: "github.com/\(name)/releases", now: now)
    }

    func record(_ position: Position, _ value: Int, source: String, now: Date) throws {
        try sql.run("INSERT INTO position_metrics(position_id,name,value,source,automatic,at) VALUES (?,?,?,?,1,?)",
                    [.text(position.id), .text(position.metricName), .double(Double(value)), .text(source), .double(now.timeIntervalSince1970)])
    }

    // MARK: How posts did

    static let measuredSQL = "(" + ([x, youtube] + SocialService.allCases.filter(\.hasStats).map(\.rawValue)).map { "'\($0)'" }.joined(separator: ",") + ")"

    /// Posts of the last week that were not looked at today. Reading one costs $0.005.
    public func toReview(now: Date = Date()) throws -> [PositionProposal] {
        let ids = Set(try sql.query("SELECT id FROM position_proposals WHERE status='published' AND reply_to=0 AND url LIKE 'https://%' AND channel IN \(Self.measuredSQL) AND decided_at>? AND decided_at<? AND stats_at<?",
                                    [.double(now.addingTimeInterval(-8 * 86_400).timeIntervalSince1970), .double(now.addingTimeInterval(-20 * 3600).timeIntervalSince1970),
                                     .double(now.addingTimeInterval(-20 * 3600).timeIntervalSince1970)]).compactMap { $0.int("id") })
        return ids.isEmpty ? [] : try proposals(limit: 10_000).filter { ids.contains($0.id) }
    }

    public static func serviceID(_ post: PositionProposal) -> String { post.url.split(whereSeparator: { "/=".contains($0) }).last.map(String.init) ?? "" }

    public func saveStats(_ stats: [String: String], for posts: [PositionProposal], now: Date = Date()) throws {
        for post in posts {
            let id = Self.serviceID(post)
            try sql.run("UPDATE position_proposals SET stats=CASE WHEN ?1='' THEN stats ELSE ?1 END,stats_at=?2,usd=usd+?4 WHERE id=?3",
                        [.text(stats[id] ?? ""), .double(now.timeIntervalSince1970), .int(post.id), .double(post.channel == Self.x ? 0.005 : 0)])
        }
    }

    // MARK: The owner's word

    /// Every later shift reads it first.
    public func tell(_ id: String, _ text: String, now: Date = Date()) throws {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 4000 else { throw Failure("Write 1 to 4000 characters.") }
        try sql.run("INSERT INTO position_notes(position_id,text,owner,at) VALUES (?,?,1,?)", [.text(id), .text(text), .double(now.timeIntervalSince1970)])
    }

    public func messages(_ id: String, limit: Int = 10) throws -> [PositionMessage] {
        try sql.query("SELECT id,text,at FROM position_notes WHERE position_id=? AND owner=1 ORDER BY id DESC LIMIT ?", [.text(id), .int(Int64(limit))]).compactMap { row in
            row.int("id").map { PositionMessage(id: $0, text: row.string("text") ?? "", at: Date(timeIntervalSince1970: row.double("at") ?? 0)) }
        }
    }

    public func forget(_ message: Int64) throws { try sql.run("DELETE FROM position_notes WHERE id=? AND owner=1", [.int(message)]) }

    /// The owner corrected the text. That is also the approval, so no checker ever approves words it has not seen.
    public func approve(_ proposal: Int64, body: String) throws {
        let body = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty, body.count <= 30_000 else { throw Failure("The text is empty or too long.") }
        guard try sql.run("UPDATE position_proposals SET body=?,status='approved',decided_by='user',feedback='The owner edited the text. Compare it with your draft.',decided_at=? WHERE id=? AND status='pending'",
                          [.text(body), .double(Date().timeIntervalSince1970), .int(proposal)]) == 1 else { throw Failure("This proposal has already been decided.") }
    }
}

public struct PositionMessage: Identifiable, Hashable, Sendable {
    public let id: Int64
    public let text: String
    public let at: Date
}
