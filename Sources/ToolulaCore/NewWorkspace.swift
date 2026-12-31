import Foundation

public enum WorkspaceIssue: LocalizedError, Equatable, Sendable {
    case otherRepository, notFound, opened, badStart, unsaved, children, running, changed
    public var errorDescription: String? {
        switch self {
        case .otherRepository: return String(localized: "这个链接属于另一个仓库。")
        case .notFound: return String(localized: "在 GitHub 上没有找到这个编号。")
        case .opened: return String(localized: "这个分支已经在另一个工作区里打开。")
        case .badStart: return String(localized: "起始分支不存在，请重新选择。")
        case .unsaved: return String(localized: "这个工作区还有没提交的改动。请先提交或放弃改动，再移除。")
        case .children: return String(localized: "请先移除从它分出去的工作区。")
        case .running: return String(localized: "这个工作区还在使用，请先停止里面的任务。")
        case .changed: return String(localized: "工作区刚刚有变化，这次没有移除。")
        }
    }
}

/// What a project does for each new workspace.
public struct WorkspaceSetup: Codable, Equatable, Sendable {
    /// Brings the local settings files along that Git ignores.
    public var copies = true
    public var script = ""
    public var runs = false
    public var cleans = false
    public init() {}
}

/// What the user typed into the one field for a new workspace.
public enum WorkspaceSource: Equatable, Sendable {
    case name(String), branch(String), number(Int)

    public static func parse(_ text: String, branches: [String], repositories: [GitHubRepository]) throws -> WorkspaceSource? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if branches.contains(text) { return .branch(text) }
        if text.range(of: #"^#\d{1,9}$"#, options: .regularExpression) != nil { return Int(text.dropFirst()).flatMap { $0 > 0 ? .number($0) : nil } }
        guard let link = URLComponents(string: text), link.scheme == "https", link.host?.lowercased() == "github.com" else { return .name(text) }
        let parts = link.path.split(separator: "/").map(String.init)
        guard parts.count >= 4, let repository = GitHubRepository(remote: "https://github.com/\(parts[0])/\(parts[1])") else { return .name(text) }
        guard repositories.contains(where: { $0.id == repository.id }) else { throw WorkspaceIssue.otherRepository }
        if ["pull", "issues"].contains(parts[2]), let number = Int(parts[3]), number > 0 { return .number(number) }
        if parts[2] == "tree" {
            let branch = parts.dropFirst(3).joined(separator: "/")
            guard let known = [branch, "origin/" + branch].first(where: branches.contains) else { throw WorkspaceIssue.badStart }
            return .branch(known)
        }
        return .name(text)
    }
}

public struct WorkspaceRequest: Sendable {
    public enum Start: Equatable, Sendable {
        /// A new branch that begins at this one.
        case from(String)
        /// Goes on with a branch that exists here or on a remote.
        case branch(String)
        /// Somebody else's pull request, as a new local branch.
        case fork(Int, remote: String)
    }
    public var name: String
    public var start: Start
    public var link: LinkedReference?
    public var copies: [String]
    public init(name: String, start: Start, link: LinkedReference? = nil, copies: [String] = []) {
        self.name = name; self.start = start; self.link = link; self.copies = copies
    }
    /// Code of a stranger gets neither local settings nor an automatic script.
    public var trusted: Bool { if case .fork = start { return false } else { return true } }
}

public struct OpenedWorkspace: Sendable {
    public var tree: WorktreeRecord
    public var copied: [String]
    public var missed: [String]
    /// The start could not be fetched, so the workspace begins at the state known here.
    public var offline: Bool
}

extension GitHubItem {
    /// "#12 Fix the import" as the name of a workspace.
    public var workspaceName: String { "\(number ?? id) \(heading)" }

