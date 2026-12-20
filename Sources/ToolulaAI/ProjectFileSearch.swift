import Foundation
import ToolulaCore

struct ProjectFileSearch: Equatable, Sendable {
    var mode: FileSearchMode
    var query: String
    var caseSensitive = false

    struct Hit: Identifiable, Equatable, Sendable {
        let path: String
        var line: Int?
        var snippet = ""
        var id: String { "\(line ?? 0):\(path)" }
    }

    struct Results: Sendable {
        var hits: [Hit] = []
        var truncated = false
        var skipped = 0
    }

    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    func run(in files: WorktreeFiles, limit: Int = 200) async throws -> Results {
        switch mode {
        case .name:
            return try names(in: files, limit: limit)
        case .content:
            return try content(in: files, limit: limit)
        }
    }

    private func names(in files: WorktreeFiles, limit: Int) throws -> Results {
        var needle = term.lowercased()
        var line: Int?
        if let colon = needle.lastIndex(of: ":"), colon != needle.startIndex,
           let number = Int(needle[needle.index(after: colon)...]), number > 0 {
            line = number
            needle = String(needle[..<colon])
        }
        var groups = [[Hit]](repeating: [], count: 5)
        var count = 0
        for path in files.paths {
            try Task.checkCancellation()
            let lower = path.lowercased()
            let name = lower.split(separator: "/").last ?? ""
            let rank: Int
            if needle.isEmpty || name == needle || lower == needle { rank = 0 }
            else if name.hasPrefix(needle) { rank = 1 }
            else if name.contains(needle) { rank = 2 }
            else if lower.contains(needle) { rank = 3 }
            else {
                var remaining = needle[...]
                for c in lower where remaining.first == c { remaining.removeFirst() }
                guard remaining.isEmpty else { continue }
                rank = 4
            }
            if groups[rank].count < limit { groups[rank].append(Hit(path: path, line: line)) }
            count += 1
        }
        return Results(hits: Array(groups.joined().prefix(limit)), truncated: count > limit)
    }

    private func content(in files: WorktreeFiles, limit: Int) throws -> Results {
        var results = Results()
        let needle = term
        guard !needle.isEmpty else { return results }
        let options: String.CompareOptions = caseSensitive ? [] : .caseInsensitive
        for path in files.paths {
            try Task.checkCancellation()
            guard let text = try? files.text(at: path, limit: 2 * 1024 * 1024) else {
                results.skipped += 1
                continue
            }
            var number = 0
            text.enumerateLines { line, stop in
                number += 1
                if Task.isCancelled { stop = true; return }
                guard let range = line.range(of: needle, options: options) else { return }
                if results.hits.count == limit {
                    results.truncated = true
                    stop = true
                    return
                }
                let start = line.index(range.lowerBound, offsetBy: -24, limitedBy: line.startIndex) ?? line.startIndex
                let sample = line[start...].prefix(140).trimmingCharacters(in: .whitespaces)
                let snippet = (start == line.startIndex ? "" : "…") + sample
                results.hits.append(Hit(path: path, line: number, snippet: snippet))
            }
            try Task.checkCancellation()
            if results.truncated { break }
        }
        return results
    }
}
