import Foundation
import CryptoKit

/// One explicitly shared workspace. The server and all grants live only for this sharing session.
public final class RemoteWorkspace: @unchecked Sendable {
    public struct Device: Identifiable, Sendable {
        public let id: UUID
        public let name: String
        public fileprivate(set) var writable: Bool
        public fileprivate(set) var lastSeen = Date()
        public var online: Bool { Date().timeIntervalSince(lastSeen) < 15 }
        fileprivate var sequence = 0
        fileprivate var createdTree: String?
        fileprivate var createdSession: UUID?
    }

    private let lock = NSLock()
    private let db: ToolulaDatabase
    private let worktree: String
    private let session: UUID?
    private let terminal: TerminalSession?
    private let writable: Bool
    private let workflow: UUID?
    private let allWorkflows: Bool
    /// Workflows that were active at some time during this share. Older ones stay on the Mac.
    private var followed = Set<UUID>()
    /// Where the phone can subscribe to notices.
    private let notices: URL?
    private let allowFiles: Bool
    private let allowGit: Bool
    private let allowWorkspace: Bool
    private var grants = [Data: Device]()
    private var invitation: (code: String, expires: Date, attempts: Int, writable: Bool)?

    public init(db: ToolulaDatabase, worktree: String, session: UUID?, terminal: TerminalSession?,
                writable: Bool, allowFiles: Bool = false, allowGit: Bool = false, allowWorkspace: Bool = false,
                workflow: UUID? = nil, allWorkflows: Bool = false, notices: URL? = nil) throws {
        guard !allWorkflows || workflow == nil && session == nil && terminal == nil && !allowFiles && !allowGit && !allowWorkspace else { throw AgentRunError.wrongSession }
        if let workflow {
            guard session == nil, terminal == nil, !allowFiles, !allowGit, !allowWorkspace,
                  try WorkflowStore(db).list(activeOnly: true).contains(where: { $0.id == workflow }) else {
                throw AgentRunError.wrongSession
            }
        }
        self.workflow = workflow
        self.allWorkflows = allWorkflows
        self.notices = notices
        guard allWorkflows || workflow != nil || session != nil || terminal != nil || allowFiles || allowGit,
              terminal == nil || terminal?.worktreeId == worktree,
              try session.map({ try db.agentSession(id: $0, worktreeId: worktree) != nil }) ?? true,
              try (!allowFiles && !allowGit) || db.worktree(id: worktree) != nil
        else { throw AgentRunError.wrongSession }
        self.db = db
        self.worktree = worktree
        self.session = session
        self.terminal = terminal
        self.writable = writable
        self.allowFiles = allowFiles
        self.allowGit = allowGit
        if allowWorkspace {
            guard writable, let session, let source = try db.agentSession(id: session, worktreeId: worktree),
                  source.duty == nil, let tree = try db.worktree(id: worktree),
                  try db.project(id: tree.projectId)?.kind == .git else { throw AgentRunError.wrongSession }
        }
        self.allowWorkspace = allowWorkspace
    }

    public var devices: [Device] {
        lock.withLock { grants.values.sorted { $0.id.uuidString < $1.id.uuidString } }
    }

    public func invite(readOnly: Bool = false) -> String {
        lock.withLock {
            let code = String(Int.random(in: 1_000_000_000...9_999_999_999))
            invitation = (code, Date().addingTimeInterval(120), 5, writable && !readOnly)
            return code
        }
    }

    /// Changing access does not reset replay protection or affect any other device.
    public func setWritable(_ enabled: Bool, for id: UUID) {
        lock.withLock {
            guard let key = grants.first(where: { $0.value.id == id })?.key else { return }
            grants[key]?.writable = writable && enabled
        }
    }

    public var pendingInvitation: (code: String, writable: Bool)? {
        lock.withLock {
            guard let invitation, invitation.expires > Date() else { return nil }
            return (invitation.code, invitation.writable)
        }
    }

    public func shares(_ id: UUID) -> Bool { allWorkflows || workflow == id }

    public var currentCode: String? { pendingInvitation?.code }

    public func revoke(_ id: UUID) {
        lock.withLock { grants = grants.filter { $0.value.id != id } }
    }

    func stop() {
        lock.withLock { grants.removeAll(); invitation = nil }
    }

    struct Request: Decodable {
        let action: String
        let code, name, text, path, expectedSHA256, message, stamp: String?
        let decision: TeamWorkflow.RemoteDecision?
        let run: UUID?
        let file: Int?
        let sequence: Int?
        let review, turn: UUID?
        let allow, staged: Bool?
    }