    /// How to begin with an issue or a pull request of `repository`.
    public func start(in repository: GitHubRepository, remote: String, base: String) -> WorkspaceRequest.Start {
        guard section == .pulls, let head, let number else { return .from(base) }
        let owner = head.label?.split(separator: ":").first?.lowercased()
        return owner == repository.id.split(separator: "/").first.map(String.init) ? .branch(remote + "/" + head.ref) : .fork(number, remote: remote)
    }
}

extension GitWorkbench {
    /// Local branches first, then those only a remote has. The most recently used come first.
    public func startingBranches() throws -> [String] {
        func list(_ place: String) throws -> [String] {
            try text(["for-each-ref", "--sort=-committerdate", "--format=%(refname:lstrip=2)%09%(symref)", place]).split(separator: "\n")
                .compactMap { line in line.hasSuffix("\t") ? String(line.dropLast()) : nil }
        }
        let local = try list("refs/heads/"), known = Set(local)
        return try local + list("refs/remotes/").filter { !known.contains(Self.short($0)) }
    }

    public static func short(_ branch: String) -> String { branch.split(separator: "/", maxSplits: 1).last.map(String.init) ?? branch }

    public func remote(of repository: GitHubRepository) throws -> String? {
        try text(["remote"]).split(separator: "\n").map(String.init).first { name in
            !name.hasPrefix("-") && (try? text(["remote", "get-url", name])).flatMap(GitHubRepository.init(remote:))?.id == repository.id
        }
    }

    /// Files Git ignores. A folder that is ignored as a whole appears once, with a slash at its end.
    func ignoredFiles() throws -> [String] {
        try git(["ls-files", "--others", "--ignored", "--exclude-standard", "--directory", "-z"]).split(separator: 0)
            .map { String(decoding: $0, as: UTF8.self) }
    }

    static func isLocalSettings(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent.lowercased()
        return (name == ".env" || name.hasPrefix(".env.")) && !["example", "sample", "template", "dist"].contains { name.hasSuffix("." + $0) }
    }

    /// Ignored files a new checkout would miss: `.env` files, and what the project lists in `.worktreeinclude`.
    public func settingsFiles() throws -> [String] {
        let ignored = try ignoredFiles()
        let list = URL(fileURLWithPath: root).appendingPathComponent(".worktreeinclude")
        let size = (try? list.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let wanted = size > 0 && size < 262_144 ? ((try? String(contentsOf: list, encoding: .utf8)) ?? "").split(whereSeparator: \.isNewline)
            .compactMap { Self.inside($0.trimmingCharacters(in: .whitespaces)) } : []
        let named = wanted.prefix(200).filter { path in
            ignored.contains { $0 == path || $0 == path + "/" || $0.hasSuffix("/") && path.hasPrefix($0) }
                && FileManager.default.fileExists(atPath: root + "/" + path)
        }
        return Array(Set(ignored.filter(Self.isLocalSettings)).union(named)).sorted()
    }

    /// A path within the project, or nil.
    public static func inside(_ path: String) -> String? {
        var path = path
        while path.hasPrefix("./") { path.removeFirst(2) }
        while path.hasSuffix("/") { path.removeLast() }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !path.isEmpty, !path.hasPrefix("#"), !parts.contains(""), !parts.contains(".."), !parts.contains("."),
              parts[0].lowercased() != ".git" else { return nil }
        return path
    }

    /// The usual command that installs what this project needs.
    public func suggestedScript() -> String {
        for (file, command) in [("pnpm-lock.yaml", "pnpm install"), ("yarn.lock", "yarn install"), ("bun.lock", "bun install"), ("bun.lockb", "bun install"),
                                ("package-lock.json", "npm ci"), ("package.json", "npm install"), ("uv.lock", "uv sync"), ("poetry.lock", "poetry install"),
                                ("Gemfile.lock", "bundle install"), ("Podfile.lock", "pod install"), ("composer.lock", "composer install")]
        where FileManager.default.fileExists(atPath: root + "/" + file) { return command }
        return ""
    }
}

extension ToolulaDatabase {
    static let setupSchema = "CREATE TABLE IF NOT EXISTS workspace_setups (project_id TEXT PRIMARY KEY REFERENCES projects(id) ON DELETE CASCADE, json TEXT NOT NULL);"

