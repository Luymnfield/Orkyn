import Foundation
import Darwin

/// Separate the HEAD → index column from the index → worktree column.
public struct GitChange: Equatable, Sendable, Identifiable {
    public var id: Data { Data(path.utf8) }
    public let path: String
    public let original: String?
    public let index: String
    public let working: String
    public let conflict: Bool
    fileprivate let indexIdentity: String
    public var staged: Bool { !conflict && index != "." }
    public var unstaged: Bool { !conflict && working != "." }
    public var untracked: Bool { working == "?" }
    var paths: [String] { [path] + (original.map { [$0] } ?? []) }
    var summary: ChangedFile {
        ChangedFile(status: untracked ? "??" : [index, working].filter { $0 != "." }.joined(), path: path)
    }
}

public struct GitSnapshot: Equatable, Sendable {
    public let root: String
    public private(set) var head: String?
    public fileprivate(set) var branch: String?
    public private(set) var upstream: String?
    public private(set) var divergence: String?
    public private(set) var changes: [GitChange] = []
    var mergeHeads: Data?
    /// The branch and the step of an unfinished rebase.
    var rebase: Data?
    public var merging: Bool { mergeHeads != nil }
    public var rebasing: Bool { rebase != nil }
    /// A merge or a rebase waits for the user.
    public var paused: Bool { merging || rebasing }
    public var staged: [GitChange] { changes.filter(\.staged) }
    public var unstaged: [GitChange] { changes.filter(\.unstaged) }
    public var conflicts: [GitChange] { changes.filter(\.conflict) }
    public var files: [ChangedFile] { changes.map(\.summary) }

    init(root: String, data: Data) throws {
        self.root = root
        var entries = data.split(separator: 0).makeIterator()
        func decode(_ data: Data) throws -> String {
            guard let text = String(data: data, encoding: .utf8) else { throw GitIssue.unsupported }
            return text
        }
        while let raw = entries.next() {
            let item = try decode(raw)
            if item.hasPrefix("# ") {
                let header = item.split(separator: " ", maxSplits: 2)
                guard header.count == 3 else { continue }
                let value = String(header[2])
                switch header[1] {
                case "branch.oid": head = value == "(initial)" ? nil : value
                case "branch.head": branch = value == "(detached)" ? nil : value
                case "branch.upstream": upstream = value
                case "branch.ab": divergence = value
                default: break
                }
                continue
            }
            if item.hasPrefix("? ") {
                changes.append(GitChange(path: String(item.dropFirst(2)), original: nil, index: ".", working: "?",
                                         conflict: false, indexIdentity: ""))
                continue
            }
            let count: Int
            switch item.first {
            case "1": count = 8
            case "2": count = 9
            case "u": count = 10
            default: throw GitIssue.unsupported
            }
            // Split bytes so spaces, tabs, line breaks and combining marks in paths survive.
            let parts = raw.split(separator: 32, maxSplits: count, omittingEmptySubsequences: false)
            guard parts.count == count + 1, parts[1].count == 2 else { throw GitIssue.unsupported }
            let xy = try decode(parts[1])
            var original: String?
            if count == 9 {
                guard let name = entries.next() else { throw GitIssue.unsupported }
                original = try decode(name)
            }
            changes.append(GitChange(path: try decode(parts[count]), original: original,
                                     index: String(xy.prefix(1)), working: String(xy.suffix(1)),
                                     conflict: count == 10, indexIdentity: try decode(raw.prefix(upTo: parts[count].startIndex))))
        }
    }
}

