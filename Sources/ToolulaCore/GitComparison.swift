import Foundation

/// What to look at in one go.
public enum GitScope: Sendable, Hashable {
    /// Everything since the last commit.
    case uncommitted
    /// Everything since this branch left the main branch, committed or not.
    case branch
    /// What one commit changed.
    case commit(String)
}

public struct GitDelta: Equatable, Sendable, Identifiable {
    public enum Kind: Sendable { case added, removed, moved, changed }
    public var id: String { path }
    public let path: String
    public let original: String?
    public let kind: Kind
    /// Not known for pictures and other binary files, and for files Git does not follow yet.
    public let added: Int?
    public let removed: Int?
    public let untracked: Bool
}

public struct GitComparison: Equatable, Sendable {
    /// The commit that the files are compared with.
    public let base: String
    /// The name of the main branch, or the first line of the commit message.
    public let name: String?
    public let files: [GitDelta]
    /// The later commit. Nil means the files on the disk.
    public let tip: String?
    /// Two comparisons with the same key show the same range.
    public var key: String { base + (tip ?? "") }

    public init(base: String, name: String?, files: [GitDelta], tip: String? = nil) { self.base = base; self.name = name; self.files = files; self.tip = tip }
}

public struct GitDiffStyle: Equatable, Sendable {
    public var wholeFile = false
    public var ignoreSpace = false
    public init(wholeFile: Bool = false, ignoreSpace: Bool = false) { self.wholeFile = wholeFile; self.ignoreSpace = ignoreSpace }
    var arguments: [String] {
        ["diff", "--no-color", "--no-ext-diff", "--no-textconv", "--find-renames", "--unified=\(wholeFile ? 100_000 : 3)"]
            + (ignoreSpace ? ["--ignore-all-space"] : [])
    }
}

extension GitWorkbench {
    /// Nil if there is no main branch to compare with.
    public func compare(_ scope: GitScope) throws -> GitComparison? {
        let state = try snapshot()
        var name: String?, base: String, tip: String?
        switch scope {
        case .uncommitted:
            base = try state.head ?? text(["hash-object", "-t", "tree", "/dev/null"])
        case .branch:
            guard state.head != nil, let main = try mainBranch(state),
                  let common = try? text(["merge-base", "HEAD", main.ref]) else { return nil }
            (name, base) = (main.name, common)
        case .commit(let id):
            guard id.count >= 40, id.allSatisfy(\.isHexDigit) else { throw GitIssue.unsupported }
            let parent = try? text(["rev-parse", "--verify", "--quiet", id + "^1"])
            base = try parent ?? text(["hash-object", "-t", "tree", "/dev/null"])
            (name, tip) = (try text(["show", "--no-patch", "--no-show-signature", "--format=%s", id]), id)
        }
        let list = ["diff", "--no-color", "--no-ext-diff", "--no-textconv", "--find-renames", "-z"], range = [base] + [tip].compactMap { $0 }
        var counts: [String: (Int?, Int?)] = [:]
        var fields = try records(list + ["--numstat"] + range + ["--"])
        while let field = fields.next() {
            let parts = field.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3 else { throw GitIssue.unsupported }
            var path = String(parts[2])
            // A renamed file has its two names in fields of their own.
            if path.isEmpty {
                guard fields.next() != nil, let new = fields.next() else { throw GitIssue.unsupported }
                path = new
            }
            counts[path] = (Int(parts[0]), Int(parts[1]))
        }
        var files: [String: GitDelta] = [:]
        fields = try records(list + ["--name-status"] + range + ["--"])
        while let status = fields.next() {
            guard let first = fields.next() else { throw GitIssue.unsupported }
            let letter = status.prefix(1)
            var path = first, original: String?
            if letter == "R" || letter == "C" {
                guard let new = fields.next() else { throw GitIssue.unsupported }
                (path, original) = (new, first)
            }
            // Git names a conflicted file twice.
            if letter == "U", files[path] != nil { continue }
            let kind: GitDelta.Kind = letter == "A" ? .added : letter == "D" ? .removed : original != nil ? .moved : .changed
            files[path] = GitDelta(path: path, original: original, kind: kind,
                                   added: counts[path]?.0, removed: counts[path]?.1, untracked: false)
        }
        // Taken out of Git but still on the disk: Git already lists it as removed, and that is what a commit does.
        for change in state.changes where tip == nil && change.untracked && files[change.path] == nil {
            files[change.path] = GitDelta(path: change.path, original: nil, kind: .added, added: nil, removed: nil, untracked: true)
        }
        return GitComparison(base: base, name: name, files: files.values.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }, tip: tip)
    }

    public func patch(_ file: GitDelta, since base: String, until tip: String? = nil, style: GitDiffStyle = GitDiffStyle()) throws -> GitPatch {
        let head = try? text(["rev-parse", "--verify", "--quiet", "HEAD"])
        if file.untracked { return try untracked(file.path, head: head) }
        let data = try git(style.arguments + [base] + [tip].compactMap { $0 } + ["--"] + [file.original, file.path].compactMap { $0 }, limit: 2 * 1024 * 1024)
        return try GitPatch(path: file.path, original: file.original, staged: false, head: head,
                            diff: String(decoding: data, as: UTF8.self), base: String(base.prefix(10)))
    }

    /// The bytes before and after, for pictures. `base` is a commit, or "" for the index.
    public func versions(_ path: String, original: String? = nil, since base: String, until tip: String? = nil, staged: Bool = false) throws -> (old: Data?, new: Data?) {
        let limit = 32 * 1024 * 1024
        let old = try? git(["cat-file", "blob", base + ":" + (original ?? path)], limit: limit)
        let new = staged || tip != nil ? try? git(["cat-file", "blob", (tip ?? "") + ":" + path], limit: limit)
            : try? WorktreeFiles.readBytes(root: URL(fileURLWithPath: root), path: path, limit: limit)
        return (old, new)
    }

    private func records(_ args: [String]) throws -> IndexingIterator<[String]> {
        guard let value = String(data: try git(args), encoding: .utf8) else { throw GitIssue.unsupported }
        return value.split(separator: "\0", omittingEmptySubsequences: false).dropLast().map(String.init).makeIterator()
    }

    private func mainBranch(_ state: GitSnapshot) throws -> GitSource? {
        let refs = try refs(state)
        if let base = refs.base { return base }
        // On the main branch itself its remote copy counts. A repository without remotes has only its own main branch.
        if let own = refs.own { return own }
        return try branches().first { ["main", "master"].contains($0) && $0 != state.branch }.map { GitSource(remote: ".", ref: "refs/heads/" + $0) }
    }
}

