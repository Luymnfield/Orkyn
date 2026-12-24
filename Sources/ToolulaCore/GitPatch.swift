import Foundation

public struct GitPatch: Equatable, Sendable {
    public struct Row: Identifiable, Equatable, Sendable {
        public enum Kind: Sendable { case hunk, added, removed, context, info }
        public let id: Int
        public let kind: Kind
        public let old: Int?
        public let new: Int?
        public let text: String
        public var address: String? {
            if let new { return "L\(new)" }
            if let old { return "−L\(old)" }
            return nil
        }
    }

    public let path: String
    public let original: String?
    public let staged: Bool
    public let conflict: Bool
    public let binary: Bool
    private let theirs: Bool
    public let head: String?
    /// The commit on the old side, if it is neither HEAD nor the index.
    private let base: String?
    public private(set) var rows: [Row] = []

    init(path: String, original: String? = nil, staged: Bool, conflict: Bool = false,
         head: String? = nil, diff: String, binary: Bool = false, theirs: Bool = false, base: String? = nil) throws {
        self.base = base
        self.theirs = theirs
        self.path = path
        self.original = original
        self.staged = staged
        self.conflict = conflict
        self.head = head
        self.binary = binary || diff.contains("\nBinary files ") || diff.contains("\nGIT binary patch")
        guard !self.binary else { return }
        var old = 0, new = 0, left = 0, right = 0
        func range(_ field: Substring, sign: Character) throws -> (Int, Int) {
            let pair = field.dropFirst().split(separator: ",")
            guard field.first == sign, let offset = pair.first.flatMap({ Int($0) }),
                  let count = pair.count == 1 ? 1 : Int(pair[1]),
                  offset >= 0, count >= 0, count <= Int.max - offset else { throw GitIssue.unsupported }
            return (offset, count)
        }
        let lines = diff.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false)
        for line in lines {
            guard rows.count < 50_000, line.utf8.count <= 100_000 else { throw GitIssue.tooLarge }
            if line.hasPrefix("@@ ") {
                let fields = line.split(separator: " ", maxSplits: 3)
                guard fields.count == 4, left == 0, right == 0 else { throw GitIssue.unsupported }
                (old, left) = try range(fields[1], sign: "-")
                (new, right) = try range(fields[2], sign: "+")
                rows.append(Row(id: rows.count, kind: .hunk, old: nil, new: nil, text: String(line)))
            } else if line.hasPrefix("\\ ") || (left == 0 && right == 0) {
                if line.hasPrefix("\\ ") || ["rename ", "old mode ", "new mode ", "new file mode ", "deleted file mode "].contains(where: line.hasPrefix) {
                    rows.append(Row(id: rows.count, kind: .info, old: nil, new: nil, text: String(line)))
                }
            } else {
                let kind: Row.Kind
                switch line.first {
                case "+": kind = .added
                case "-": kind = .removed
                case " ": kind = .context
                default: throw GitIssue.unsupported
                }
                guard kind == .added || left > 0, kind == .removed || right > 0 else { throw GitIssue.unsupported }
                rows.append(Row(id: rows.count, kind: kind, old: kind == .added ? nil : old,
                                new: kind == .removed ? nil : new, text: String(line.dropFirst())))
                if kind != .added { left -= 1; old += 1 }
                if kind != .removed { right -= 1; new += 1 }
            }
        }
        guard left == 0, right == 0 else { throw GitIssue.unsupported }
    }

    public func annotation(row id: Int, note: String) -> String? {
        guard rows.indices.contains(id), let line = rows[id].new ?? rows[id].old else { return nil }
        let row = rows[id]
        let note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !note.isEmpty else { return nil }
        let file = row.new == nil ? original ?? path : path
        let side = row.new == nil ? base ?? (staged ? "HEAD" : conflict ? (theirs ? "theirs" : "ours") : "index") : (staged ? "index" : "worktree")
        let prefix = row.kind == .removed ? "-" : row.kind == .added ? "+" : " "
        let revision = head.map { String($0.prefix(10)) } ?? "unborn"
        return "[\(file)#L\(line) · \(side) · HEAD \(revision)]\n\(prefix)\(row.text)\n\n\(note)\n"
    }

    static func containsConflictMarkers(_ text: String) -> Bool {
        text.split(whereSeparator: \.isNewline).contains { line in
            guard let marker = line.first, "<=>|".contains(marker) else { return false }
            let run = line.prefix { $0 == marker }
            return run.count >= 7 && (run.count == line.count || line.dropFirst(run.count).first == " ")
        }
    }
}

extension GitWorkbench {
    public func patch(path: String, staged: Bool, style: GitDiffStyle = GitDiffStyle()) throws -> GitPatch {
        let state = try snapshot()
        guard let change = state.changes.first(where: { $0.path.utf8.elementsEqual(path.utf8) }),
              staged ? change.staged : (change.unstaged || change.conflict)
        else { return try GitPatch(path: path, staged: staged, head: state.head, diff: "") }
        if change.untracked { return try untracked(path, head: state.head) }
        var args = style.arguments
        if staged { args.append("--cached") }
        if change.conflict {
            // Compare a conflicted working file with stage 2, or stage 3 if deleted on our side.
            args.append(change.index == "D" || change.index == "U" && change.working == "A" ? "--theirs" : "--ours")
        }
        args.append("--")
        args += staged ? change.paths : [path]
        let data = try git(args, limit: 2 * 1024 * 1024)
        return try GitPatch(path: path, original: staged ? change.original : nil, staged: staged,
                            conflict: change.conflict, head: state.head, diff: String(decoding: data, as: UTF8.self),
                            theirs: change.conflict && args.prefix(while: { $0 != "--" }).contains("--theirs"))
    }

    func untracked(_ path: String, head: String?) throws -> GitPatch {
        let bytes: Data
        do { bytes = try WorktreeFiles.readBytes(root: URL(fileURLWithPath: root), path: path, limit: 2 * 1024 * 1024) }
        catch WorktreeFiles.ReadError.tooLarge {
            // A big picture is no reason to complain.
            if let start = try? FileHandle(forReadingFrom: URL(fileURLWithPath: root).appendingPathComponent(path)).read(upToCount: 8192), start.contains(0) {
                return try GitPatch(path: path, staged: false, head: head, diff: "", binary: true)
            }
            throw GitIssue.tooLarge
        }
        guard !bytes.contains(0), let file = String(data: bytes, encoding: .utf8) else {
            return try GitPatch(path: path, staged: false, head: head, diff: "", binary: true)
        }
        var lines = file.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        guard lines.count <= 49_998 else { throw GitIssue.tooLarge }
        guard !lines.isEmpty else { return try GitPatch(path: path, staged: false, head: head, diff: "") }
        let diff = "@@ -0,0 +1,\(lines.count) @@\n" + lines.map { "+" + $0 }.joined(separator: "\n")
        return try GitPatch(path: path, staged: false, head: head, diff: diff)
    }
}