    struct Snapshot: Encodable {
        /// Nil when no workflow is shared.
        let workflows: [RemoteWorkflowStep]?
        let notices: String?
        let sequence: Int
        let writable: Bool
        let onlineCount: Int
        let filesAllowed: Bool
        let gitAllowed: Bool
        let canCreateWorkspace: Bool
        let createdWorkspace: String?
        let workspaceStatus: String?
        let title: String?
        let busy: Bool
        let turn: UUID?
        let queued: Int
        let entries: [AgentEntry]
        let reviews: [AgentRuntime.Review]
        let terminal: String?
        let running: Bool
        let filePaths: [String]?
        let changedFile: MobileFile?
        let git: MobileGitSummary?
    }

    private func workflows() throws -> [TeamWorkflow]? {
        guard allWorkflows || workflow != nil else { return nil }
        let all = try WorkflowStore(db).list()
        if let workflow { return all.filter { $0.id == workflow } }
        followed.formUnion(all.lazy.filter { !$0.state.terminal }.map(\.id))
        return all.filter { followed.contains($0.id) }
    }

    private func digest(_ token: String) -> Data { Data(SHA256.hash(data: Data(token.utf8))) }

    func request(_ body: Data, authorization: String?) throws -> Data {
        guard body.count <= 512 * 1024 else { throw URLError(.badURL) }
        let input = try JSONDecoder().decode(Request.self, from: body)
        if input.action != "fileSave" && body.count > 64 * 1024 { throw URLError(.badURL) }
        let encoder = JSONEncoder()
        return try lock.withLock {
            if input.action == "pair" {
                guard let pending = invitation, pending.expires > Date(), grants.count < 8,
                      let name = input.name, !name.isEmpty, name.count <= 40 else {
                    throw URLError(.userAuthenticationRequired)
                }
                if input.code != pending.code {
                    invitation = pending.attempts > 1 ? (pending.code, pending.expires, pending.attempts - 1, pending.writable) : nil
                    throw URLError(.userAuthenticationRequired)
                }
                invitation = nil
                let token = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).base64EncodedString() }
                grants[digest("Bearer " + token)] = Device(id: UUID(), name: name, writable: pending.writable)
                return try encoder.encode(["token": token])
            }

            let key = digest(authorization ?? "")
            guard var device = grants[key] else { throw URLError(.userAuthenticationRequired) }
            if input.action == "leave" {
                grants.removeValue(forKey: key)
                return try encoder.encode(["disconnected": true])
            }
            device.lastSeen = Date()
            grants[key] = device
            let writable = device.writable
            let runtime = AgentRuntime(store: db)
            func conversation() throws -> AgentSession? {
                guard let session else { return nil }
                guard let found = try db.agentSession(id: session, worktreeId: worktree) else {
                    throw AgentRunError.wrongSession
                }
                return found
            }
            func reviews() throws -> [AgentRuntime.Review] {
                guard let session else { return [] }
                return try runtime.reviews().filter { $0.sessionId == session }
            }

            func worktreeRoot() throws -> String {
                guard let root = try db.worktree(id: worktree)?.path else { throw AgentRunError.wrongSession }
                return root
            }

            if input.action == "fileRead" {
                guard allowFiles, let path = input.path else { throw URLError(.noPermissionsToReadFile) }
                return try encoder.encode(readMobileFile(rootPath: worktreeRoot(), rawPath: path))
            }
            if input.action == "workflowFile" {
                guard let run = try workflows()?.first(where: { $0.id == input.run }),
                      let shown = RemoteWorkflowStep.all(run).first(where: { $0.id == input.review }), shown.stamp == input.stamp,
                      let step = run.steps.first(where: { $0.id == shown.id }),
                      let index = input.file, RemoteWorkflowStep.files(step).indices.contains(index) else { throw URLError(.noPermissionsToReadFile) }
                let file = RemoteWorkflowStep.files(step)[index]
                return try encoder.encode(RemoteWorkflowFile(file, at: WorkflowFiles(db).url(file)))
            }
            if input.action == "gitDiff" {
                guard allowGit else { throw URLError(.noPermissionsToReadFile) }
                let diff = try mobileGitDiff(rootPath: worktreeRoot(), rawPath: input.path, staged: input.staged == true)
                return try encoder.encode(["path": input.path ?? "", "diff": diff])
            }