extension GitPatch {
    /// One line of the side by side view. A hunk header or a note has only `left`.
    public struct Pair: Identifiable, Equatable, Sendable {
        public let id: Int
        public let left: Row?
        public let right: Row?
        public var wide: Bool { left?.kind == .hunk || left?.kind == .info }
    }

    public func pairs() -> [Pair] {
        var result: [Pair] = [], removed: [Row] = [], added: [Row] = []
        func flush() {
            for i in 0..<max(removed.count, added.count) {
                let left = i < removed.count ? removed[i] : nil, right = i < added.count ? added[i] : nil
                result.append(Pair(id: (left ?? right)!.id, left: left, right: right))
            }
            removed = []
            added = []
        }
        for row in rows {
            switch row.kind {
            case .removed:
                if !added.isEmpty { flush() }
                removed.append(row)
            case .added: added.append(row)
            case .context: flush(); result.append(Pair(id: row.id, left: row, right: row))
            case .hunk, .info:
                // "No newline at end of file" stands between the two sides of one change.
                if row.kind == .info, !removed.isEmpty || !added.isEmpty { continue }
                flush()
                result.append(Pair(id: row.id, left: row, right: nil))
            }
        }
        flush()
        return result
    }

    /// The first row of every block of changed lines.
    public var stops: [Int] {
        var result: [Int] = [], inside = false
        for row in rows where row.kind != .info {
            let changed = row.kind == .added || row.kind == .removed
            if changed, !inside { result.append(row.id) }
            inside = changed
        }
        return result
    }

    /// The parts of a changed line that differ from its partner, as UTF-16 ranges by row.
    /// Lines that have little in common are left out: marking everything helps nobody.
    public func details() -> [Int: [NSRange]] {
        var result: [Int: [NSRange]] = [:]
        for pair in pairs() {
            guard let left = pair.left, let right = pair.right, left.kind == .removed, right.kind == .added,
                  left.text.utf8.count <= 1000, right.text.utf8.count <= 1000 else { continue }
            let old = Self.words(left.text), new = Self.words(right.text)
            guard old.count <= 200, new.count <= 200 else { continue }
            var gone = Set<Int>(), came = Set<Int>()
            for change in new.difference(from: old) {
                switch change {
                case .remove(let offset, _, _): gone.insert(offset)
                case .insert(let offset, _, _): came.insert(offset)
                }
            }
            func weight(_ words: [Substring], _ keep: (Int) -> Bool) -> Int {
                words.enumerated().reduce(0) { $0 + (keep($1.offset) && !$1.element.allSatisfy(\.isWhitespace) ? $1.element.count : 0) }
            }
            let shared = weight(old) { !gone.contains($0) }
            guard shared * 3 >= max(weight(old) { _ in true }, weight(new) { _ in true }) else { continue }
            result[left.id] = Self.ranges(old, gone)
            result[right.id] = Self.ranges(new, came)
        }
        return result
    }

    private static func words(_ text: String) -> [Substring] {
        func kind(_ c: Character) -> Int { c.isLetter || c.isNumber || c == "_" ? 0 : c.isWhitespace ? 1 : 2 }
        var result: [Substring] = [], start = text.startIndex
        while start < text.endIndex {
            let first = kind(text[start])
            var end = text.index(after: start)
            while first != 2, end < text.endIndex, kind(text[end]) == first { end = text.index(after: end) }
            result.append(text[start..<end])
            start = end
        }
        return result
    }

    private static func ranges(_ words: [Substring], _ marked: Set<Int>) -> [NSRange] {
        var result: [NSRange] = [], offset = 0
        for (index, word) in words.enumerated() {
            let length = word.utf16.count
            if marked.contains(index) {
                if let last = result.last, NSMaxRange(last) == offset { result[result.count - 1].length += length }
                else { result.append(NSRange(location: offset, length: length)) }
            }
            offset += length
        }
        return result
    }
}