    public func workspaceSetup(_ project: String) throws -> WorkspaceSetup {
        guard let json = try db.query("SELECT json FROM workspace_setups WHERE project_id=?", [.text(project)]).first?.string("json") else { return WorkspaceSetup() }
        return try JSONDecoder().decode(WorkspaceSetup.self, from: Data(json.utf8))
    }

    public func save(_ setup: WorkspaceSetup, project: String) throws {
        try db.run("INSERT INTO workspace_setups VALUES(?,?) ON CONFLICT(project_id) DO UPDATE SET json=excluded.json",
                   [.text(project), .text(String(decoding: try JSONEncoder().encode(setup), as: UTF8.self))])
    }

    /// A conversation outlives its folder. The CLI ties its own session to that folder, so it starts afresh.
    func moveAgentSession(_ key: String, to tree: String, note: String) throws {
        guard let json = try db.query("SELECT transcript FROM agent_sessions WHERE id=?", [.text(key)]).first?.string("transcript"),
              var fields = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? AgentJSON, let id = UUID(uuidString: key) else { throw AgentRunError.wrongSession }
        fields["worktreeId"] = tree
        fields["remoteID"] = nil
        fields["remoteName"] = nil
        fields["fork"] = nil
        let text = String(decoding: try JSONSerialization.data(withJSONObject: fields), as: UTF8.self)
        try db.run("UPDATE agent_sessions SET worktree_id=?,transcript=? WHERE id=?", [.text(tree), .text(text), .text(key)])
        guard var session = try agentSession(id: id, worktreeId: tree) else { throw AgentRunError.wrongSession }
        session.entries.append(AgentEntry(.terminal, note, succeeded: false))
        try saveAgentSession(session)
    }
}

extension WorkspaceManager {
    /// Makes a workspace from a branch, an issue, a pull request or just a name. Slow: may ask the remote.
    public func open(_ request: WorkspaceRequest, project: ProjectRecord, parent: WorktreeRecord? = nil) throws -> OpenedWorkspace {
        let git = GitWorkbench(root: project.rootPath)
        let names = try git.text(["remote"]).split(separator: "\n").map(String.init)
        var offline = false
        /// Brings one remote branch up to date.
        func refresh(_ branch: String) {
            guard let remote = names.first(where: { branch.hasPrefix($0 + "/") && !$0.hasPrefix("-") }) else { return }
            let name = String(branch.dropFirst(remote.count + 1))
            do { _ = try git.git(["fetch", "--no-tags", remote, "+refs/heads/\(name):refs/remotes/\(remote)/\(name)"], seconds: 25) } catch { offline = true }
        }
        func exists(_ ref: String) -> Bool { (try? git.git(["rev-parse", "--verify", "--quiet", "--end-of-options", ref + "^{commit}"])) != nil }

        var base: String?, checkout: Checkout?
        switch request.start {
        case .from(let branch):
            let local = exists("refs/heads/" + branch)
            if !local { refresh(branch) }
            guard exists((local ? "refs/heads/" : "refs/remotes/") + branch) || branch == "HEAD" && exists("HEAD") else { throw WorkspaceIssue.badStart }
            base = branch
        case .branch(let branch):
            var name = branch
            if !exists("refs/heads/" + branch) {
                refresh(branch)
                guard let remote = names.first(where: { branch.hasPrefix($0 + "/") }), exists("refs/remotes/" + branch) else { throw WorkspaceIssue.badStart }
                name = String(branch.dropFirst(remote.count + 1))
                checkout = exists("refs/heads/" + name) ? .local(name) : .remote(branch, as: name)
            } else { checkout = .local(branch) }
            guard try !git.text(["worktree", "list", "--porcelain"]).split(separator: "\n").contains("branch refs/heads/" + Substring(name)) else { throw WorkspaceIssue.opened }
        case .fork(let number, let remote):
            guard names.contains(remote), !remote.hasPrefix("-") else { throw WorkspaceIssue.badStart }
            _ = try git.git(["fetch", "--no-tags", remote, "+refs/pull/\(number)/head:refs/orkyn/pull/\(number)"], network: .fetchFailed)
            base = try git.text(["rev-parse", "--verify", "refs/orkyn/pull/\(number)^{commit}"])
        }
        var tree = try createWorktree(name: request.name, projectSelector: "id:" + project.id, parentSelector: parent.map { "id:" + $0.id },
                                      noParent: parent == nil, baseBranch: base, comment: request.link?.url, checkout: checkout)
        if let link = request.link {
            tree.linkedRefs = [link]
            try store.upsertWorktree(tree)
        }
        var copied: [String] = [], missed: [String] = []
        if request.trusted {
            for path in request.copies {
                do { if try Self.copy(path, from: project.rootPath, to: tree.path) { copied.append(path) } } catch { missed.append(path) }
            }
        }
        return OpenedWorkspace(tree: tree, copied: copied, missed: missed, offline: offline)
    }

