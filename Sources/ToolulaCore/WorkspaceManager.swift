import Foundation

public enum WorkspaceError: LocalizedError, Sendable {
    case pathNotFound(String)
    case projectNotFound(String)
    case worktreeNotFound(String)
    case ambiguousSelector(String, [String])
    case cannotRemoveMainWorktree
    case gitFailed(String)
    case invalidArgument(String)

    public var errorDescription: String? {
        switch self {
        case .pathNotFound(let p): return "Path does not exist: \(p)"
        case .projectNotFound(let s): return "Project not found: \(s)"
        case .worktreeNotFound(let s): return "Worktree not found: \(s)"
        case .ambiguousSelector(let s, let candidates):
            return "Selector '\(s)' is ambiguous. Matches: \(candidates.joined(separator: ", "))"
        case .cannotRemoveMainWorktree:
            return "Cannot remove the main project checkout/folder without --force."
        case .gitFailed(let m): return "Git error: \(m)"
        case .invalidArgument(let m): return m
        }
    }
}

/// Manages Projects (Git repositories and native folder workspaces) and Worktree lifecycles,
/// backing isolated workspaces on top of Orkyn's SQLite store.
public final class WorkspaceManager: @unchecked Sendable {
    public let store: ToolulaDatabase
    public let layout: CorePathLayout

    public init(store: ToolulaDatabase, layout: CorePathLayout = .default) {
        self.store = store
        self.layout = layout
    }

    // MARK: - Projects

    @discardableResult
    public func addProject(path rawPath: String, kind explicitKind: ProjectKind? = nil, name explicitName: String? = nil) throws -> ProjectRecord {
        let inputURL = URL(fileURLWithPath: (rawPath as NSString).expandingTildeInPath).standardizedFileURL
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: inputURL.path, isDirectory: &isDir), isDir.boolValue else {
            throw WorkspaceError.pathNotFound(inputURL.path)
        }

        let detectedGitTop = Self.gitTopLevel(at: inputURL)
        let kind: ProjectKind = explicitKind ?? (detectedGitTop != nil ? .git : .folder)
        let rootURL = (kind == .git ? (detectedGitTop ?? inputURL) : inputURL).standardizedFileURL

        if var existing = try store.project(rootPath: rootURL.path) {
            if let explicitName, !explicitName.isEmpty {
                existing.name = explicitName
                existing.updatedAt = Date()
                try store.upsertProject(existing)
            }
            try ensureMainWorktree(for: existing)
            return existing
        }