public enum GitIssue: LocalizedError, Sendable {
    case unsupported, stale, busy, dirty, invalidBranch, unresolved, invalidMessage, tooLarge, remote, timeout, pushFailed
    case fetchFailed, conflicts, paused, uncommitted, published, noSource, protected, shelfBlocked, shelfConflicts
    public var errorDescription: String? {
        switch self {
        case .unsupported: return String(localized: "无法读取此 Git 工作区。")
        case .stale: return String(localized: "分支或变更已更新，请刷新后重试。")
        case .busy: return String(localized: "工作区正在执行任务，请稍后重试。")
        case .dirty: return String(localized: "切换前请先提交当前改动。")
        case .invalidBranch: return String(localized: "分支名称无效或已存在。")
        case .unresolved: return String(localized: "请先处理冲突标记并保存文件。")
        case .invalidMessage: return String(localized: "请选择暂存文件并填写提交说明。")
        case .tooLarge: return String(localized: "变更过大，无法完整显示。")
        case .remote: return String(localized: "推送目标不可用或已变更，请刷新。")
        case .timeout: return String(localized: "Git 操作超时，请核对仓库状态。")
        case .pushFailed: return String(localized: "推送未完成，请检查远端更新、网络和 Git 授权。")
        case .fetchFailed: return String(localized: "拉取未完成，请检查网络和 Git 授权。")
        case .conflicts: return String(localized: "两边的改动有冲突。请处理冲突后继续，或放弃这次操作。")
        case .paused: return String(localized: "请先完成或放弃正在进行的合并或变基。")
        case .uncommitted: return String(localized: "请先提交或放弃当前改动，再合并或变基。")
        case .published: return String(localized: "上一次提交已经推送，不能再修改。")
        case .noSource: return String(localized: "没有可以拉取的远端分支。")
        case .shelfBlocked: return String(localized: "放在一边的改动里有新文件，而这里已经有同名文件。请先移走它们。")
        case .shelfConflicts: return String(localized: "放回来的改动和现在的代码有冲突。处理好冲突后，再删掉放在一边的那一份。")
        case .protected: return String(localized: "不能强制推送主分支。")
        }
    }
}

public struct GitRemote: Equatable, Sendable {
    public let name: String
    fileprivate let destination: Data
    public var display: String {
        guard let raw = String(data: destination, encoding: .utf8) else { return name }
        let value = raw.trimmingCharacters(in: .newlines)
        if let host = URLComponents(string: value)?.host { return name + " · " + host }
        if value.hasPrefix("/") { return name + " · " + (value as NSString).lastPathComponent }
        return name
    }
}

public enum GitAction: Sendable {
    case switchTo(String), create(String), stage(String), unstage(String), resolve(String), commit(String)
    case push(GitRemote, force: Bool = false)
    case stageAll, unstageAll, discard(String), amend(String), commitAll(String)
    case update(GitSource, rebase: Bool), proceed, abort
    /// Put all changes aside, bring them back, or delete them.
    case shelve(String), unshelve(GitShelf), dropShelf(GitShelf)
}