            if input.action != "sync" {
                guard writable, let seq = input.sequence, seq > 0 else { throw URLError(.noPermissionsToReadFile) }
                // A lost response can be retried, but can never inject a second command or approval.
                if seq <= device.sequence { return try encoder.encode(["sequence": device.sequence]) }
                guard seq == device.sequence + 1 else { throw AgentRunError.wrongSession }
                switch input.action {
                case "workflow":
                    guard let step = input.review, let stamp = input.stamp, let decision = input.decision,
                          var run = try workflows()?.first(where: { $0.id == input.run }) else { throw AgentRunError.wrongSession }
                    try run.decide(decision, step: step, stamp: stamp, reason: input.text)
                    // Fails when the workflow moved on since it was read.
                    try WorkflowStore(db).save(&run)
                case "newWorkspace":
                    guard allowWorkspace, device.createdSession == nil,
                          let source = try conversation(), source.duty == nil,
                          let text = input.text?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !text.isEmpty, text.utf8.count <= 8192,
                          let tree = try db.worktree(id: worktree),
                          try db.project(id: tree.projectId)?.kind == .git else { throw AgentRunError.wrongSession }
                    // No client-provided path, revision, or project. An ambiguous retry
                    // reuses the worktree and cannot submit the same turn twice.
                    if device.createdTree == nil {
                        let head = try WorkspaceManager.runGit(["rev-parse","--verify","HEAD"], cwd: tree.path)
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        let manager = WorkspaceManager(store: db, layout: db.layout)
                        let created = try manager.createWorktree(name: "mobile-" + device.id.uuidString.prefix(10).lowercased(),
                            parentSelector: "id:" + worktree, baseBranch: head)
                        device.createdTree = created.id
                        grants[key] = device
                    }
                    guard let id = device.createdTree, let created = try db.worktree(id: id),
                          created.projectId == tree.projectId else { throw AgentRunError.wrongSession }
                    var task = AgentSession(worktreeId: id, provider: source.provider)
                    task.model = source.model
                    task.claudeAccount = source.claudeAccount
                    task.geminiProfile = source.geminiProfile
                    task.codexProfile = source.codexProfile
                    // Keep the new session outside this grant's approval and file scope.
                    device.createdSession = try runtime.submit(task, prompt: text, requireApproval: true).id
                case "decide":
                    guard let id = input.review, let allow = input.allow,
                          try conversation() != nil, try reviews().contains(where: { $0.id == id })
                    else { throw AgentRunError.wrongSession }
                    try runtime.decide(id, allow: allow)
                case "send":
                    guard let current = try conversation(), let prompt = input.text else { throw AgentRunError.wrongSession }
                    _ = try runtime.submit(current, prompt: prompt)
                case "queue", "stopTurn":
                    guard let current = try conversation(), current.busy, let turn = input.turn else {
                        throw AgentRunError.wrongSession
                    }
                    if input.action == "stopTurn" {
                        try runtime.cancel(current.id, expectedTurn: turn)
                    } else {
                        try db.db.transaction {
                            guard let text = input.text, let live = try conversation(), live.busy,
                                  try runtime.currentTurn(live.id) == turn,
                                  try runtime.queue(live.id).count < 30 else { throw AgentRunError.wrongSession }
                            try runtime.addToQueue(live.id, text: text)
                        }
                    }
                case "write":
                    guard let terminal, terminal.info.running, let line = input.text,
                          !line.isEmpty, line.utf8.count <= 4096,
                          line.rangeOfCharacter(from: .controlCharacters) == nil else { throw AgentRunError.wrongSession }
                    terminal.write(line, enter: true)
                case "interrupt":
                    guard let terminal, terminal.info.running else { throw AgentRunError.wrongSession }
                    terminal.interrupt()
                case "fileSave":
                    guard allowFiles, let path = input.path, let text = input.text,
                          let expected = input.expectedSHA256 else { throw URLError(.noPermissionsToReadFile) }
                    struct SaveReply: Encodable { let sequence: Int; let sha256: String }
                    let sha = try saveMobileFile(rootPath: worktreeRoot(), rawPath: path, content: text, expectedSHA256: expected)
                    device.sequence = seq
                    grants[key] = device
                    return try encoder.encode(SaveReply(sequence: seq, sha256: sha))
                case "gitStage":
                    guard allowGit, let path = input.path else { throw URLError(.noPermissionsToReadFile) }
                    try mobileGitStage(rootPath: worktreeRoot(), rawPath: path)
                case "gitUnstage":
                    guard allowGit, let path = input.path else { throw URLError(.noPermissionsToReadFile) }
                    try mobileGitUnstage(rootPath: worktreeRoot(), rawPath: path)
                case "gitCommit":
                    guard allowGit, let message = input.message else { throw URLError(.noPermissionsToReadFile) }
                    struct CommitReply: Encodable { let sequence: Int; let commit: String }
                    let sha = try mobileGitCommit(rootPath: worktreeRoot(), message: message)
                    device.sequence = seq
                    grants[key] = device
                    return try encoder.encode(CommitReply(sequence: seq, commit: sha))
                default: throw URLError(.badURL)
                }
                device.sequence = seq
                grants[key] = device
                return try encoder.encode(["sequence": seq])
            }
            let current = try conversation()
            let entries = (current?.entries ?? []).suffix(60).map { entry in
                var copy = entry
                copy.text = String(entry.text.suffix(6000))
                copy.detail = ""
                return copy
            }
            let turn = try writable && current?.busy == true ? current.flatMap { try runtime.currentTurn($0.id) } : nil
            let queued = try writable ? current.map { try runtime.queue($0.id).count } ?? 0 : 0
            let root = (allowFiles || allowGit) ? (try? worktreeRoot()) : nil
            // Only a client explicitly following a file receives its changed contents.
            var changedFile: MobileFile?
            if allowFiles, let root, let path = input.path, let expected = input.expectedSHA256,
               let latest = try? readMobileFile(rootPath: root, rawPath: path), latest.sha256 != expected {
                changedFile = latest
            }
            var createdName: String?
            var createdState: String?
            if let id = device.createdTree, let sid = device.createdSession {
                createdName = try db.worktree(id: id)?.name
                if let task = try db.agentSession(id: sid, worktreeId: id) {
                    let awaiting = try runtime.reviews().contains { $0.sessionId == sid }
                    createdState = awaiting ? "review" : task.busy ? "running" : "ended"
                }
            }
            let steps = try workflows().map { runs in
                let steps = runs.flatMap(RemoteWorkflowStep.all)
                return steps.filter { $0.decision != nil } + steps.filter { $0.decision == nil }
            }
            return try encoder.encode(Snapshot(workflows: steps.map { Array($0.prefix(40)) }, notices: notices?.absoluteString, sequence: device.sequence, writable: writable,
                                               onlineCount: grants.values.filter(\.online).count,
                                               filesAllowed: allowFiles, gitAllowed: allowGit,
                                               canCreateWorkspace: allowWorkspace && writable && device.createdSession == nil,
                                               createdWorkspace: createdName, workspaceStatus: createdState,
                                               title: current?.title,
                                               busy: current?.busy ?? false, turn: turn, queued: queued, entries: entries, reviews: reviews(),
                                               terminal: terminal.map { String(($0.screenText ?? $0.fullText()).suffix(16000)) },
                                               running: terminal?.info.running ?? false,
                                               filePaths: (allowFiles ? root.map { mobileFilePaths(rootPath: $0) } : nil),
                                               changedFile: changedFile,
                                               git: (allowGit ? root.flatMap { mobileGitStatus(rootPath: $0) } : nil)))
        }
    }
}

