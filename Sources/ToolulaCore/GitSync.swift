import Foundation

/// A remote branch that this branch can take new commits from.
public struct GitSource: Equatable, Sendable {
    /// "." means a local branch: nothing to fetch.
    public let remote: String
    let ref: String
    public var name: String { ref.replacingOccurrences(of: "refs/remotes/", with: "").replacingOccurrences(of: "refs/heads/", with: "") }
}

/// What the buttons need to know beyond the state of the files.
public struct GitRefs: Sendable {
    public var branches: [String] = []
    public var remotes: [GitRemote] = []
    /// The remote copy of this branch.
    public var own: GitSource?
    /// The main branch of the project, unless `own` is that branch.
    public var base: GitSource?
    public var lastMessage = ""
    /// The last commit is on no remote branch, so changing it disturbs nobody.
    public var amendable = false
    /// Remotes whose copy of this branch contains commits that this branch no longer has.
    public var rewritten: Set<String> = []
    /// Commits that the remote copy lacks, and commits there that are missing here. Before the first push the main branch counts.
    public var ahead = 0
    public var behind = 0
    public init() {}
}

extension GitWorkbench {
    private func exists(_ ref: String) -> Bool { (try? git(["show-ref", "--verify", "--quiet", ref])) != nil }
    private func contains(_ ref: String) -> Bool { (try? git(["merge-base", "--is-ancestor", ref, "HEAD"])) != nil }

    /// The names that count as the main branch on a remote. They are never overwritten.
    func mainBranches(_ remote: String) throws -> Set<String> {
        let prefix = "refs/remotes/\(remote)/"
        let head = (try? text(["symbolic-ref", "--quiet", prefix + "HEAD"])).flatMap { $0.hasPrefix(prefix) ? String($0.dropFirst(prefix.count)) : nil }
        return Set(["main", "master"] + [head].compactMap { $0 })
    }

    public func refs(_ state: GitSnapshot) throws -> GitRefs {
        var refs = GitRefs()
        refs.branches = try branches()
        refs.remotes = try remotes()
        let names = refs.remotes.map(\.name)
        if let main = names.contains("origin") ? "origin" : names.first {
            let prefix = "refs/remotes/\(main)/"
            let head = try? text(["symbolic-ref", "--quiet", prefix + "HEAD"])
            if let ref = [head, prefix + "main", prefix + "master"].compactMap({ $0 }).first(where: exists) {
                refs.base = GitSource(remote: main, ref: ref)
            }
        }
        guard state.head != nil else { return refs }
        refs.lastMessage = try text(["log", "-1", "--format=%B"]).trimmingCharacters(in: .whitespacesAndNewlines)
        refs.amendable = try text(["for-each-ref", "--count=1", "--contains=HEAD", "refs/remotes/"]).isEmpty
        guard let branch = state.branch else { return refs }
        let upstream = try text(["for-each-ref", "--format=%(upstream:remotename)%09%(upstream)", "refs/heads/" + branch])
            .split(separator: "\t").map(String.init)
        if upstream.count == 2, exists(upstream[1]) { refs.own = GitSource(remote: upstream[0], ref: upstream[1]) }
        // A new workspace follows the main branch. Once its own branch is pushed, that one counts.
        if refs.own == nil || refs.own == refs.base,
           let remote = (refs.base.map { [$0.remote] } ?? names).first(where: { exists("refs/remotes/\($0)/\(branch)") }) {
            refs.own = GitSource(remote: remote, ref: "refs/remotes/\(remote)/\(branch)")
        }
        if refs.own == refs.base { refs.base = nil }
        if let other = refs.own ?? refs.base {
            let counts = try text(["rev-list", "--left-right", "--count", other.ref + "...HEAD"]).split(separator: "\t").compactMap { Int($0) }
            if counts.count == 2 { (refs.behind, refs.ahead) = (counts[0], counts[1]) }
        }
        refs.rewritten = Set(names.filter {
            let ref = "refs/remotes/\($0)/\(branch)"
            return exists(ref) && !contains(ref)
        })
        return refs
    }