public struct GitWorkbench: Sendable {
    public let root: String
    var recycle: @Sendable (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
    public init(root: String) { self.root = root }

    /// Keep diagnostics off the output pipe. Hooks and remote transports can write both at once.
    /// `literal` is off only for commands that name no files but use patterns inside Git, such as stash.
    func git(_ args: [String], literal: Bool = true, limit: Int = 8 * 1024 * 1024, seconds: Int = 45, network: GitIssue? = nil) throws -> Data {
        guard FileManager.default.fileExists(atPath: (root as NSString).appendingPathComponent(".git")),
              !args.contains(where: { $0.utf8.contains(0) }) else { throw GitIssue.unsupported }
        let process = Process(), pipe = Pipe()
        guard let errors = tmpfile() else { throw POSIXError(.EIO) }
        defer { fclose(errors) }
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = (literal ? ["--literal-pathspecs"] : []) + ["--no-pager"] + args
        process.currentDirectoryURL = URL(fileURLWithPath: root, isDirectory: true)
        var env = ProcessInfo.processInfo.environment
        for key in ["GIT_DIR","GIT_WORK_TREE","GIT_COMMON_DIR","GIT_INDEX_FILE","GIT_PREFIX","GIT_OBJECT_DIRECTORY",
                    "GIT_GLOB_PATHSPECS","GIT_NOGLOB_PATHSPECS","GIT_ICASE_PATHSPECS"] { env[key] = nil }
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["GIT_OPTIONAL_LOCKS"] = "0"
        // Nobody can answer an editor here.
        env["GIT_EDITOR"] = "true"
        env["GIT_SEQUENCE_EDITOR"] = "true"
        process.environment = env
        process.standardOutput = pipe
        process.standardInput = FileHandle.nullDevice
        let diagnostics = FileHandle(fileDescriptor: fileno(errors), closeOnDealloc: false)
        process.standardError = diagnostics
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        try process.run()
        let deadline = DispatchTime.now() + .seconds(network == nil ? seconds : 120)
        DispatchQueue.global().asyncAfter(deadline: deadline) { [weak process] in
            guard let process else { return }
            guard process.isRunning else { return }
            process.terminate()
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
        }
        var result = Data()
        let reader = pipe.fileHandleForReading
        // A hook can leave a grandchild holding the pipe after Git exits.
        var descriptor = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
        var buffer = [UInt8](repeating: 0, count: 65536)
        while DispatchTime.now() < deadline {
            let ready = poll(&descriptor, 1, 200)
            if ready == 0 {
                if !process.isRunning { break }
                continue
            }
            if ready < 0 && errno == EINTR { continue }
            guard ready > 0 else { throw GitIssue.unsupported }
            let count = read(reader.fileDescriptor, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { throw GitIssue.unsupported }
            if count == 0 { break }
            if result.count + count > limit {
                try? reader.close()
                if process.isRunning { process.terminate() }
                throw GitIssue.tooLarge
            }
            result.append(buffer, count: count)
        }
        guard done.wait(timeout: deadline) == .success else {
            if process.isRunning { process.terminate() }
            throw GitIssue.timeout
        }
        if DispatchTime.now() >= deadline { throw GitIssue.timeout }
        guard process.terminationStatus == 0 else {
            if let network { throw network }
            try diagnostics.seek(toOffset: 0)
            let data = try diagnostics.read(upToCount: 2048) ?? Data()
            throw WorkspaceError.gitFailed(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines))
        }
        return result
    }

    func text(_ args: [String]) throws -> String {
        guard let value = String(data: try git(args), encoding: .utf8) else { throw GitIssue.unsupported }
        return value.trimmingCharacters(in: .newlines)
    }

    public func snapshot() throws -> GitSnapshot {
        var state = try GitSnapshot(root: root, data: git(["status", "--porcelain=v2", "--branch", "-z", "--untracked-files=all", "--renames"]))
        // Keeping our side in every conflict can leave an empty index diff but a pending merge or rebase.
        let base = URL(fileURLWithPath: root, isDirectory: true)
        var directory: ObjCBool = false
        _ = FileManager.default.fileExists(atPath: base.appendingPathComponent(".git").path, isDirectory: &directory)
        let folder = URL(fileURLWithPath: directory.boolValue ? ".git" : try text(["rev-parse", "--git-dir"]), relativeTo: base)
        func content(_ name: String) -> Data? { try? Data(contentsOf: folder.appendingPathComponent(name)) }
        state.mergeHeads = content("MERGE_HEAD")
        // "rebase-apply" without this name belongs to "git am".
        for (kind, step) in [("rebase-merge", "msgnum"), ("rebase-apply", "next")] {
            guard let name = content(kind + "/head-name") else { continue }
            state.rebase = name + (content(kind + "/" + step) ?? Data())
            let ref = String(decoding: name, as: UTF8.self).trimmingCharacters(in: .newlines)
            if ref.hasPrefix("refs/heads/") { state.branch = String(ref.dropFirst(11)) }
        }
        return state
    }

    public func branches() throws -> [String] {
        try text(["for-each-ref", "--format=%(refname:lstrip=2)", "refs/heads/"]).split(separator: "\n").map(String.init)
    }

    public func remotes() throws -> [GitRemote] {
        try text(["remote"]).split(separator: "\n").compactMap { item in
            let name = String(item)
            guard !name.hasPrefix("-"), name != ".", !name.contains(":") else { return nil }
            let destination = try git(["remote", "get-url", "--push", "--all", name])
            guard destination.split(separator: 10).count == 1 else { return nil }
            return GitRemote(name: name, destination: destination)
        }
    }

    func execute(_ action: GitAction, expected: GitSnapshot) throws {
        guard root == expected.root, try snapshot() == expected else { throw GitIssue.stale }
        func file(_ path: String) throws -> GitChange {
            guard let result = expected.changes.first(where: { $0.path.utf8.elementsEqual(path.utf8) }) else { throw GitIssue.stale }
            return result
        }
        switch action {
        case .stage, .unstage, .stageAll, .unstageAll, .resolve, .discard, .proceed, .abort, .dropShelf: break
        case .commit: if expected.rebasing { throw GitIssue.paused }
        default: if expected.paused { throw GitIssue.paused }
        }
        switch action {
        case .switchTo(let branch), .create(let branch):
            guard expected.conflicts.isEmpty else { throw GitIssue.unresolved }
            if case .switchTo = action, !expected.changes.isEmpty { throw GitIssue.dirty }
            guard !branch.hasPrefix("-"), !branch.isEmpty, branch != "HEAD", !branch.contains("@{"),
                  (try? text(["check-ref-format", "--branch", branch])) == branch else { throw GitIssue.invalidBranch }
            let exists = try branches().contains(branch)
            if case .create = action {
                guard !exists else { throw GitIssue.invalidBranch }
                _ = try git(["switch", "--no-overwrite-ignore", "-c", branch])
            } else {
                guard exists else { throw GitIssue.invalidBranch }
                _ = try git(["switch", "--no-overwrite-ignore", "--no-guess", "--", branch])
            }
        case .stage(let path):
            guard try file(path).unstaged else { throw GitIssue.stale }
            _ = try git(["add", "--", path])
        case .unstage(let path):
            let change = try file(path)
            guard change.staged else { throw GitIssue.stale }
            if expected.head == nil { _ = try git(["rm", "--cached", "--", path]) }
            else { _ = try git(["restore", "--staged", "--"] + change.paths) }
        case .resolve(let path):
            guard try file(path).conflict else { throw GitIssue.stale }
            let url = URL(fileURLWithPath: root).appendingPathComponent(path)
            var info = stat()
            if lstat(url.path, &info) == 0 {
                let content = try WorktreeFiles.read(root: URL(fileURLWithPath: root), path: path)
                guard !GitPatch.containsConflictMarkers(content) else { throw GitIssue.unresolved }
            } else if errno != ENOENT { throw GitIssue.unsupported }
            _ = try git(["add", "--", path])
        case .commit(let message):
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            guard expected.conflicts.isEmpty else { throw GitIssue.unresolved }
            // Git has already written a message for a merge.
            if expected.merging, trimmed.isEmpty {
                _ = try git(["commit", "--no-edit", "--cleanup=strip"], seconds: 300)
                return
            }
            guard expected.merging || !expected.staged.isEmpty, !trimmed.isEmpty, trimmed.utf8.count <= 8192 else { throw GitIssue.invalidMessage }
            _ = try git(["commit", "-m", trimmed], seconds: 300)
        case .shelve(let message): try shelve(message, expected)
        case .unshelve(let shelf): try unshelve(shelf, expected)
        case .dropShelf(let shelf): try drop(shelf)
        case .stageAll, .unstageAll, .discard, .amend, .commitAll, .update, .proceed, .abort:
            try change(action, expected)
        case .push(let remote, let force):
            guard let branch = expected.branch, let head = expected.head, expected.conflicts.isEmpty,
                  try remotes().contains(remote) else { throw GitIssue.remote }
            if force, try mainBranches(remote.name).contains(branch) { throw GitIssue.protected }
            // The lease holds only while the remote branch is what this branch was built on, so nobody's commit is lost.
            let mode = force ? ["--force-with-lease=refs/heads/" + branch, "--force-if-includes"] : ["--no-force"]
            _ = try git(["push"] + mode + ["--no-follow-tags", "--recurse-submodules=no", "--",
                         remote.name, head + ":refs/heads/" + branch], network: .pushFailed)
            if expected.upstream == nil {
                _ = try? git(["branch", "--set-upstream-to=refs/remotes/\(remote.name)/\(branch)", "--", branch])
            }
        }
    }
}

extension WorkspaceManager {
    public func gitSnapshot(_ tree: WorktreeRecord) throws -> GitSnapshot {
        let state = try GitWorkbench(root: tree.path).snapshot()
        if tree.branch != state.branch {
            try store.db.run("UPDATE worktrees SET branch=? WHERE id=? AND path=? AND branch IS ?",
                             [state.branch.map(SQLValue.text) ?? .null, .text(tree.id), .text(tree.path),
                              tree.branch.map(SQLValue.text) ?? .null])
        }
        return state
    }