    /// Never replaces a file, and never follows a link out of the new workspace.
    static func copy(_ path: String, from: String, to: String) throws -> Bool {
        guard let path = GitWorkbench.inside(path) else { throw WorkspaceIssue.badStart }
        let files = FileManager.default
        let source = URL(fileURLWithPath: from).appendingPathComponent(path), target = URL(fileURLWithPath: to).appendingPathComponent(path)
        guard files.fileExists(atPath: source.path) else { return false }
        if (try? files.attributesOfItem(atPath: target.path)) != nil { return false }
        var folder = URL(fileURLWithPath: to)
        for part in path.split(separator: "/").dropLast() {
            folder.appendPathComponent(String(part))
            if let kind = try? files.attributesOfItem(atPath: folder.path)[.type] as? FileAttributeType {
                guard kind == .typeDirectory else { throw WorkspaceIssue.badStart }
            } else { try files.createDirectory(at: folder, withIntermediateDirectories: false) }
        }
        try files.copyItem(at: source, to: target)
        return true
    }
}

// MARK: Tidying up

/// A workspace whose work is safe elsewhere.
public struct FinishedWorkspace: Identifiable, Equatable, Sendable {
    public enum Reason: Equatable, Sendable { case merged(pull: Int?), untouched }
    public var tree: WorktreeRecord
    public var reason: Reason
    let head: String
    public var id: String { tree.id }
}

/// Why a workspace is not removed.
public enum KeptWorkspace: Equatable, Sendable {
    /// The user has it open.
    case open
    case children, running, unsaved, unmerged
    /// A local settings file that differs from the one in the main folder.
    case settings(String)
    /// The main folder, a folder without Git, or one that cannot be read.
    case unknown
}

/// What may be removed without asking each time.
public struct CleanupRules: Equatable, Sendable {
    public static let mergedDays = 1, untouchedDays = 7
    public var merged: Bool, untouched: Bool
    public init(merged: Bool, untouched: Bool) { self.merged = merged; self.untouched = untouched }
}

extension WorkspaceManager {
    /// Nil when something would be lost, or when somebody still uses it.
    public func finished(_ tree: WorktreeRecord, pulls: [PullRequestStatus] = []) throws -> FinishedWorkspace? {
        if case .success(let item) = try review(tree, pulls: pulls) { return item }
        return nil
    }

    public enum Review: Equatable, Sendable { case success(FinishedWorkspace), kept(KeptWorkspace) }

