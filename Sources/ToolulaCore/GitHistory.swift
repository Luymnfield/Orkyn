import Foundation

public struct GitCommit: Identifiable, Equatable, Sendable {
    public let id: String
    public let parents: [String]
    public let author: String
    public let date: Date
    public let subject: String
    /// Branches of servers and tags that point here.
    public let names: [String]
    /// On no server yet.
    public internal(set) var unpushed = false
}

/// How the lines of the history run past one commit. Columns count from the left.
public struct GitLanes: Equatable, Sendable {
    /// Where the commit itself stands.
    public let column: Int
    /// Lines that arrive from newer commits.
    public let above: [Int]
    /// Lines that leave to its parents.
    public let below: [Int]
    /// Lines of other branches.
    public let passing: [Int]

    public static func of(_ commits: [GitCommit]) -> [GitLanes] {
        var waiting: [String?] = []
        func free(_ id: String) -> Int {
            if let place = waiting.firstIndex(of: nil) { waiting[place] = id; return place }
            waiting.append(id)
            return waiting.count - 1
        }
        return commits.map { commit in
            let above = waiting.indices.filter { waiting[$0] == commit.id }
            let column = above.first ?? free(commit.id)
            let passing = waiting.indices.filter { waiting[$0] != nil && waiting[$0] != commit.id }
            for place in waiting.indices where waiting[place] == commit.id { waiting[place] = nil }
            var below: [Int] = []
            for (index, parent) in commit.parents.enumerated() {
                // The main line keeps its place. Two lines to the same parent meet there.
                if index == 0 { waiting[column] = parent; below.append(column) }
                else if let place = waiting.firstIndex(of: parent) { below.append(place) }
                else { below.append(free(parent)) }
            }
            while waiting.last == .some(nil) { waiting.removeLast() }
            return GitLanes(column: column, above: above, below: below, passing: passing)
        }
    }
}

/// Who wrote each line of a file, as it is on the disk.
public struct GitBlame: Equatable, Sendable {
    public struct Source: Equatable, Sendable {
        public let id: String
        public var author = ""
        public var date = Date.distantPast
        public var subject = ""
        /// Changed since the last commit.
        public var uncommitted: Bool { id.allSatisfy { $0 == "0" } }
    }
    private var lines: [String] = []
    private var sources: [String: Source] = [:]

    public func source(line: Int) -> Source? { lines.indices.contains(line - 1) ? sources[lines[line - 1]] : nil }

    init(_ data: Data) {
        var id = ""
        for raw in data.split(separator: 10, omittingEmptySubsequences: false) {
            // The text of the file itself begins with a tab.
            if raw.first == 9 { lines.append(id); continue }
            let line = String(decoding: raw, as: UTF8.self)
            guard let space = line.firstIndex(of: " ") else { continue }
            let key = line[..<space], value = String(line[line.index(after: space)...])
            switch key {
            case "author": sources[id]?.author = value
            case "author-time": sources[id]?.date = Date(timeIntervalSince1970: TimeInterval(value) ?? 0)
            case "summary": sources[id]?.subject = value
            default:
                guard key.count >= 40, key.allSatisfy(\.isHexDigit) else { continue }
                id = String(key)
                if sources[id] == nil { sources[id] = Source(id: id) }
            }
        }
    }
}

/// Changes that were put aside. All workspaces of a project share them.
public struct GitShelf: Identifiable, Equatable, Sendable {
    public let id: String
    public let date: Date
    public let branch: String
    /// The user's words, or nothing.
    public let title: String
}

extension GitWorkbench {
    private static let gap = "\u{1f}"

    private func rows(_ args: [String], format: [String]) throws -> [[String]] {
        let data = try git(["-c", "log.showSignature=false"] + args + ["-z", "--format=" + format.joined(separator: "%x1f")])
        return String(decoding: data, as: UTF8.self).split(separator: "\0").map {
            $0.split(separator: Character(Self.gap), maxSplits: format.count - 1, omittingEmptySubsequences: false).map(String.init)
        }.filter { $0.count == format.count }
    }