    /// Keep the database free while Git runs hooks, signing or a network push.
    /// Returns whether the branch now points to another commit.
    @discardableResult
    public func applyGit(_ action: GitAction, treeID: String, expected: GitSnapshot) throws -> Bool {
        try reserving(treeID, check: { tree in
            guard tree.path == expected.root, try store.project(id: tree.projectId)?.kind == .git else { throw GitIssue.unsupported }
            switch action {
            case .switchTo, .create, .amend, .update(_, rebase: true):
                if try !store.db.query("SELECT 1 FROM fleet_workers WHERE worktree_id=? AND status NOT IN ('merged','discarded') LIMIT 1",
                                       [.text(treeID)]).isEmpty { throw GitIssue.busy }
            default: break
            }
        }) { tree in
            try GitWorkbench(root: tree.path).execute(action, expected: expected)
            switch action {
            case .switchTo, .create: _ = try gitSnapshot(tree)
            default: break
            }
            // The work is done. Not being able to look again is no failure of it.
            return (try? GitWorkbench(root: tree.path).snapshot())?.head != expected.head
        }
    }

    /// Changes files only while no agent works in the same folder, and keeps agents from starting meanwhile.
    func reserving<T>(_ treeID: String, check: (WorktreeRecord) throws -> Void = { _ in }, _ work: (WorktreeRecord) throws -> T) throws -> T {
        let token = UUID().uuidString
        let tree = try store.db.transaction {
            guard let tree = try store.worktree(id: treeID) else { throw GitIssue.unsupported }
            try check(tree)
            guard try !store.occupiedCheckouts().contains(CheckoutIdentity(tree.path)) else { throw GitIssue.busy }
            let pending = try store.db.query("""
                SELECT 1 FROM agent_sessions s WHERE s.worktree_id=? AND (
                    EXISTS(SELECT 1 FROM agent_turns WHERE session_id=s.id)
                    OR EXISTS(SELECT 1 FROM agent_reviews WHERE session_id=s.id)
                    OR json_extract(s.transcript,'$.terminalOwner') IS NOT NULL)
                """, [.text(treeID)])
            if !pending.isEmpty {
                for item in try store.agentHistory(worktreeId: treeID) {
                    if try store.agentSession(id: item.id, worktreeId: treeID)?.busy == true { throw GitIssue.busy }
                }
            }
            try store.db.run("INSERT INTO git_operations VALUES(?,?,?)",
                             [.text(token), .text(tree.path), .int(Int64(getpid()))])
            return tree
        }
        defer { _ = try? store.db.run("DELETE FROM git_operations WHERE token=?", [.text(token)]) }
        return try work(tree)
    }
}