    func change(_ action: GitAction, _ state: GitSnapshot) throws {
        switch action {
        case .stageAll:
            guard state.conflicts.isEmpty else { throw GitIssue.unresolved }
            _ = try git(["add", "--all"])
        case .unstageAll:
            guard state.conflicts.isEmpty else { throw GitIssue.unresolved }
            if state.head == nil { _ = try git(["rm", "-r", "--cached", "--quiet", "--", "."]) }
            else { _ = try git(["restore", "--staged", "--", "."]) }
        case .discard(let path):
            guard let file = state.changes.first(where: { $0.path.utf8.elementsEqual(path.utf8) }), file.unstaged,
                  file.untracked || ["M", "D", "T"].contains(file.working) else { throw GitIssue.stale }
            let url = URL(fileURLWithPath: root).appendingPathComponent(path)
            if file.working != "D" {
                // The Trash keeps the discarded version. A folder here is another repository.
                let kind = try FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType
                guard kind != .typeDirectory else { throw GitIssue.unsupported }
                try recycle(url)
            }
            if !file.untracked { _ = try git(["restore", "--worktree", "--", path]) }
        case .commitAll(let message):
            let message = message.trimmingCharacters(in: .whitespacesAndNewlines)
            guard state.conflicts.isEmpty else { throw GitIssue.unresolved }
            guard state.staged.isEmpty, !state.changes.isEmpty else { throw GitIssue.stale }
            guard !message.isEmpty, message.utf8.count <= 8192 else { throw GitIssue.invalidMessage }
            _ = try git(["add", "--all"])
            _ = try git(["commit", "-m", message], seconds: 300)
        case .amend(let message):
            let message = message.trimmingCharacters(in: .whitespacesAndNewlines)
            guard state.conflicts.isEmpty else { throw GitIssue.unresolved }
            guard !message.isEmpty, message.utf8.count <= 8192 else { throw GitIssue.invalidMessage }
            guard try refs(state).amendable else { throw GitIssue.published }
            _ = try git(["commit", "--amend", "-m", message], seconds: 300)
        case .update(let source, let rebase):
            let known = try refs(state)
            guard state.branch != nil, state.head != nil, source == known.own || source == known.base else { throw GitIssue.noSource }
            if source.remote != "." {
                _ = try git(["fetch", "--no-tags", "--recurse-submodules=no", "--", source.remote], network: .fetchFailed)
            }
            guard exists(source.ref) else { throw GitIssue.noSource }
            if contains(source.ref) { return }
            let forward = (try? git(["merge-base", "--is-ancestor", "HEAD", source.ref])) != nil
            // Git moves forward around unrelated edits. Anything else could not be undone cleanly.
            guard forward || state.changes.allSatisfy(\.untracked) else { throw GitIssue.uncommitted }
            try pausing {
                if forward { _ = try git(["merge", "--ff-only", source.ref], seconds: 300) }
                else if rebase { _ = try git(["rebase", source.ref], seconds: 300) }
                else { _ = try git(["merge", "--no-edit", source.ref], seconds: 300) }
            }
        case .proceed:
            guard state.rebasing, state.conflicts.isEmpty else { throw GitIssue.unresolved }
            try pausing { _ = try git(["rebase", "--continue"], seconds: 300) }
        case .abort:
            guard state.paused else { throw GitIssue.stale }
            _ = try git([state.rebasing ? "rebase" : "merge", "--abort"], seconds: 300)
        default: throw GitIssue.unsupported
        }
    }

    /// Git reports a conflict as a failure. The user can go on from there, so say so.
    private func pausing(_ work: () throws -> Void) throws {
        do { try work() }
        catch {
            if let now = try? snapshot(), !now.conflicts.isEmpty { throw GitIssue.conflicts }
            throw error
        }
    }
}