    /// The newest commits of this branch, each before its parents.
    public func history(limit: Int = 30) throws -> [GitCommit] {
        guard (try? text(["rev-parse", "--verify", "--quiet", "HEAD"])) != nil else { return [] }
        let count = "--max-count=\(limit)"
        let servers = try !text(["for-each-ref", "--count=1", "refs/remotes/"]).isEmpty
        let own = servers ? Set(try text(["rev-list", "HEAD", "--not", "--remotes"]).split(separator: "\n").map(String.init)) : []
        return try rows(["log", "--topo-order", count, "--decorate=full", "HEAD"], format: ["%H", "%P", "%an", "%at", "%D", "%s"]).map { row in
            let names = row[4].components(separatedBy: ", ").compactMap { name -> String? in
                if name.hasPrefix("tag: refs/tags/") { return String(name.dropFirst(15)) }
                return name.hasPrefix("refs/remotes/") && !name.hasSuffix("/HEAD") ? String(name.dropFirst(13)) : nil
            }
            return GitCommit(id: row[0], parents: row[1].split(separator: " ").map(String.init), author: row[2],
                             date: Date(timeIntervalSince1970: TimeInterval(row[3]) ?? 0), subject: row[5], names: names, unpushed: own.contains(row[0]))
        }
    }

    public func blame(_ path: String) throws -> GitBlame { GitBlame(try git(["blame", "--porcelain", "--", path])) }

    public func shelves() throws -> [GitShelf] {
        guard (try? git(["show-ref", "--verify", "--quiet", "refs/stash"])) != nil else { return [] }
        return try rows(["stash", "list"], format: ["%H", "%ct", "%gs"]).map { row in
            // "On branch: words", or "WIP on branch: commit" from Git itself.
            let date = Date(timeIntervalSince1970: TimeInterval(row[1]) ?? 0)
            guard let start = ["WIP on ", "On "].first(where: row[2].hasPrefix), let colon = row[2].range(of: ": ") else {
                return GitShelf(id: row[0], date: date, branch: "", title: row[2])
            }
            return GitShelf(id: row[0], date: date, branch: String(row[2][..<colon.lowerBound].dropFirst(start.count)),
                            title: start == "On " ? String(row[2][colon.upperBound...]) : "")
        }
    }

    func shelve(_ message: String, _ state: GitSnapshot) throws {
        guard state.conflicts.isEmpty else { throw GitIssue.unresolved }
        guard state.head != nil, !state.changes.isEmpty else { throw GitIssue.stale }
        let words = message.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\n", with: " ")
        _ = try git(["stash", "push", "--quiet", "--include-untracked"] + (words.isEmpty ? [] : ["-m", String(words.prefix(200))]), literal: false, seconds: 120)
    }

    /// The put aside version is only removed once everything is back.
    func unshelve(_ shelf: GitShelf, _ state: GitSnapshot) throws {
        guard try shelves().contains(where: { $0.id == shelf.id }) else { throw GitIssue.stale }
        guard state.conflicts.isEmpty else { throw GitIssue.unresolved }
        // Git would bring back the rest first and then stop at these.
        if let new = try? git(["ls-tree", "-r", "--name-only", "-z", shelf.id + "^3"]) {
            for name in new.split(separator: 0) {
                var info = stat()
                if lstat(root + "/" + String(decoding: name, as: UTF8.self), &info) == 0 { throw GitIssue.shelfBlocked }
            }
        }
        do { _ = try git(["stash", "apply", "--quiet", "--index", shelf.id], literal: false, seconds: 120) }
        catch {
            let now = try snapshot()
            if !now.conflicts.isEmpty { throw GitIssue.shelfConflicts }
            guard now == state else { throw error }
            // What was chosen for the commit no longer fits. The changes themselves may.
            do { _ = try git(["stash", "apply", "--quiet", shelf.id], literal: false, seconds: 120) }
            catch {
                if let now = try? snapshot(), !now.conflicts.isEmpty { throw GitIssue.shelfConflicts }
                throw error
            }
        }
        try? drop(shelf)
    }

    /// Git removes by position, and another workspace may have added one since.
    func drop(_ shelf: GitShelf) throws {
        guard let place = try shelves().firstIndex(where: { $0.id == shelf.id }) else { throw GitIssue.stale }
        _ = try git(["stash", "drop", "--quiet", "stash@{\(place)}"], literal: false)
    }
}