    /// Whether a workspace can go, and if not, why.
    public func review(_ tree: WorktreeRecord, pulls: [PullRequestStatus] = []) throws -> Review {
        guard !tree.isMain, let project = try store.project(id: tree.projectId), project.kind == .git,
              FileManager.default.fileExists(atPath: tree.path) else { return .kept(.unknown) }
        guard try store.db.query("SELECT 1 FROM worktrees WHERE parent_worktree_id=?", [.text(tree.id)]).isEmpty else { return .kept(.children) }
        guard try !inUse(tree) else { return .kept(.running) }
        let git = GitWorkbench(root: tree.path), state = try git.snapshot()
        guard state.changes.isEmpty, state.mergeHeads == nil, state.rebase == nil else { return .kept(.unsaved) }
        guard let branch = state.branch else { return .kept(.unmerged) }
        // A local settings file that was changed here exists nowhere else.
        for file in try git.ignoredFiles() where GitWorkbench.isLocalSettings(file) {
            guard FileManager.default.contentsEqual(atPath: tree.path + "/" + file, andPath: project.rootPath + "/" + file) else { return .kept(.settings(file)) }
        }
        let head = try git.text(["rev-parse", "HEAD"])
        func done(_ reason: FinishedWorkspace.Reason) -> Review { .success(FinishedWorkspace(tree: tree, reason: reason, head: head)) }
        // Squashed commits never reach the main branch, so GitHub's word counts for exactly this commit.
        if let pull = pulls.first(where: { $0.state == .merged && $0.branch == branch && $0.head == head }) { return done(.merged(pull: pull.number)) }
        guard let base = WorkspaceManager.detectDefaultBaseRef(at: URL(fileURLWithPath: project.rootPath)), base != branch,
              (try? git.git(["merge-base", "--is-ancestor", head, base])) != nil else { return .kept(.unmerged) }
        // A fresh workspace is part of the main branch too, but nobody worked in it.
        let log = (try? git.text(["reflog", "show", "--format=%gs", "refs/heads/" + branch])) ?? ""
        return done(log.split(separator: "\n").contains { $0.hasPrefix("commit") } ? .merged(pull: nil) : .untouched)
    }

    func inUse(_ tree: WorktreeRecord) throws -> Bool {
        let id = [SQLValue.text(tree.id)]
        return try !store.db.query("SELECT 1 FROM worktrees WHERE parent_worktree_id=?", id).isEmpty
            || !store.db.query("SELECT 1 FROM bots WHERE worktree_id=?", id).isEmpty
            || !store.db.query("SELECT 1 FROM orchestration_workers w JOIN agent_sessions s ON s.id=w.session_id WHERE s.worktree_id=? AND w.closed_at IS NULL", id).isEmpty
            || !store.db.query("SELECT 1 FROM fleet_workers WHERE worktree_id=? AND status NOT IN ('merged','discarded')", id).isEmpty
            || !store.db.query("SELECT 1 FROM agent_turns t JOIN agent_sessions s ON s.id=t.session_id WHERE s.worktree_id=?", id).isEmpty
            || !store.db.query("SELECT 1 FROM agent_queue q JOIN agent_sessions s ON s.id=q.session_id WHERE s.worktree_id=?", id).isEmpty
            || store.occupiedCheckouts().contains(CheckoutIdentity(tree.path))
    }

    /// Workspaces of a project that can go without losing anything.
    public func finishedWorkspaces(_ project: String, pulls: [String: [PullRequestStatus]] = [:], keep: Set<String> = []) throws -> [FinishedWorkspace] {
        try store.listWorktrees(projectId: project).filter { !keep.contains($0.id) }.compactMap { try? finished($0, pulls: pulls[$0.id] ?? []) }
    }

    /// The others, each with its reason.
    public func keptWorkspaces(_ project: String, pulls: [String: [PullRequestStatus]] = [:], keep: Set<String> = []) throws -> [(tree: WorktreeRecord, reason: KeptWorkspace)] {
        try store.listWorktrees(projectId: project).filter { !$0.isMain }.compactMap { tree in
            if keep.contains(tree.id) { return (tree, .open) }
            switch try? review(tree, pulls: pulls[tree.id] ?? []) {
            case .success: return nil
            case .kept(let reason): return (tree, reason)
            case nil: return (tree, .unknown)
            }
        }
    }