        let projectName = (explicitName?.isEmpty == false ? explicitName! : rootURL.lastPathComponent)
        let defaultRef = kind == .git ? Self.detectDefaultBaseRef(at: rootURL) : nil
        let project = ProjectRecord(
            name: projectName,
            rootPath: rootURL.path,
            kind: kind,
            defaultBaseRef: defaultRef,
            worktreeBasePath: layout.worktrees.appendingPathComponent(Self.slug(projectName), isDirectory: true).path
        )
        try store.upsertProject(project)
        try ensureMainWorktree(for: project)
        return project
    }

    public func listProjects(includeHidden: Bool = false) throws -> [ProjectRecord] {
        try store.listProjects(includeHidden: includeHidden)
    }

    public func resolveProject(_ selector: String) throws -> ProjectRecord {
        let projects = try store.listProjects(includeHidden: true)
        if selector.hasPrefix("id:") {
            let id = String(selector.dropFirst(3))
            if let match = projects.first(where: { $0.id == id }) { return match }
            throw WorkspaceError.projectNotFound(selector)
        }
        if selector.hasPrefix("path:") {
            let target = URL(fileURLWithPath: String(selector.dropFirst(5))).standardizedFileURL.path
            if let match = projects.first(where: { $0.rootPath == target }) { return match }
            throw WorkspaceError.projectNotFound(selector)
        }
        if selector.hasPrefix("name:") {
            let target = String(selector.dropFirst(5))
            let matches = projects.filter { $0.name.caseInsensitiveCompare(target) == .orderedSame }
            if matches.count == 1 { return matches[0] }
            if matches.count > 1 { throw WorkspaceError.ambiguousSelector(selector, matches.map(\.id)) }
            throw WorkspaceError.projectNotFound(selector)
        }
        if let byId = projects.first(where: { $0.id == selector }) { return byId }
        let byName = projects.filter { $0.name.caseInsensitiveCompare(selector) == .orderedSame }
        if byName.count == 1 { return byName[0] }
        if byName.count > 1 { throw WorkspaceError.ambiguousSelector(selector, byName.map(\.id)) }
        let targetPath = URL(fileURLWithPath: selector).standardizedFileURL.path
        if let byPath = projects.first(where: { $0.rootPath == targetPath }) { return byPath }
        throw WorkspaceError.projectNotFound(selector)
    }

    // MARK: - Worktrees

    public func listWorktrees(projectSelector: String? = nil) throws -> [WorktreeRecord] {
        if let projectSelector {
            let project = try resolveProject(projectSelector)
            return try store.listWorktrees(projectId: project.id)
        }
        return try store.listWorktrees(projectId: nil)
    }

    public func currentWorktree(cwd: String = FileManager.default.currentDirectoryPath) throws -> WorktreeRecord? {
        let normalized = URL(fileURLWithPath: cwd).standardizedFileURL.path
        let all = try store.listWorktrees()
        return all
            .filter { normalized == $0.path || normalized.hasPrefix($0.path + "/") }
            .max(by: { $0.path.count < $1.path.count })
    }

    public func resolveWorktree(_ selector: String, cwd: String = FileManager.default.currentDirectoryPath) throws -> WorktreeRecord {
        let trimmed = selector.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "active" || trimmed == "current" {
            if let cur = try currentWorktree(cwd: cwd) { return cur }
            throw WorkspaceError.worktreeNotFound(selector)
        }
        let all = try store.listWorktrees()
        if trimmed.hasPrefix("id:") {
            let target = String(trimmed.dropFirst(3))
            if let match = all.first(where: { $0.id == target }) { return match }
            throw WorkspaceError.worktreeNotFound(selector)
        }
        if trimmed.hasPrefix("path:") {
            let target = URL(fileURLWithPath: String(trimmed.dropFirst(5))).standardizedFileURL.path
            if let match = all.first(where: { $0.path == target }) { return match }
            throw WorkspaceError.worktreeNotFound(selector)
        }
        if trimmed.hasPrefix("branch:") {
            let target = String(trimmed.dropFirst(7))
            let matches = all.filter { $0.branch == target }
            if matches.count == 1 { return matches[0] }
            if matches.count > 1 { throw WorkspaceError.ambiguousSelector(selector, matches.map(\.id)) }
            throw WorkspaceError.worktreeNotFound(selector)
        }
        if trimmed.hasPrefix("name:") {
            let target = String(trimmed.dropFirst(5))
            let matches = all.filter {
                $0.name.caseInsensitiveCompare(target) == .orderedSame ||
                ($0.displayName?.caseInsensitiveCompare(target) == .orderedSame)
            }
            if matches.count == 1 { return matches[0] }
            if matches.count > 1 { throw WorkspaceError.ambiguousSelector(selector, matches.map(\.id)) }
            throw WorkspaceError.worktreeNotFound(selector)
        }
        if let byId = all.first(where: { $0.id == trimmed }) { return byId }
        let byName = all.filter {
            $0.name.caseInsensitiveCompare(trimmed) == .orderedSame ||
            ($0.displayName?.caseInsensitiveCompare(trimmed) == .orderedSame)
        }
        if byName.count == 1 { return byName[0] }
        if byName.count > 1 { throw WorkspaceError.ambiguousSelector(selector, byName.map(\.id)) }
        throw WorkspaceError.worktreeNotFound(selector)
    }

    /// A branch that exists already.
    public enum Checkout: Sendable { case local(String), remote(String, as: String) }

    @discardableResult
    public func createWorktree(
        name: String,
        projectSelector: String? = nil,
        parentSelector: String? = nil,
        noParent: Bool = false,
        baseBranch: String? = nil,
        comment: String? = nil,
        customPath: String? = nil,
        checkout: Checkout? = nil,
        cwd: String = FileManager.default.currentDirectoryPath
    ) throws -> WorktreeRecord {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            throw WorkspaceError.invalidArgument("Worktree name cannot be empty.")
        }

        let parentWorktree: WorktreeRecord?
        if noParent {
            parentWorktree = nil
        } else if let parentSelector {
            parentWorktree = try resolveWorktree(parentSelector, cwd: cwd)
        } else {
            parentWorktree = try currentWorktree(cwd: cwd)
        }

        let project: ProjectRecord
        if let projectSelector {
            project = try resolveProject(projectSelector)
        } else if let parentWorktree, let parentProj = try store.project(id: parentWorktree.projectId) {
            project = parentProj
        } else if let detectedTop = Self.gitTopLevel(at: URL(fileURLWithPath: cwd)) {
            project = try addProject(path: detectedTop.path, kind: .git)
        } else {
            throw WorkspaceError.projectNotFound("No --project specified and current directory is not in a registered project.")
        }

        let slug = Self.slug(trimmedName)
        let baseDir = project.worktreeBasePath
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? layout.worktrees.appendingPathComponent(Self.slug(project.name), isDirectory: true)
        let targetURL = customPath.map { URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL }
            ?? uniqueDirectory(baseDir.appendingPathComponent(slug, isDirectory: true))

        var branchName: String?
        var resolvedBaseRef: String?

        switch project.kind {
        case .git:
            try FileManager.default.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let baseRef = baseBranch ?? project.defaultBaseRef ?? Self.detectDefaultBaseRef(at: URL(fileURLWithPath: project.rootPath)) ?? "HEAD"
            resolvedBaseRef = baseRef
            switch checkout {
            case .local(let branch):
                branchName = branch
                _ = try Self.runGit(["worktree", "add", targetURL.path, branch], cwd: project.rootPath)
            case .remote(let remote, let branch):
                branchName = branch
                _ = try Self.runGit(["worktree", "add", "--track", "-b", branch, targetURL.path, remote], cwd: project.rootPath)
            case nil:
                let candidateBranch = uniqueGitBranch(slug, repoPath: project.rootPath)
                branchName = candidateBranch
                _ = try Self.runGit(["worktree", "add", "-b", candidateBranch, targetURL.path, baseRef], cwd: project.rootPath)
            }

        case .folder:
            try FileManager.default.createDirectory(at: targetURL, withIntermediateDirectories: true)
        }

        let record = WorktreeRecord(
            projectId: project.id,
            name: trimmedName,
            displayName: trimmedName,
            path: targetURL.path,
            branch: branchName,
            baseRef: resolvedBaseRef,
            parentWorktreeId: parentWorktree?.id,
            status: .idle,
            comment: comment,
            unread: false,
            linkedRefs: [],
            isMain: false
        )
        try store.upsertWorktree(record)
        return record
    }

    @discardableResult
    public func setWorktree(
        selector: String,
        displayName: String? = nil,
        status: WorkspaceStatus? = nil,
        comment: String? = nil,
        unread: Bool? = nil,
        parentSelector: String? = nil,
        clearParent: Bool = false,
        cwd: String = FileManager.default.currentDirectoryPath
    ) throws -> WorktreeRecord {
        var record = try resolveWorktree(selector, cwd: cwd)
        if let displayName { record.displayName = displayName }
        if let status { record.status = status }
        if let comment { record.comment = comment }
        if let unread { record.unread = unread }
        if clearParent {
            record.parentWorktreeId = nil
        } else if let parentSelector {
            let parent = try resolveWorktree(parentSelector, cwd: cwd)
            guard parent.id != record.id else {
                throw WorkspaceError.invalidArgument("A worktree cannot be its own parent.")
            }
            record.parentWorktreeId = parent.id
        }
        record.updatedAt = Date()
        try store.upsertWorktree(record)
        return record
    }

    public func removeWorktree(selector: String, force: Bool = false, cwd: String = FileManager.default.currentDirectoryPath) throws {
        let record = try resolveWorktree(selector, cwd: cwd)
        if record.isMain && !force {
            throw WorkspaceError.cannotRemoveMainWorktree
        }
        if let project = try store.project(id: record.projectId), project.kind == .git, !record.isMain {
            if FileManager.default.fileExists(atPath: record.path) {
                var args = ["worktree", "remove"]
                if force { args.append("--force") }
                args.append(record.path)
                _ = try Self.runGit(args, cwd: project.rootPath)
            } else {
                _ = try? Self.runGit(["worktree", "prune"], cwd: project.rootPath)
            }
        }
        try store.deleteWorktree(id: record.id)
    }

    public func changedFiles(selector: String, cwd: String = FileManager.default.currentDirectoryPath) throws -> [ChangedFile] {
        let record = try resolveWorktree(selector, cwd: cwd)
        guard let project = try store.project(id: record.projectId), project.kind == .git else {
            return []
        }
        return try GitWorkbench(root: record.path).snapshot().files
    }

    public func diffText(selector: String, filePath: String? = nil, staged: Bool = false, cwd: String = FileManager.default.currentDirectoryPath) throws -> String {
        let record = try resolveWorktree(selector, cwd: cwd)
        guard let project = try store.project(id: record.projectId), project.kind == .git else {
            return ""
        }
        var args = ["diff"]
        if staged { args.append("--staged") }
        if let filePath, !filePath.isEmpty {
            args.append("--")
            args.append(filePath)
        }
        return try Self.runGit(args, cwd: record.path)
    }

    /// Summarizes working-tree changes (staged + unstaged + untracked files) for a worktree.
    public func diffStat(selector: String, cwd: String = FileManager.default.currentDirectoryPath) throws -> DiffStat {
        let record = try resolveWorktree(selector, cwd: cwd)
        guard let project = try store.project(id: record.projectId), project.kind == .git else {
            return DiffStat()
        }
        let changed = try changedFiles(selector: "id:\(record.id)", cwd: cwd)
        let numstat = (try? Self.runGit(["diff", "HEAD", "--numstat"], cwd: record.path)) ?? ""
        var adds = 0
        var dels = 0
        for line in numstat.split(separator: "\n", omittingEmptySubsequences: true) {
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
            if parts.count >= 2 {
                adds += Int(parts[0]) ?? 0
                dels += Int(parts[1]) ?? 0
            }
        }
        return DiffStat(filesChanged: changed.count, additions: adds, deletions: dels)
    }

    /// Commits pending changes in a child worktree (if any) and merges its branch cleanly into parent/target worktree.
    @discardableResult
    public func mergeWorktree(
        sourceSelector: String,
        targetSelector: String? = nil,
        commitMessage: String? = nil,
        removeSourceAfterMerge: Bool = false,
        cwd: String = FileManager.default.currentDirectoryPath
    ) throws -> MergeOutcome {
        let source = try resolveWorktree(sourceSelector, cwd: cwd)
        if let worker = try store.listFleetWorkers().first(where: { $0.worktreeId == source.id && $0.nativeSessionID != nil }) {
            return try adoptFleetWorker(worker, target: targetSelector, message: commitMessage, remove: removeSourceAfterMerge)
        }
        return try mergeVerifiedWorktree(sourceSelector: sourceSelector, targetSelector: targetSelector,
                                         commitMessage: commitMessage, removeSourceAfterMerge: removeSourceAfterMerge,
                                         verified: nil, cwd: cwd)
    }

    func mergeVerifiedWorktree(sourceSelector: String, targetSelector: String?, commitMessage: String?,
                               removeSourceAfterMerge: Bool, verified: FleetSnapshot?,
                               cwd: String = FileManager.default.currentDirectoryPath) throws -> MergeOutcome {
        var source = try resolveWorktree(sourceSelector, cwd: cwd)
        guard let project = try store.project(id: source.projectId), project.kind == .git else {
            throw WorkspaceError.invalidArgument("Merging branches requires a Git project.")
        }
        guard let sourceBranch = source.branch, !sourceBranch.isEmpty else {
            throw WorkspaceError.invalidArgument("Source worktree has no Git branch.")
        }

        let target: WorktreeRecord
        if let targetSelector {
            target = try resolveWorktree(targetSelector, cwd: cwd)
        } else if let parentId = source.parentWorktreeId {
            target = try resolveWorktree("id:\(parentId)", cwd: cwd)
        } else {
            let all = try store.listWorktrees(projectId: project.id)
            guard let mainWT = all.first(where: { $0.isMain }) else {
                throw WorkspaceError.worktreeNotFound("target worktree")
            }
            target = mainWT
        }

        guard target.id != source.id else {
            throw WorkspaceError.invalidArgument("Source and target worktrees cannot be the same.")
        }
        guard let targetBranch = target.branch, !targetBranch.isEmpty else {
            throw WorkspaceError.invalidArgument("Target worktree has no active Git branch.")
        }

        let dirtyTarget = try changedFiles(selector: "id:\(target.id)", cwd: cwd)
        guard dirtyTarget.isEmpty else { throw WorkspaceError.gitFailed("Target worktree has uncommitted changes.") }
        let dirtySource = try changedFiles(selector: "id:\(source.id)", cwd: cwd)
        if !dirtySource.isEmpty {
            _ = try Self.runGit(["add", "-A"], cwd: source.path)
            let msg = (commitMessage?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
                ?? "Orkyn: apply changes from \(source.displayName ?? source.name)"
            _ = try Self.runGit(["commit", "-m", msg], cwd: source.path)
        }

        var mergeRef = sourceBranch
        if let verified {
            func ref(_ name: String, in path: String) throws -> String {
                try Self.runGit(["rev-parse", name], cwd: path).trimmingCharacters(in: .newlines)
            }
            mergeRef = try ref("HEAD", in: source.path)
            guard try ref("HEAD", in: target.path) == verified.parent,
                  try ref("HEAD^{tree}", in: source.path) == verified.tree,
                  Self.currentBranch(at: URL(fileURLWithPath: source.path)) == sourceBranch,
                  Self.currentBranch(at: URL(fileURLWithPath: target.path)) == targetBranch else {
                throw FleetCheckError.stale
            }
        }

        let mergeOutput: String
        do {
            mergeOutput = try Self.runGit(["merge", "--no-edit", "--no-ff", mergeRef], cwd: target.path)
        } catch {
            _ = try? Self.runGit(["merge", "--abort"], cwd: target.path)
            throw error
        }

        source.status = .done
        source.updatedAt = Date()
        try store.upsertWorktree(source)

        if removeSourceAfterMerge && !source.isMain {
            try removeWorktree(selector: "id:\(source.id)", force: true, cwd: cwd)
            _ = try? Self.runGit(["branch", "-d", sourceBranch], cwd: project.rootPath)
        }

        return MergeOutcome(
            sourceWorktreeId: source.id,
            targetWorktreeId: target.id,
            sourceBranch: sourceBranch,
            targetBranch: targetBranch,
            output: mergeOutput.trimmingCharacters(in: .whitespacesAndNewlines),
            removedSource: removeSourceAfterMerge && !source.isMain
        )
    }

    // MARK: - Helpers

    /// A folder that began to use Git after it was added can have worktrees from now on.
    func adoptGit(_ id: String) throws {
        guard var project = try store.project(id: id), project.kind == .folder, FileManager.default.fileExists(atPath: project.rootPath + "/.git") else { return }
        let url = URL(fileURLWithPath: project.rootPath)
        (project.kind, project.defaultBaseRef, project.updatedAt) = (.git, Self.detectDefaultBaseRef(at: url), Date())
        try store.upsertProject(project)
        guard var main = try store.worktree(path: project.rootPath) else { return }
        (main.branch, main.baseRef) = (Self.currentBranch(at: url), project.defaultBaseRef)
        try store.upsertWorktree(main)
    }

    private func ensureMainWorktree(for project: ProjectRecord) throws {
        if try store.worktree(path: project.rootPath) != nil { return }
        let branch = project.kind == .git ? Self.currentBranch(at: URL(fileURLWithPath: project.rootPath)) : nil
        let main = WorktreeRecord(
            projectId: project.id,
            name: project.name,
            displayName: project.name,
            path: project.rootPath,
            branch: branch,
            baseRef: project.defaultBaseRef,
            parentWorktreeId: nil,
            status: .idle,
            isMain: true
        )
        try store.upsertWorktree(main)
    }

    private func uniqueDirectory(_ preferred: URL) -> URL {
        let fm = FileManager.default
        if !fm.fileExists(atPath: preferred.path) { return preferred }
        var idx = 2
        while true {
            let candidate = preferred.deletingLastPathComponent()
                .appendingPathComponent("\(preferred.lastPathComponent)-\(idx)", isDirectory: true)
            if !fm.fileExists(atPath: candidate.path) { return candidate }
            idx += 1
        }
    }

    private func uniqueGitBranch(_ base: String, repoPath: String) -> String {
        var candidate = base
        var idx = 2
        while Self.gitBranchExists(candidate, repoPath: repoPath) {
            candidate = "\(base)-\(idx)"
            idx += 1
        }
        return candidate
    }

    static func slug(_ raw: String) -> String {
        let lowered = raw.lowercased()
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        var out = ""
        var prevDash = false
        for scalar in lowered.unicodeScalars {
            if allowed.contains(scalar) {
                out.unicodeScalars.append(scalar)
                prevDash = false
            } else if !prevDash && !out.isEmpty {
                out.append("-")
                prevDash = true
            }
        }
        while out.hasSuffix("-") { out.removeLast() }
        return out.isEmpty ? "workspace-\(UUID().uuidString.prefix(6).lowercased())" : out
    }

    static func gitTopLevel(at url: URL) -> URL? {
        guard let out = try? runGit(["rev-parse", "--show-toplevel"], cwd: url.path) else { return nil }
        let trimmed = out.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : URL(fileURLWithPath: trimmed, isDirectory: true).standardizedFileURL
    }

    static func currentBranch(at url: URL) -> String? {
        guard let out = try? runGit(["rev-parse", "--abbrev-ref", "HEAD"], cwd: url.path) else { return nil }
        let trimmed = out.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func detectDefaultBaseRef(at url: URL) -> String? {
        if let sym = try? runGit(["symbolic-ref", "--short", "refs/remotes/origin/HEAD"], cwd: url.path) {
            let trimmed = sym.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        for candidate in ["main", "master"] {
            if gitBranchExists(candidate, repoPath: url.path) { return candidate }
        }
        return currentBranch(at: url)
    }

    static func gitBranchExists(_ branch: String, repoPath: String) -> Bool {
        (try? runGit(["show-ref", "--verify", "--quiet", "refs/heads/\(branch)"], cwd: repoPath)) != nil
    }

    @discardableResult
    static func runGit(_ args: [String], cwd: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = args
        process.currentDirectoryURL = URL(fileURLWithPath: cwd, isDirectory: true)
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()
        let outData = stdout.fileHandleForReading.readDataToEndOfFile()
        let errData = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let outStr = String(decoding: outData, as: UTF8.self)
        if process.terminationStatus != 0 {
            let errStr = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw WorkspaceError.gitFailed(errStr.isEmpty ? outStr : errStr)
        }
        return outStr
    }
}