public struct SSHWorkspace: Sendable, Codable, Equatable {
    public let destination: String
    public let port: Int?
    public let directory: String

    public init(destination: String, port: Int?, directory: String) throws {
        guard destination.wholeMatch(of: #/([a-zA-Z0-9_][a-zA-Z0-9_.-]*@)?[a-zA-Z0-9][a-zA-Z0-9_.-]*/#) != nil,
              (1...65535).contains(port ?? 22),
              directory.isEmpty || (directory.hasPrefix("/") && directory.rangeOfCharacter(from: .controlCharacters) == nil)
        else { throw URLError(.badURL) }
        self.destination = destination
        self.port = port
        self.directory = directory
    }

    /// Names from the person's SSH configuration. Patterns are not places.
    public static func savedHosts(_ file: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh/config")) -> [String] {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return [] }
        var seen = Set<String>()
        return text.split(whereSeparator: \.isNewline).flatMap { line -> [String] in
            let words = line.split(whereSeparator: { $0.isWhitespace || $0 == "=" }).map(String.init)
            return words.first?.lowercased() == "host" ? Array(words.dropFirst()) : []
        }.filter { (try? SSHWorkspace(destination: $0, port: nil, directory: "")) != nil && seen.insert($0).inserted }
    }

    public struct Forward: Sendable {
        public let local, remote: Int
        public init(local: Int, remote: Int) throws {
            guard (1024...65535).contains(local), (1...65535).contains(remote) else { throw URLError(.badURL) }
            self.local = local
            self.remote = remote
        }
    }

    public var arguments: [String] { arguments(forward: nil) }

    public func arguments(forward: Forward?) -> [String] {
        var result = ["-t", "-o", "ServerAliveInterval=30", "-o", "ForwardAgent=no"]
        if let port { result += ["-p", String(port)] }
        if let forward {
            result += ["-o", "ExitOnForwardFailure=yes", "-L", "127.0.0.1:\(forward.local):127.0.0.1:\(forward.remote)"]
        }
        result += ["--", destination]
        if !directory.isEmpty {
            let quoted = directory.replacingOccurrences(of: "'", with: "'\\''")
            result.append("cd '\(quoted)' && exec \"$SHELL\" -l")
        }
        return result
    }
}