    /// The ones that may go by themselves: allowed by a rule, and quiet for long enough.
    public func quiet(_ item: FinishedWorkspace, rules: CleanupRules = CleanupRules(merged: true, untouched: false), now: Date = Date()) throws -> Bool {
        let days: Int
        switch item.reason {
        case .merged: guard rules.merged else { return false }; days = CleanupRules.mergedDays
        case .untouched: guard rules.untouched else { return false }; days = CleanupRules.untouchedDays
        }
        let used = try store.db.query("SELECT max(updated_at) AS used FROM agent_sessions WHERE worktree_id=?", [.text(item.id)]).first?.double("used") ?? 0
        let index = try GitWorkbench(root: item.tree.path).text(["reflog", "-n", "1", "--format=%ct", "HEAD"])
        let last = max(used, Double(index) ?? now.timeIntervalSince1970, item.tree.createdAt.timeIntervalSince1970)
        return now.timeIntervalSince1970 - last > Double(days) * 86_400
    }

    /// Looks once more, then removes the folder and its branch. The commits stay in the main branch.
    public func tidy(_ item: FinishedWorkspace, pulls: [PullRequestStatus] = []) throws {
        guard try finished(item.tree, pulls: pulls) == item, let project = try store.project(id: item.tree.projectId) else { throw WorkspaceIssue.changed }
        let branch = try GitWorkbench(root: item.tree.path).snapshot().branch
        try close(item.tree)
        if let branch { _ = try? Self.runGit(["update-ref", "-d", "refs/heads/" + branch, item.head], cwd: project.rootPath) }
    }

    /// Throws what keeps a workspace from being removed.
    public func mayClose(_ tree: WorktreeRecord) throws {
        guard !tree.isMain else { throw WorkspaceError.cannotRemoveMainWorktree }
        guard try store.db.query("SELECT 1 FROM worktrees WHERE parent_worktree_id=?", [.text(tree.id)]).isEmpty else { throw WorkspaceIssue.children }
        guard try !inUse(tree) else { throw WorkspaceIssue.running }
        if try store.project(id: tree.projectId)?.kind == .git, FileManager.default.fileExists(atPath: tree.path) {
            guard try GitWorkbench(root: tree.path).snapshot().changes.isEmpty else { throw WorkspaceIssue.unsaved }
        }
    }

    /// Removes a workspace. Its conversations move to the main folder, its branch stays.
    public func close(_ tree: WorktreeRecord) throws {
        try mayClose(tree)
        guard let main = try store.listWorktrees(projectId: tree.projectId).first(where: \.isMain) else { throw WorkspaceIssue.changed }
        let note = String(localized: "原来的工作区已经移除，对话保留在这里。继续发消息会重新开始，不带之前的上下文。")
        try reserving(tree.id) { _ in
            // Git refuses if a file has changed meanwhile, and then nothing moves.
            if try store.project(id: tree.projectId)?.kind == .git, let project = try store.project(id: tree.projectId) {
                if FileManager.default.fileExists(atPath: tree.path) { _ = try Self.runGit(["worktree", "remove", tree.path], cwd: project.rootPath) }
                else { _ = try? Self.runGit(["worktree", "prune"], cwd: project.rootPath) }
            }
            try store.db.transaction {
                for row in try store.db.query("SELECT id, json_extract(transcript,'$.prepared') AS empty FROM agent_sessions WHERE worktree_id=?", [.text(tree.id)]) {
                    if !row.bool("empty"), let key = row.string("id") { try store.moveAgentSession(key, to: main.id, note: note) }
                }
                try store.deleteWorktree(id: tree.id)
            }
        }
    }
}
