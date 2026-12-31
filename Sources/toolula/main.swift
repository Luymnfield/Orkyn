import Foundation
import ToolulaCore

private struct CLIEnvelope<T: Encodable>: Encodable {
    let ok: Bool
    let result: T
}

private struct CLIErrorEnvelope: Encodable {
    let ok: Bool
    let error: String
}

private struct ParsedArgs {
    var positionals: [String] = []
    var options: [String: String] = [:]
    var flags: Set<String> = []

    var isJSON: Bool { flags.contains("json") }

    static func parse(_ args: [String]) -> ParsedArgs {
        var out = ParsedArgs()
        var i = 0
        while i < args.count {
            let arg = args[i]
            if arg == "--" {
                out.positionals.append(contentsOf: args[(i + 1)...])
                break
            }
            if arg.hasPrefix("--") {
                let raw = String(arg.dropFirst(2))
                if let eq = raw.firstIndex(of: "=") {
                    let key = String(raw[..<eq])
                    let val = String(raw[raw.index(after: eq)...])
                    out.options[key] = val
                } else if isBoolFlag(raw) {
                    out.flags.insert(raw)
                } else if i + 1 < args.count, !args[i + 1].hasPrefix("--") {
                    out.options[raw] = args[i + 1]
                    i += 1
                } else {
                    out.flags.insert(raw)
                }
            } else if arg == "-h" {
                out.flags.insert("help")
            } else {
                out.positionals.append(arg)
            }
            i += 1
        }
        return out
    }

    private static func isBoolFlag(_ name: String) -> Bool {
        ["json", "help", "save", "clear", "include-hidden", "no-parent", "unread", "read", "force", "staged", "rm", "unresolved", "auto-approve", "disabled", "refresh", "execute-schedules", "require-approval", "rotate", "post", "dismiss", "checked", "all"].contains(name)
    }

    func requireOption(_ name: String) throws -> String {
        guard let value = options[name], !value.isEmpty else {
            throw CLIError("Missing required option --\(name)")
        }
        return value
    }
}

private struct CLIError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

private enum ToolulaCLI {
    static func main() {
        let rawArgs = Array(CommandLine.arguments.dropFirst())
        let parsed = ParsedArgs.parse(rawArgs)

        if rawArgs.isEmpty || (parsed.flags.contains("help") && parsed.positionals.isEmpty) {
            printHelp()
            return
        }

        do {
            try dispatch(parsed)
        } catch {
            if parsed.isJSON {
                printJSON(CLIErrorEnvelope(ok: false, error: error.localizedDescription))
            } else {
                FileHandle.standardError.write(Data("error: \(error.localizedDescription)\n".utf8))
            }
            Foundation.exit(1)
        }
    }

    private static func dispatch(_ args: ParsedArgs) throws {
        guard let cmd = args.positionals.first else {
            printHelp()
            return
        }
        if args.flags.contains("help") {
            printHelp()
            return
        }

        if cmd == "agent-tools" {
            guard let session = UUID(uuidString: try args.requireOption("session")) else { throw CLIError("Invalid session UUID.") }
            AgentTools.relay(session: session, socket: args.options["socket"] ?? AgentTools.socket().path)
            return
        }
        let layout = CorePathLayout.default
        if cmd == "account" {
            let profiles = BotProfiles(layout: layout)
            let parts = args.positionals
            switch parts.dropFirst().first ?? "list" {
            case "list":
                let names = ["default"] + profiles.names()
                let active = try profiles.active()
                if args.isJSON {
                    struct Profile: Encodable { let profile: String; let active: Bool }
                    printJSON(CLIEnvelope(ok: true, result: names.map { Profile(profile: $0, active: $0 == active) }))
                }
                else { for name in names { print(name == active ? "* \(name)" : "  \(name)") } }
            case "login", "use", "logout":
                guard parts.count == 3 else { throw CLIError("Usage: toolula account login|use|logout NAME") }
                if parts[1] == "login" { try profiles.signIn(parts[2]) }
                else if parts[1] == "logout" { try profiles.signOut(parts[2]) }
                else { try profiles.select(parts[2]) }
                print("Codex Bots: \(try profiles.active())")
            case "claude-status":
                var data = Data()
                while data.count <= 262144, let block = try FileHandle.standardInput.read(upToCount: 8192), !block.isEmpty {
                    data.append(block)
                }
                let readings = try ClaudeStatus.record(data, at: layout.cache.appendingPathComponent("claude-status.json"))
                print(readings.map { "\($0.label) \(Int($0.usedPercent))%" }.joined(separator: " · "))
            default: throw CLIError("Unknown account command")
            }
            return
        }
        let db = try ToolulaDatabase(layout: layout)
        let manager = WorkspaceManager(store: db, layout: layout)

        switch cmd {
        case "status":
            let report = try db.statusReport(layout: layout)
            if args.isJSON {
                printJSON(CLIEnvelope(ok: true, result: report))
            } else {
                print("Root:          \(report.rootPath)")
                print("Database:      \(report.databasePath)")
                print("Projects:      \(report.projectCount)")
                print("Worktrees:     \(report.worktreeCount)")
                print("Conversations: \(report.conversationCount)")
                print("Messages:      \(report.messageCount)")
                print("Memories:      \(report.memoryCount)")
            }

        case "sync":
            let report = try db.importLegacyFiles(layout: layout)
            if args.isJSON {
                printJSON(CLIEnvelope(ok: true, result: report))
            } else {
                print("Synced legacy ~/Toolula data -> \(report.conversationCount) conversations, \(report.memoryCount) memories.")
            }

        case "agent-context":
            let schema = AgentContextSchema.current
            if args.isJSON {
                printJSON(CLIEnvelope(ok: true, result: schema))
            } else {
                print("Toolula CLI \(schema.version) — commands: \(schema.commands.map(\.name).joined(separator: ", "))")
            }

        case "project":
            try handleProject(args, manager: manager)

        case "worktree":
            try handleWorktree(args, manager: manager)

        case "search":
            guard args.positionals.count >= 2 else {
                throw CLIError("Usage: toolula search <query> [--worktree <selector>] [--limit <n>] [--json]")
            }
            let query = args.positionals[1]
            let limit = args.options["limit"].flatMap(Int.init) ?? 25
            let worktreeId: String?
            if let wt = args.options["worktree"] {
                worktreeId = try manager.resolveWorktree(wt).id
            } else {
                worktreeId = nil
            }
            let hits = try db.searchMessages(query: query, worktreeId: worktreeId, limit: limit)
            if args.isJSON {
                printJSON(CLIEnvelope(ok: true, result: hits))
            } else if hits.isEmpty {
                print("No matches.")
            } else {
                for hit in hits {
                    let title = hit.conversationTitle.isEmpty ? "(untitled)" : hit.conversationTitle
                    print("[\(hit.conversationId.uuidString.prefix(8))] \(title) (\(hit.role)): \(hit.snippet)")
                }
            }

        case "memory":
            try handleMemory(args, db: db)

        case "bots":
            try handleBots(args, db: db, manager: manager)

        case "ports":
            let wt = try args.options["worktree"].map { try manager.resolveWorktree($0) }
            let ports = TerminalManager.shared.detectListeningPorts(worktreeId: wt?.id, worktreePath: wt?.path)
            if args.isJSON {
                printJSON(CLIEnvelope(ok: true, result: ports))
            } else if ports.isEmpty {
                print("No listening ports found.")
            } else {
                for p in ports {
                    print(":\(p.port)  \(p.processName) (pid \(p.pid))  \(p.address)")
                }
            }

        case "fleet":
            try handleFleet(args, db: db, manager: manager)

        case "plugin":
            try handlePlugin(args, layout: layout, db: db)

        case "runtime":
            try handleRuntime(args, layout: layout, db: db)

        case "autonomy":
            try handleAutonomy(args, db: db)

        case "serve":
            try handleServe(args, layout: layout, db: db)

        case "daemon":
            try handleDaemon(args, layout: layout)

        case "webhook":
            try handleWebhook(args, layout: layout)

        case "github":
            try handleGitHub(args, db: db)

        case "chat":
            try handleChat(args, db: db)

        default:
            throw CLIError("Unknown command '\(cmd)'. Run 'toolula --help' for usage.")
        }
    }

    private static func handleGitHub(_ args: ParsedArgs, db: ToolulaDatabase) throws {
        func emit<T: Encodable>(_ value: T, _ text: @autoclosure () -> String) {
            if args.isJSON { printJSON(CLIEnvelope(ok: true, result: value)) } else { print(text()) }
        }
        func line(_ t: GitHubThread) -> String {
            "\(t.runID) · \(t.reference) · @\(t.author) · \(t.reply.rawValue)" + (t.url.map { " · " + $0 } ?? "") + (t.error.map { "\n" + $0 } ?? "")
        }
        switch args.positionals.dropFirst().first ?? "triggers" {
        case "triggers":
            let all = try db.githubTriggers()
            emit(all, all.map { "\($0.repo) · \($0.command) · " + $0.allowed.map { "@" + $0 }.joined(separator: ", ") +
                ($0.autoReply ? " · auto reply" : "") }.joined(separator: "\n"))
        case "trigger":
            let repo = try args.requireOption("repo")
            let existing = try db.githubTrigger(repo: repo)
            let allowed = args.options["allow"].map { $0.split(separator: ",").map(String.init) } ?? existing?.allowed ?? []
            guard !allowed.isEmpty else { throw CLIError("Name at least one GitHub login with --allow alice,bob.") }
            let auto: Bool
            switch args.options["auto-reply"] {
            case nil: auto = existing?.autoReply ?? false
            case "on": auto = true
            case "off": auto = false
            default: throw CLIError("Use --auto-reply on|off.")
            }
            let secret = try db.saveGitHubTrigger(repo: repo, allowed: allowed, command: args.options["command"] ?? existing?.command ?? "/orkyn",
                                                  autoReply: auto, rotate: args.flags.contains("rotate"))
            struct Saved: Encodable { let trigger: GitHubTrigger?; let secret: String? }
            let saved = try db.githubTrigger(repo: repo)
            emit(Saved(trigger: saved, secret: secret), "Saved \(saved?.repo ?? repo)" +
                 (secret.map { "\nWebhook secret (shown once here, also via `toolula github secret`):\n\($0)" } ?? ""))
        case "trigger-remove":
            try db.removeGitHubTrigger(repo: args.requireOption("repo"))
            emit(true, "Removed")
        case "secret":
            let secret = try db.githubSecret(repo: args.requireOption("repo"))
            emit(secret, secret)
        case "replies":
            let rows = try db.githubThreads(replies: args.flags.contains("all") ? nil : [.draft, .failed, .uncertain])
            emit(rows, rows.map(line).joined(separator: "\n"))
        case "reply":
            let run = try args.requireOption("run")
            if args.flags.contains("dismiss") {
                try db.dismissGitHubReply(run: run)
            } else if args.flags.contains("post") {
                let posted = try db.postGitHubReply(run: run, checked: args.flags.contains("checked"))
                guard posted.reply == .posted else { throw CLIError(posted.error ?? posted.reply.rawValue) }
            } else {
                guard let thread = try db.githubThread(run: run) else { throw CLIError("No GitHub thread for \(run).") }
                emit(thread, line(thread) + "\n\n" + (thread.body ?? ""))
                return
            }
            guard let thread = try db.githubThread(run: run) else { return }
            emit(thread, line(thread))
        default:
            throw CLIError("Use github triggers|trigger|trigger-remove|secret|replies|reply.")
        }
    }

    private static func handleChat(_ args: ParsedArgs, db: ToolulaDatabase) throws {
        func emit<T: Encodable>(_ value: T, _ text: @autoclosure () -> String) {
            if args.isJSON { printJSON(CLIEnvelope(ok: true, result: value)) } else { print(text()) }
        }
        func platform() throws -> ChatPlatform {
            let name = try args.requireOption("platform").lowercased()
            guard let value = ChatPlatform(rawValue: name) else { throw CLIError("Use --platform slack|discord|linear|feishu.") }
            return value
        }
        func line(_ t: ChatThread) -> String {
            "\(t.runID) · \(t.platform.title) \(t.channel) · \(t.authorName.isEmpty ? t.author : t.authorName) · \(t.reply.rawValue)"
                + (t.error.map { "\n" + $0 } ?? "")
        }
        let credentials = ChatCredentials()
        switch args.positionals.dropFirst().first ?? "status" {
        case "status":
            struct Status: Encodable { let platform: String; let connected: Bool; let channels: Int }
            let rows = try ChatPlatform.allCases.map { p in
                Status(platform: p.rawValue, connected: credentials.connected(p), channels: try db.chatTriggers(platform: p).count)
            }
            emit(rows, rows.map { "\($0.platform) · \($0.connected ? "token saved" : "not connected") · \($0.channels) channel(s)" }
                .joined(separator: "\n"))
        case "connect":
            // Tokens come from stdin so they never appear in the process list or shell history.
            let p = try platform()
            let words = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
                .split(whereSeparator: \.isWhitespace).map(String.init)
            if p == .slack {
                try credentials.connect(.slack, botToken: words.first { $0.hasPrefix("xoxb-") } ?? "",
                                        appToken: words.first { $0.hasPrefix("xapp-") })
            } else if p == .feishu {
                try credentials.connect(p, botToken: words.first { !$0.hasPrefix("cli_") } ?? "", appToken: words.first { $0.hasPrefix("cli_") })
            } else {
                try credentials.connect(p, botToken: words.first ?? "")
            }
            emit(true, "Saved \(p.title) token. A running Orkyn gateway connects within 20 seconds.")
        case "disconnect":
            let p = try platform()
            try credentials.disconnect(p)
            emit(true, "Removed \(p.title) token")
        case "triggers":
            let all = try db.chatTriggers(platform: args.options["platform"].flatMap { ChatPlatform(rawValue: $0.lowercased()) })
            emit(all, all.map { "\($0.platform.title) · \($0.channel)\($0.label.isEmpty ? "" : " #" + $0.label) · \($0.command) · "
                + $0.allowed.joined(separator: ", ") + ($0.autoReply ? " · auto reply" : "") }.joined(separator: "\n"))
        case "trigger":
            let p = try platform()
            let channel = try args.requireOption("channel")
            let existing = try db.chatTrigger(platform: p, channel: channel)
            let allowed = args.options["allow"].map { $0.split(separator: ",").map(String.init) } ?? existing?.allowed ?? []
            guard !allowed.isEmpty else {
                throw CLIError(p == .linear ? "Name at least one member email with --allow a@example.com."
                                            : "Name at least one member ID with --allow U0123,U0456.")
            }
            let auto: Bool
            switch args.options["auto-reply"] {
            case nil: auto = existing?.autoReply ?? false
            case "on": auto = true
            case "off": auto = false
            default: throw CLIError("Use --auto-reply on|off.")
            }
            try db.saveChatTrigger(platform: p, channel: channel, label: args.options["label"] ?? existing?.label ?? "",
                                   allowed: allowed, command: args.options["command"] ?? existing?.command ?? "!orkyn", autoReply: auto)
            let saved = try db.chatTrigger(platform: p, channel: channel)
            emit(saved, "Saved \(p.title) \(channel)")
        case "trigger-remove":
            try db.removeChatTrigger(platform: platform(), channel: args.requireOption("channel"))
            emit(true, "Removed")
        case "replies":
            let rows = try db.chatThreads(replies: args.flags.contains("all") ? nil : [.draft, .failed, .uncertain])
            emit(rows, rows.map(line).joined(separator: "\n"))
        case "reply":
            let run = try args.requireOption("run")
            if args.flags.contains("dismiss") {
                try db.dismissChatReply(run: run)
            } else if args.flags.contains("post") {
                let posted = try db.postChatReply(run: run, checked: args.flags.contains("checked"), poster: ChatHTTPPoster.automatic() ?? ChatHTTPPoster())
                guard posted.reply == .posted else { throw CLIError(posted.error ?? posted.reply.rawValue) }
            } else {
                guard let thread = try db.chatThread(run: run) else { throw CLIError("No chat thread for \(run).") }
                emit(thread, line(thread) + "\n\n" + (thread.body ?? ""))
                return
            }
            guard let thread = try db.chatThread(run: run) else { return }
            emit(thread, line(thread))
        case "simulate":
            // Feeds one message through the same checks as the live gateway. Test homes only.
            guard !(ProcessInfo.processInfo.environment["TOOLULA_TEST_HOME"] ?? "").isEmpty else {
                throw CLIError("chat simulate is available only with TOOLULA_TEST_HOME.")
            }
            let p = try platform()
            let channel = try args.requireOption("channel")
            let id = args.options["id"] ?? String(Int(Date().timeIntervalSince1970 * 1000))
            // Linear threads carry the issue: --issue <uuid> --issue-title "ENG-1 · Title".
            let message = ChatInbound(platform: p, workspace: args.options["workspace"] ?? "", channel: channel,
                                      id: p == .slack ? channel + "/" + id : id,
                                      thread: p == .linear ? (args.options["issue"] ?? "issue") + "/" + id : id,
                                      author: try args.requireOption("user"), authorName: args.options["name"] ?? "",
                                      text: try args.requireOption("text"), context: args.options["issue-title"] ?? "")
            let outcome = try db.ingestChat(message)
            struct Outcome: Encodable { let result: String; let note: String; let runIds: [String] }
            let result: Outcome
            switch outcome {
            case .unconfigured: result = Outcome(result: "unconfigured", note: "", runIds: [])
            case .ignored(let note): result = Outcome(result: "ignored", note: note, runIds: [])
            case .rejected(let note): result = Outcome(result: "rejected", note: note, runIds: [])
            case .queued(let runs): result = Outcome(result: "queued", note: "Awaiting approval", runIds: runs.map(\.id))
            }
            emit(result, "\(result.result) \(result.note) \(result.runIds.joined(separator: " "))")
        default:
            throw CLIError("Use chat status|connect|disconnect|triggers|trigger|trigger-remove|replies|reply.")
        }
    }

    private static func handleProject(_ args: ParsedArgs, manager: WorkspaceManager) throws {
        let sub = args.positionals.dropFirst().first ?? "list"
        switch sub {
        case "memory":
            let tree = try manager.resolveWorktree(args.options["worktree"] ?? "current")
            let db = manager.store
            if args.positionals.dropFirst(2).first == "candidates" {
                let candidates = try db.memoryCandidates(projectId: tree.projectId)
                if args.isJSON { printJSON(CLIEnvelope(ok: true, result: candidates)) }
                else if candidates.isEmpty { print("No memory candidates.") }
                else { for item in candidates { print("[\(item.category.rawValue)] \(item.text)  (\(item.source))") } }
                return
            }
            let memory: ProjectMemory
            if args.flags.contains("save") || args.flags.contains("clear") {
                guard args.flags.contains("save") != args.flags.contains("clear"),
                      let revision = Int(try args.requireOption("revision")) else {
                    throw CLIError("Use --save or --clear with --revision N.")
                }
                var body = ""
                if args.flags.contains("save") {
                    let bytes = FileHandle.standardInput.readDataToEndOfFile()
                    guard let text = String(data: bytes, encoding: .utf8),
                          !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        throw CLIError("Expected UTF-8 text on stdin. Use --clear to erase memory.")
                    }
                    body = text
                }
                memory = try db.saveProjectMemory(body, projectId: tree.projectId, revision: revision)
            } else {
                memory = try db.projectMemory(projectId: tree.projectId)
            }
            if args.isJSON { printJSON(CLIEnvelope(ok: true, result: memory)) }
            else { print("Project \(memory.projectId) · revision \(memory.revision)\n\(memory.text)") }

        case "list":
            let list = try manager.listProjects(includeHidden: args.flags.contains("include-hidden"))
            if args.isJSON {
                printJSON(CLIEnvelope(ok: true, result: list))
            } else if list.isEmpty {
                print("No registered projects.")
            } else {
                for p in list {
                    print("\(p.id)  [\(p.kind.rawValue)]  \(p.name)  \(p.rootPath)")
                }
            }

        case "add":
            let path = try args.requireOption("path")
            let kind: ProjectKind?
            if let rawKind = args.options["kind"] {
                guard let parsedKind = ProjectKind(rawValue: rawKind) else {
                    throw CLIError("Invalid --kind '\(rawKind)'. Expected: git | folder")
                }
                kind = parsedKind
            } else {
                kind = nil
            }
            let proj = try manager.addProject(path: path, kind: kind, name: args.options["name"])
            if args.isJSON {
                printJSON(CLIEnvelope(ok: true, result: proj))
            } else {
                print("Added project \(proj.id) (\(proj.kind.rawValue)): \(proj.rootPath)")
            }

        case "show":
            let selector = try args.requireOption("project")
            let proj = try manager.resolveProject(selector)
            if args.isJSON {
                printJSON(CLIEnvelope(ok: true, result: proj))
            } else {
                print("ID:      \(proj.id)")
                print("Name:    \(proj.name)")
                print("Kind:    \(proj.kind.rawValue)")
                print("Root:    \(proj.rootPath)")
                if let ref = proj.defaultBaseRef { print("BaseRef: \(ref)") }
            }

        default:
            throw CLIError("Unknown project subcommand '\(sub)'")
        }
    }

    private static func handleWorktree(_ args: ParsedArgs, manager: WorkspaceManager) throws {
        let sub = args.positionals.dropFirst().first ?? "list"
        switch sub {
        case "list":
            let list = try manager.listWorktrees(projectSelector: args.options["project"])
            if args.isJSON {
                printJSON(CLIEnvelope(ok: true, result: list))
            } else if list.isEmpty {
                print("No worktrees.")
            } else {
                for w in list {
                    let badge = w.isMain ? "main" : w.status.rawValue
                    let branch = w.branch.map { " (\($0))" } ?? ""
                    print("\(w.id)  [\(badge)]  \(w.displayName ?? w.name)\(branch)")
                }
            }

        case "current":
            guard let cur = try manager.currentWorktree() else {
                throw CLIError("Current directory is not inside a registered worktree.")
            }
            if args.isJSON {
                printJSON(CLIEnvelope(ok: true, result: cur))
            } else {
                print("\(cur.id)  [\(cur.status.rawValue)]  \(cur.path)")
            }

        case "show":
            let selector = try args.requireOption("worktree")
            let wt = try manager.resolveWorktree(selector)
            if args.isJSON {
                printJSON(CLIEnvelope(ok: true, result: wt))
            } else {
                print("ID:      \(wt.id)")
                print("Name:    \(wt.displayName ?? wt.name)")
                print("Path:    \(wt.path)")
                print("Status:  \(wt.status.rawValue)")
                if let b = wt.branch { print("Branch:  \(b)") }
                if let p = wt.parentWorktreeId { print("Parent:  \(p)") }
                if let c = wt.comment { print("Comment: \(c)") }
            }

        case "create":
            let name = try args.requireOption("name")
            let wt = try manager.createWorktree(
                name: name,
                projectSelector: args.options["project"],
                parentSelector: args.options["parent-worktree"],
                noParent: args.flags.contains("no-parent"),
                baseBranch: args.options["base-branch"],
                comment: args.options["comment"],
                customPath: args.options["path"]
            )
            if args.isJSON {
                printJSON(CLIEnvelope(ok: true, result: wt))
            } else {
                print("Created worktree \(wt.id) at \(wt.path)")
            }

        case "set":
            let selector = try args.requireOption("worktree")
            let status: WorkspaceStatus?
            if let rawStatus = args.options["status"] ?? args.options["workspace-status"] {
                guard let s = WorkspaceStatus(rawValue: rawStatus) else {
                    throw CLIError("Invalid status '\(rawStatus)'. Expected: idle | working | in-review | blocked | done")
                }
                status = s
            } else {
                status = nil
            }
            let unread: Bool? = args.flags.contains("unread") ? true : (args.flags.contains("read") ? false : nil)
            let wt = try manager.setWorktree(
                selector: selector,
                displayName: args.options["display-name"],
                status: status,
                comment: args.options["comment"],
                unread: unread,
                parentSelector: args.options["parent-worktree"],
                clearParent: args.flags.contains("no-parent")
            )
            if args.isJSON {
                printJSON(CLIEnvelope(ok: true, result: wt))
            } else {
                print("Updated \(wt.id) [\(wt.status.rawValue)]")
            }

        case "rm":
            let selector = try args.requireOption("worktree")
            try manager.removeWorktree(selector: selector, force: args.flags.contains("force"))
            if args.isJSON {
                printJSON(CLIEnvelope(ok: true, result: ["removed": selector]))
            } else {
                print("Removed \(selector)")
            }

        case "changes":
            let selector = args.options["worktree"] ?? "active"
            let files = try manager.changedFiles(selector: selector)
            if args.isJSON {
                printJSON(CLIEnvelope(ok: true, result: files))
            } else if files.isEmpty {
                print("Working tree clean.")
            } else {
                for f in files { print("\(f.status)  \(f.path)") }
            }

        case "diff":
            let selector = args.options["worktree"] ?? "active"
            let filePath = args.options["path"]
            let diff = try manager.diffText(selector: selector, filePath: filePath, staged: args.flags.contains("staged"))
            if args.isJSON {
                struct DiffResult: Encodable { let diff: String }
                printJSON(CLIEnvelope(ok: true, result: DiffResult(diff: diff)))
            } else {
                print(diff.isEmpty ? "(no diff)" : diff)
            }

        case "merge":
            let source = args.options["worktree"] ?? "active"
            let outcome = try manager.mergeWorktree(
                sourceSelector: source,
                targetSelector: args.options["into"],
                commitMessage: args.options["message"],
                removeSourceAfterMerge: args.flags.contains("rm")
            )
            if args.isJSON {
                printJSON(CLIEnvelope(ok: true, result: outcome))
            } else {
                print("Merged \(outcome.sourceBranch) -> \(outcome.targetBranch)")
            }

        default:
            throw CLIError("Unknown worktree subcommand '\(sub)'")
        }
    }

    private static func handleFleet(_ args: ParsedArgs, db: ToolulaDatabase, manager: WorkspaceManager) throws {
        let sub = args.positionals.dropFirst().first ?? "list"
        if sub == "send" {
            guard let recipient = Int(try args.requireOption("to")) else { throw CLIError("Expected a task number.") }
            let note = try manager.messageTask(recipient, body: args.requireOption("body"))
            if args.isJSON { printJSON(CLIEnvelope(ok: true, result: note)) }
            else { print("Sent to task #\(recipient)") }
            return
        }
        if sub == "context" {
            let context = try manager.taskContext()
            if args.isJSON { printJSON(CLIEnvelope(ok: true, result: context)) }
            else { printJSON(context) }
            return
        }
        if sub == "checkpoint" {
            guard let revision = Int(try args.requireOption("revision")), !args.flags.contains("blocker") else {
                throw CLIError("Expected a revision number and a value for any supplied --blocker.")
            }
            let entry = try manager.checkpointTask(revision: revision, done: args.requireOption("done"),
                verification: args.requireOption("verification"), next: args.requireOption("next"), blocker: args.options["blocker"])
            if args.isJSON { printJSON(CLIEnvelope(ok: true, result: entry)) }
            else { print("Saved checkpoint #\(entry.revision)") }
            return
        }
        if sub == "inbox" {
            let notes = try manager.taskInbox()
            if args.isJSON { printJSON(CLIEnvelope(ok: true, result: notes)) }
            else { for note in notes { print("\(note.fromName) · \(note.body)") } }
            return
        }
        try db.syncFleetSessions()
        switch sub {
        case "timeline":
            let snapshot = try db.taskTimeline(runId: args.options["run"])
            if args.isJSON { printJSON(CLIEnvelope(ok: true, result: snapshot.events)) }
            else if snapshot.events.isEmpty { print("No timeline events.") }
            else { for event in snapshot.events { print("[\(event.kind.rawValue)] \(event.title) — \(event.detail)") } }
        case "backup":
            let id = try args.requireOption("run")
            guard var plan = try db.fleetPlan(runId: id) else { throw CLIError("Missing supervisor plan.") }
            if args.flags.contains("provider") { throw CLIError("Missing value for --provider") }
            if args.flags.contains("chain") { throw CLIError("Missing value for --chain") }
            if let value = args.options["chain"] {
                let chain: [NativeAgent]
                if value == "off" {
                    chain = []
                } else {
                    let parsed = value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                    guard !parsed.isEmpty else { throw CLIError("Provide comma-separated assistant names or off.") }
                    chain = try parsed.map { raw in
                        guard let provider = NativeAgent(rawValue: raw), provider != plan.provider else {
                            throw CLIError("Invalid backup assistant '\(raw)'. Choose different native assistants or off.")
                        }
                        return provider
                    }
                }
                try db.setFleetBackupChain(chain, for: plan)
                plan.setBackupChain(chain)
            } else if let value = args.options["provider"] {
                let provider = NativeAgent(rawValue: value)
                guard value == "off" || (provider != nil && provider != plan.provider) else {
                    throw CLIError("Choose a different native assistant or off.")
                }
                try db.setFleetBackup(provider, for: plan)
                plan.setBackupChain(provider.map { [$0] } ?? [])
            }
            let chain = plan.backupChain.map(\.rawValue)
            let value = plan.backup?.rawValue ?? "off"
            struct BackupInfo: Encodable { let provider: String; let chain: [String] }
            if args.isJSON { printJSON(CLIEnvelope(ok: true, result: BackupInfo(provider: value, chain: chain))) }
            else { print(chain.isEmpty ? "off" : chain.joined(separator: ",")) }
        case "budget":
            let id = try args.requireOption("run")
            guard var plan = try db.fleetPlan(runId: id) else { throw CLIError("Missing supervisor plan.") }
            var budget = plan.budget ?? FleetBudget()
            func limit<T: LosslessStringConvertible>(_ key: String, _ previous: T?) throws -> T? {
                if args.flags.contains(key) { throw CLIError("Missing value for --" + key) }
                guard let text = args.options[key] else { return previous }
                if text == "off" { return nil }
                guard let value = T(text) else { throw CLIError("Invalid --" + key) }
                return value
            }
            budget.tokens = try limit("tokens", budget.tokens)
            budget.usd = try limit("usd", budget.usd)
            budget.usdPerMillion = try limit("rate", budget.usdPerMillion)
            if ["tokens","usd","rate"].contains(where: { args.options[$0] != nil }) {
                try db.setBudget(budget, for: plan)
                plan.budget = budget
                if try !db.fleetMeter(plan).paused {
                    try AgentRuntime(store: db).resumeQueue()
                    try manager.resumeFleet(runId: id)
                }
            }
            let meter = try db.fleetMeter(plan)
            if args.isJSON { printJSON(CLIEnvelope(ok: true, result: meter)) }
            else {
                print(meter.paused ? "[paused]" : "[open]", meter.total.tokens, "tokens", meter.total.usd,
                      "USD (includes estimates)", meter.total.unpricedTokens, "unpriced tokens")
                print("Limits", budget.tokens.map { String($0) } ?? "off", "tokens",
                      budget.usd.map { String($0) } ?? "off", "USD")
            }
        case "check":
            let id = try args.requireOption("worker")
            try db.recheck(id)
            try manager.runFleetChecks()
            guard let check = try db.checkHistory(workerId: id).first else { throw CLIError("Missing check.") }
            if args.isJSON { printJSON(CLIEnvelope(ok: true, result: check)) }
            else { print("\(check.state.rawValue)  \(check.detail)\n\(check.log)") }
        case "report":
            let report = try db.acceptanceReport(runId: args.requireOption("run"))
            if !args.isJSON, args.options["format"] == "markdown" {
                print(report.progressSummary)
                print()
                print(report.markdownTable)
                return
            }
            if args.isJSON { printJSON(CLIEnvelope(ok: true, result: report)) }
            else {
                print(report.plan.proposal.title, report.completed ? "[completed]" : "[open]")
                print(report.meter.total.tokens, "tokens", report.meter.total.usd, "USD (includes estimates)",
                      report.meter.total.unpricedTokens, "unpriced tokens")
                for item in report.tasks {
                    print("#\(item.task.id) \(item.task.role) · \(item.worker?.status.rawValue ?? "pending") · \(item.mergedCommit ?? "-")")
                    print(item.task.acceptance)
                    for entry in item.checkpoints {
                        print("  #\(entry.revision) \(entry.done) · \(entry.verification)")
                        if let blocker = entry.blocker { print("  Blocked by \(blocker)") }
                        print("  Next · \(entry.next)")
                    }
                    for check in item.checks {
                        print("  \(check.state.rawValue)  \(check.test?.command ?? "Git")  \(check.detail) \(check.review)")
                        if !check.log.isEmpty { print(check.log) }
                    }
                }
            }
        case "plan":
            let plan: FleetPlan?
            if let run = args.options["run"] {
                plan = try db.fleetPlan(runId: run)
            } else {
                let tree = try manager.resolveWorktree(args.requireOption("worktree"))
                plan = try db.fleetPlan(parentId: tree.id)
            }
            guard let plan else { throw CLIError("Plan not found.") }
            if args.isJSON { printJSON(CLIEnvelope(ok: true, result: plan)) }
            else {
                print(plan.proposal.title)
                for (i, wave) in plan.proposal.waves.enumerated() {
                    print("Stage \(i + 1)")
                    for task in wave {
                        print("  #\(task.id) \(task.role) · \(task.task) · \(task.acceptance)")
                    }
                }
            }

        case "runners":
            let discovered = CLIAgentDiscovery.discoverInstalled()
            if args.isJSON {
                printJSON(CLIEnvelope(ok: true, result: discovered))
            } else {
                for b in discovered {
                    print("\(b.kind.rawValue)\t\(b.installed ? (b.path ?? "installed") : "not installed")")
                }
            }

        case "list":
            let runs = try db.listFleetRuns()
            if args.isJSON {
                printJSON(CLIEnvelope(ok: true, result: runs))
            } else if runs.isEmpty {
                print("No fleet runs.")
            } else {
                for r in runs {
                    print("\(r.id)  [\(r.status.rawValue)]  [\(r.strategy.rawValue)]  \(r.title)")
                }
            }

        case "workers":
            let workers = try db.listFleetWorkers(runId: args.options["run"])
            if args.isJSON {
                printJSON(CLIEnvelope(ok: true, result: workers))
            } else if workers.isEmpty {
                print("No workers.")
            } else {
                for w in workers {
                    print("\(w.id)  [\(w.status.rawValue)]  \(w.role) (\(w.runner.rawValue))  +\(w.additions)/-\(w.deletions)")
                }
            }

        case "mailbox":
            let items = try db.listMailboxMessages(runId: args.options["run"], unresolvedOnly: args.flags.contains("unresolved"))
            if args.isJSON {
                printJSON(CLIEnvelope(ok: true, result: items))
            } else if items.isEmpty {
                print("Mailbox empty.")
            } else {
                for m in items {
                    let state = m.resolved ? "resolved" : "OPEN"
                    print("\(m.id)  [\(state)]  [\(m.kind.rawValue)]  \(m.fromName): \(m.title)")
                }
            }

        case "post":
            let runId = try args.requireOption("run")
            let fromName = args.options["from"] ?? "worker"
            let kind = MailboxKind(rawValue: args.options["kind"] ?? "needs-you") ?? .needsYou
            let title = try args.requireOption("title")
            let body = args.options["body"] ?? ""
            let msg = MailboxMessage(runId: runId, workerId: args.options["worker"], worktreeId: args.options["worktree"], fromName: fromName, kind: kind, title: title, body: body)
            try db.addMailboxMessage(msg)
            if args.isJSON {
                printJSON(CLIEnvelope(ok: true, result: msg))
            } else {
                print("Posted mailbox message \(msg.id)")
            }

        case "resolve":
            let id = try args.requireOption("id")
            let resolution = args.options["note"] ?? "approved"
            try db.resolveMailboxMessage(id: id, resolution: resolution)
            if args.isJSON {
                printJSON(CLIEnvelope(ok: true, result: ["resolved": id]))
            } else {
                print("Resolved mailbox item \(id)")
            }

        case "adopt":
            let workerId = try args.requireOption("worker")
            let workers = try db.listFleetWorkers()
            guard let w = workers.first(where: { $0.id == workerId }) else {
                throw CLIError("Worker not found: \(workerId)")
            }
            let outcome = try manager.adoptFleetWorker(w, target: args.options["into"], message: args.options["message"],
                                                        remove: args.flags.contains("rm"))
            if w.nativeSessionID != nil {
                try db.startFleetChecks()
                try manager.resumeFleet(runId: w.runId)
                if let error = try db.fleetAdvanceErrors()[w.runId] {
                    FileHandle.standardError.write(Data("Merge completed. Automatic dispatch paused. \(error)\n".utf8))
                }
            }
            if args.isJSON {
                printJSON(CLIEnvelope(ok: true, result: outcome))
            } else {
                print("Adopted \(w.role) (\(outcome.sourceBranch) -> \(outcome.targetBranch))")
            }

        default:
            throw CLIError("Unknown fleet subcommand '\(sub)'")
        }
    }

    private static func handleBots(_ args: ParsedArgs, db: ToolulaDatabase, manager: WorkspaceManager) throws {
        let sub = args.positionals.dropFirst().first ?? "list"
        switch sub {
        case "list":
            let projectId = try args.options["project"].map { try manager.resolveProject($0).id }
            let list = try db.listBots(projectId: projectId)
            if args.isJSON {
                printJSON(CLIEnvelope(ok: true, result: list))
            } else if list.isEmpty {
                print("No bots registered.")
            } else {
                for b in list {
                    let state = b.enabled ? "on" : "paused"
                    print("\(b.id)  [\(state)]  \(b.name) (\(b.runner.displayName))  schedule=\(b.scheduleKind.rawValue)  mode=\(b.workspaceMode.rawValue)")
                }
            }

        case "create":
            let name = try args.requireOption("name")
            let role = args.options["role"] ?? "Autonomous Agent"
            let preamble = try args.requireOption("prompt")
            let projectId = try args.options["project"].map { try manager.resolveProject($0).id }
            let runner = args.options["runner"].flatMap(AgentRunnerKind.init(rawValue:)) ?? .pelorusLocal
            let schedule = args.options["schedule"].flatMap(BotScheduleKind.init(rawValue:)) ?? .manual
            let wsMode = args.options["workspace-mode"].flatMap(BotWorkspaceMode.init(rawValue:)) ?? .isolatedChildWorktree
            let bot = BotRecord(
                name: name,
                role: role,
                preamble: preamble,
                projectId: projectId,
                runner: runner,
                modelId: args.options["model"] ?? "",
                scheduleKind: schedule,
                intervalMinutes: args.options["interval"].flatMap(Int.init) ?? 60,
                cronExpression: args.options["cron"] ?? "0 9 * * 1-5",
                workspaceMode: wsMode,
                heartbeatSeconds: args.options["heartbeat"].flatMap(Int.init) ?? 300,
                autoApprove: args.flags.contains("auto-approve"),
                enabled: !args.flags.contains("disabled")
            )
            _ = try BotMemory(bot: bot, layout: manager.layout).context()
            try db.upsertBot(bot)
            if args.isJSON {
                printJSON(CLIEnvelope(ok: true, result: bot))
            } else {
                print("Created bot \(bot.id) [\(bot.name)]")
            }

        case "team":
            let source = try args.requireOption("bot")
            guard try db.getBot(selector: source)?.id == source else { throw CLIError("Use the exact supervisor Bot ID.") }
            if let target = args.options["allow"] ?? args.options["remove"] {
                guard args.options["allow"] == nil || args.options["remove"] == nil else { throw CLIError("Choose --allow or --remove.") }
                try db.setTeammate(source: source, target: target, allowed: args.options["allow"] != nil)
            }
            let ids = try db.teamIDs(source: source).sorted()
            if args.isJSON { printJSON(CLIEnvelope(ok: true, result: ids)) }
            else { print(ids.joined(separator: "\n")) }

        case "report":
            let report = try db.delegationReport(parent: args.requireOption("run"))
            if args.isJSON { printJSON(CLIEnvelope(ok: true, result: report)) }
            else {
                print("\(report.parent.id) · \(report.completed)/\(report.total) completed" + (report.readyForReview ? " · ready for review" : ""))
                for item in report.assignments {
                    let state = item.superseded ? "retried" : item.awaitingApproval ? "awaiting approval" : item.waitingCredit ? "waiting for credit" : item.run.status.rawValue
                    print("\(item.id) · \(item.source) → \(item.target) · \(state)\n\(item.task)")
                    if item.run.summary != item.task { print(item.run.summary) }
                }
            }

        case "memory":
            let selector = try args.requireOption("bot")
            guard let bot = try db.getBot(selector: selector) else { throw CLIError("Bot not found: \(selector)") }
            let memory = BotMemory(bot: bot, layout: manager.layout)
            guard args.options["write"] == nil else { throw CLIError("--write reads from standard input.") }
            if let raw = args.options["file"] {
                guard let file = BotMemory.Document(rawValue: raw) else { throw CLIError("Use SOUL.md or MEMORY.md.") }
                let old = try memory.read(file)
                if args.flags.contains("write") {
                    var bytes = Data()
                    while let chunk = try FileHandle.standardInput.read(upToCount: BotMemory.limit + 1 - bytes.count), !chunk.isEmpty {
                        bytes.append(chunk)
                        guard bytes.count <= BotMemory.limit else { throw BotMemory.Failure.invalid }
                    }
                    guard let text = String(data: bytes, encoding: .utf8) else { throw BotMemory.Failure.invalid }
                    try memory.save(file, text: text, replacing: old)
                    if args.isJSON { printJSON(CLIEnvelope(ok: true, result: ["saved": raw])) }
                    else { print("Saved \(raw)") }
                } else if args.isJSON {
                    printJSON(CLIEnvelope(ok: true, result: ["file": raw, "text": old.text]))
                } else { print(old.text, terminator: "") }
            } else {
                guard !args.flags.contains("write"), !args.flags.contains("file") else {
                    throw CLIError("Specify --file SOUL.md or --file MEMORY.md.")
                }
                _ = try memory.context()
                if args.isJSON { printJSON(CLIEnvelope(ok: true, result: ["directory": memory.directory.path])) }
                else { print(memory.directory.path) }
            }

        case "show":
            let selector = try args.requireOption("bot")
            guard let bot = try db.getBot(selector: selector) else {
                throw CLIError("Bot not found: \(selector)")
            }
            if args.isJSON {
                printJSON(CLIEnvelope(ok: true, result: bot))
            } else {
                print("ID:        \(bot.id)")
                print("Name:      \(bot.name) (\(bot.role))")
                print("Runner:    \(bot.runner.displayName)")
                print("Schedule:  \(bot.scheduleKind.rawValue) (\(bot.cronExpression))")
                print("Workspace: \(bot.workspaceMode.rawValue)")
                print("Enabled:   \(bot.enabled)")
            }

        case "enable", "pause":
            let selector = try args.requireOption("bot")
            guard var bot = try db.getBot(selector: selector) else {
                throw CLIError("Bot not found: \(selector)")
            }
            bot.enabled = (sub == "enable")
            bot.updatedAt = Date()
            try db.upsertBot(bot)
            if args.isJSON {
                printJSON(CLIEnvelope(ok: true, result: bot))
            } else {
                print("Bot \(bot.name) enabled=\(bot.enabled)")
            }

        case "runs":
            let botId = try args.options["bot"].map { sel -> String in
                guard let b = try db.getBot(selector: sel) else { throw CLIError("Bot not found: \(sel)") }
                return b.id
            }
            let list = try db.listBotRuns(botId: botId, limit: args.options["limit"].flatMap(Int.init) ?? 30)
            if args.isJSON {
                printJSON(CLIEnvelope(ok: true, result: list))
            } else if list.isEmpty {
                print("No bot runs.")
            } else {
                for r in list {
                    print("\(r.id)  [\(r.status.rawValue)]  trigger=\(r.triggerReason)  files=\(r.changedFileCount)  +\(r.additions)/-\(r.deletions)")
                }
            }

        case "connector-add":
            let selector = try args.requireOption("bot")
            guard var bot = try db.getBot(selector: selector) else {
                throw CLIError("Bot not found: \(selector)")
            }
            let kindRaw = try args.requireOption("kind")
            guard let kind = BotConnectorKind(rawValue: kindRaw) else {
                throw CLIError("Invalid connector kind '\(kindRaw)'. Expected: webhook | github | slack | linear | discord")
            }
            let target = try args.requireOption("target")
            bot.connectors.append(BotConnectorBinding(kind: kind, target: target))
            bot.updatedAt = Date()
            try db.upsertBot(bot)
            if args.isJSON {
                printJSON(CLIEnvelope(ok: true, result: bot))
            } else {
                print("Added \(kind.rawValue) connector (\(target)) to \(bot.name)")
            }

        case "rm":
            let selector = try args.requireOption("bot")
            guard let bot = try db.getBot(selector: selector) else {
                throw CLIError("Bot not found: \(selector)")
            }
            try db.deleteBot(id: bot.id)
            if args.isJSON {
                printJSON(CLIEnvelope(ok: true, result: ["removed": bot.id]))
            } else {
                print("Removed bot \(bot.name)")
            }

        default:
            throw CLIError("Unknown bots subcommand '\(sub)'")
        }
    }

    private static func handleMemory(_ args: ParsedArgs, db: ToolulaDatabase) throws {
        let sub = args.positionals.dropFirst().first ?? "list"
        switch sub {
        case "list":
            let limit = args.options["limit"].flatMap(Int.init) ?? 200
            let list = try db.listMemories(limit: limit)
            if args.isJSON {
                printJSON(CLIEnvelope(ok: true, result: list))
            } else if list.isEmpty {
                print("No memories.")
            } else {
                for m in list { print("[\(m.shortId)] \(m.text)") }
            }

        case "add":
            let text = try args.requireOption("text")
            let item = try db.addMemory(text)
            if args.isJSON {
                printJSON(CLIEnvelope(ok: true, result: item))
            } else {
                print("Added [\(item.shortId)] \(item.text)")
            }

        case "rm":
            let id = try args.requireOption("id")
            let removed = try db.removeMemory(identifier: id)
            if args.isJSON {
                struct RemoveMemoryResult: Encodable { let removed: Bool; let id: String }
                printJSON(CLIEnvelope(ok: true, result: RemoveMemoryResult(removed: removed, id: id)))
            } else {
                print(removed ? "Removed \(id)" : "Memory not found: \(id)")
            }

        default:
            throw CLIError("Unknown memory subcommand '\(sub)'")
        }
    }

    private static func handlePlugin(_ args: ParsedArgs, layout: CorePathLayout, db: ToolulaDatabase) throws {
        let pm = OrkynPluginManager(layout: layout)
        let sub = args.positionals.dropFirst().first ?? "list"
        switch sub {
        case "list":
            let plugins = pm.list()
            if args.isJSON {
                printJSON(CLIEnvelope(ok: true, result: plugins))
            } else if plugins.isEmpty {
                print("No plugins installed.")
            } else {
                for p in plugins {
                    let state = p.enabled ? "enabled" : "disabled"
                    print("\(p.id)@\(p.manifest.version)  [\(state)]  \(p.manifest.name)  (\(p.installPath))")
                }
            }

        case "install":
            guard let source = args.positionals.dropFirst(2).first ?? args.options["source"] else {
                throw CLIError("Usage: toolula plugin install <owner/repo|url|path> [--json]")
            }
            let installed = try pm.install(source: source)
            if args.isJSON {
                printJSON(CLIEnvelope(ok: true, result: installed))
            } else {
                print("Installed \(installed.manifest.name) (\(installed.id)@\(installed.manifest.version)) -> \(installed.installPath)")
            }

        case "inspect":
            guard let id = args.positionals.dropFirst(2).first ?? args.options["id"] else {
                throw CLIError("Usage: toolula plugin inspect <plugin-id> [--json]")
            }
            guard let plugin = pm.plugin(id: id) else {
                throw CLIError("Plugin not found: \(id)")
            }
            if args.isJSON {
                printJSON(CLIEnvelope(ok: true, result: plugin))
            } else {
                print("ID:          \(plugin.id)")
                print("Name:        \(plugin.manifest.name)")
                print("Version:     \(plugin.manifest.version)")
                print("Execution:   \(plugin.manifest.execution ?? "none")")
                print("Entrypoint:  \(plugin.manifest.main ?? "-")")
                print("Path:        \(plugin.installPath)")
            }

        case "enable", "disable":
            guard let id = args.positionals.dropFirst(2).first ?? args.options["id"] else {
                throw CLIError("Usage: toolula plugin \(sub) <plugin-id>")
            }
            try pm.setEnabled(id: id, enabled: sub == "enable")
            if args.isJSON {
                printJSON(CLIEnvelope(ok: true, result: ["id": id, "enabled": sub == "enable" ? "true" : "false"]))
            } else {
                print("Plugin \(id) enabled=\(sub == "enable")")
            }

        case "rm", "remove":
            guard let id = args.positionals.dropFirst(2).first ?? args.options["id"] else {
                throw CLIError("Usage: toolula plugin rm <plugin-id>")
            }
            try pm.remove(id: id)
            if args.isJSON {
                printJSON(CLIEnvelope(ok: true, result: ["removed": id]))
            } else {
                print("Removed plugin \(id)")
            }

        case "call":
            guard args.positionals.count >= 4 else {
                throw CLIError("Usage: toolula plugin call <plugin-id> <method> [--input <json>]")
            }
            let id = args.positionals[2]
            let method = args.positionals[3]
            guard let plugin = pm.plugin(id: id) else {
                throw CLIError("Plugin not found: \(id)")
            }
            let inputData = args.options["input"].flatMap { $0.data(using: .utf8) }
            let out = try OrkynWorkerHost.call(plugin: plugin, method: method, input: inputData, manager: pm)
            if let text = String(data: out, encoding: .utf8) {
                if args.isJSON {
                    print("{\"ok\":true,\"result\":\(text)}")
                } else {
                    print(text)
                }
            }

        case "usage":
            let refresh = args.flags.contains("refresh")
            let snapshot: UsageSnapshot
            let source: String
            if let plugin = pm.plugin(id: "model-usage"), plugin.enabled,
               let live = try? OrkynWorkerHost.fetchUsageSnapshot(plugin: plugin, forceRefresh: refresh, manager: pm) {
                snapshot = live
                source = "plugin:\(plugin.id)@\(plugin.manifest.version)"
            } else {
                let runs = (try? db.listBotRuns(limit: 200)) ?? []
                let fallbackStats = runs.isEmpty ? nil : OrkynAggregateStats(totalAgentsSpawned: runs.count, totalAgentTimeMs: 0)
                snapshot = LocalUsageScanner.scan(options: LocalUsageScanOptions(runtimeStats: fallbackStats))
                source = "native-scanner"
            }
            if args.isJSON {
                struct UsagePayload: Encodable { let source: String; let snapshot: UsageSnapshot }
                printJSON(CLIEnvelope(ok: true, result: UsagePayload(source: source, snapshot: snapshot)))
            } else {
                print("Source:  \(source)")
                print("Last 5h: \(snapshot.totals.last5h.tokens.allTotal) tokens, \(snapshot.totals.last5h.requests) reqs, \(snapshot.totals.last5h.sessions) sessions")
                print("Today:   \(snapshot.totals.today.tokens.allTotal) tokens, \(snapshot.totals.today.requests) reqs, \(snapshot.totals.today.sessions) sessions")
                for m in snapshot.models.prefix(8) {
                    print("  - [\(m.agentLabel)] \(m.model): 5h=\(m.last5h.tokens.allTotal) today=\(m.today.tokens.allTotal)")
                }
            }

        default:
            throw CLIError("Unknown plugin subcommand '\(sub)'")
        }
    }

    private static func handleRuntime(_ args: ParsedArgs, layout: CorePathLayout, db: ToolulaDatabase) throws {
        let runtime = BotRuntime(store: db, layout: layout)
        let action = args.positionals.dropFirst().first ?? "status"
        let id: String
        switch action {
        case "fleet-check":
            signal(SIGHUP, SIG_IGN)
            try WorkspaceManager(store: db, layout: layout).runFleetChecks()
            return
        case "agent-drain":
            signal(SIGHUP, SIG_IGN)
            Task.detached {
                do {
                    try await AgentRuntime(store: db).drain()
                    try db.syncFleetSessions()
                    // A Bot may have yielded its checkout to this native turn while Orkyn was closed.
                    if try runtime.hasQueuedWork() { try BotRuntime.launchWorker() }
                    Foundation.exit(0)
                } catch {
                    FileHandle.standardError.write(Data(error.localizedDescription.utf8))
                    Foundation.exit(1)
                }
            }
            dispatchMain()
        case "agent-host":
            guard let id = UUID(uuidString: try args.requireOption("session")) else { throw CLIError("Invalid session UUID.") }
            let tree = try args.requireOption("worktree")
            signal(SIGHUP, SIG_IGN)
            signal(SIGTERM, SIG_IGN)
            let leave = AgentHostExit()
            let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
            source.setEventHandler {
                leave.request()
                AgentSignal.post(id)
            }
            source.resume()
            Task.detached {
                do {
                    let agents = AgentRuntime(store: db)
                    try await agents.host(id, worktree: tree, retired: { leave.requested || getppid() == 1 }) {
                        try db.syncFleetSessions()
                        try agents.resumeQueue()
                        if try runtime.hasQueuedWork() { try BotRuntime.launchWorker() }
                    }
                    Foundation.exit(0)
                } catch {
                    FileHandle.standardError.write(Data(error.localizedDescription.utf8))
                    Foundation.exit(1)
                }
            }
            withExtendedLifetime(source) { dispatchMain() }
        case "agent-submit":
            guard args.options["require-approval"] == nil else { throw CLIError("Use --require-approval without a value.") }
            guard let provider = NativeAgent(rawValue: try args.requireOption("provider")) else {
                throw CLIError("Expected claude, codex or gemini.")
            }
            let tree = try WorkspaceManager(store: db, layout: layout).resolveWorktree(args.requireOption("worktree"))
            let prompt = args.options["prompt"] ?? String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
            var conversation: AgentSession
            if let key = args.options["session"] {
                guard let id = UUID(uuidString: key), let existing = try db.agentSession(id: id, worktreeId: tree.id),
                      existing.provider == provider else { throw AgentRunError.wrongSession }
                conversation = existing
            } else {
                guard !args.flags.contains("session") else { throw CLIError("Missing session UUID.") }
                conversation = AgentSession(worktreeId: tree.id, provider: provider)
            }
            if let model = args.options["model"] {
                if try db.agentSession(id: conversation.id, worktreeId: tree.id) == nil {
                    try db.saveAgentSession(conversation)
                }
                conversation = try AgentRuntime(store: db).setModel(model, effort: args.options["effort"], for: conversation)
            }
            let session = try AgentRuntime(store: db).submit(conversation, prompt: prompt,
                requireApproval: args.flags.contains("require-approval") ? true : nil)
            if args.isJSON { printJSON(CLIEnvelope(ok: true, result: ["sessionId": session.id.uuidString])) }
            else { print(session.id.uuidString) }
            return
        case "agent-requests", "agent-approve", "agent-reject":
            let agents = AgentRuntime(store: db)
            try agents.recover()
            if action != "agent-requests" {
                guard let request = UUID(uuidString: try args.requireOption("request")) else {
                    throw CLIError("Invalid request ID.")
                }
                try agents.decide(request, allow: action == "agent-approve")
                if args.isJSON { printJSON(CLIEnvelope(ok: true, result: ["requestId": request.uuidString])) }
                else { print(request.uuidString) }
            } else {
                let items = try agents.reviews()
                if args.isJSON { printJSON(CLIEnvelope(ok: true, result: items)) }
                else {
                    for item in items {
                        print(item.id, item.provider.name, item.tool, item.directory)
                        print(item.detail)
                    }
                }
            }
            return
        case "agent-progress":
            guard let id = UUID(uuidString: try args.requireOption("session")) else { throw CLIError("Invalid session UUID.") }
            let items = try db.agentProgress(session: id)
            if args.isJSON { printJSON(CLIEnvelope(ok: true, result: items)) }
            else { printJSON(items) }
            return
        case "agent-status", "agent-cancel":
            let agents = AgentRuntime(store: db)
            try agents.recover()
            if let key = args.options["session"] {
                guard let sessionID = UUID(uuidString: key),
                      let tree = try db.db.query("SELECT worktree_id FROM agent_sessions WHERE id=?",
                                                 [.text(sessionID.uuidString)]).first?.string("worktree_id") else {
                    throw CLIError("Unknown session.")
                }
                if action == "agent-cancel" { try agents.cancel(sessionID) }
                guard let session = try db.agentSession(id: sessionID, worktreeId: tree) else { throw AgentRunError.wrongSession }
                if args.isJSON { printJSON(CLIEnvelope(ok: true, result: session)) }
                else {
                    print(session.provider.name, session.busy ? "[active]" : "[idle]", session.title)
                    for entry in session.entries { print(entry.kind.rawValue, entry.text) }
                }
            } else {
                guard action == "agent-status" else { throw CLIError("Missing --session.") }
                let active = try agents.active()
                if args.isJSON { printJSON(CLIEnvelope(ok: true, result: active)) }
                else { for item in active { print(item.id, item.state.rawValue, item.provider.name, item.title) } }
            }
            return
        case "submit":
            id = try runtime.enqueue(bot: args.requireOption("bot"), prompt: args.options["prompt"] ?? "").id
        case "approve":
            id = try args.requireOption("run")
            try runtime.approve(id)
        case "reject":
            id = try args.requireOption("run")
            try runtime.reject(id)
        case "cancel":
            id = try args.requireOption("run")
            try runtime.cancel(id)
        case "retry":
            id = try runtime.retry(args.requireOption("run")).id
        case "status":
            if let runID = args.options["run"] {
                guard let run = try db.botRun(id: runID) else { throw CLIError("Unknown run.") }
                if args.isJSON { printJSON(CLIEnvelope(ok: true, result: run)) }
                else { print("\(run.id)  [\(run.status.rawValue)]  \(run.summary)") }
            } else {
                let ids = try runtime.recentIDs()
                let runs = try db.listBotRuns(limit: 100).filter { ids.contains($0.id) }
                if args.isJSON { printJSON(CLIEnvelope(ok: true, result: runs)) }
                else if runs.isEmpty { print("No background jobs.") }
                else { for run in runs { print("\(run.id)  [\(run.status.rawValue)]  \(run.summary.prefix(120))") } }
            }
            return
        case "drain":
            signal(SIGHUP, SIG_IGN)
            // Independent drainers share the same transactional claim and concurrency limit.
            let group = DispatchGroup()
            for _ in 1..<(try db.agentCapacity()) {
                DispatchQueue.global(qos: .utility).async(group: group) {
                    do { while try runtime.runNext() != nil {} }
                    catch { FileHandle.standardError.write(Data(error.localizedDescription.utf8)) }
                }
            }
            defer {
                group.wait()
                try? AgentRuntime(store: db).resumeQueue()
            }
            while try runtime.runNext() != nil {}
            return
        case "watch":
            // No listener: this can coexist with the app's local HTTP gateway.
            var workers: [Process] = []
            while true {
                workers.removeAll { !$0.isRunning }
                try AgentRuntime(store: db).resumeQueue()
                try WorkspaceManager(store: db, layout: layout).resumeFleet()
                let scheduled = try runtime.scheduleDue()
                if workers.isEmpty || !scheduled.isEmpty, try runtime.hasPendingWork() {
                    workers.append(try BotRuntime.launchWorker())
                }
                Thread.sleep(forTimeInterval: 3)
            }
        default: throw CLIError("Expected runtime submit, approve, reject, cancel, retry, status, drain or watch.")
        }
        if action != "cancel" && action != "reject" { try BotRuntime.launchWorker() }
        if args.isJSON { printJSON(CLIEnvelope(ok: true, result: ["runId": id])) }
        else { print(id) }
    }

    private static func handleServe(_ args: ParsedArgs, layout: CorePathLayout, db: ToolulaDatabase) throws {
        let host = args.options["host"] ?? "127.0.0.1"
        guard !args.flags.contains("port"), !args.flags.contains("host"),
              let port = UInt16(args.options["port"] ?? String(PelorusDaemonServer.defaultPort)) else {
            throw CLIError("Expected a loopback host and a port between 0 and 65535.")
        }
        let server = PelorusDaemonServer(db: db, layout: layout, host: host, port: port)
        let desc = try server.start()

        if args.isJSON {
            printJSON(CLIEnvelope(ok: true, result: desc))
            fflush(stdout)
        } else {
            print("Orkyn Daemon listening on \(desc.baseURLString) (pid \(desc.pid))")
            print("Endpoints: /health  /v1/status  /v1/bots  /v1/fleet/runs  /v1/webhooks/:kind  /v1/events (SSE)")
            fflush(stdout)
        }

        let runtime = BotRuntime(store: db, layout: layout)
        let positions = Positions(store: db, channels: [])
        let execute = args.flags.contains("execute-schedules")
        var watchTask: Task<Void, Never>?
        var nextWatchPoll = Date.distantPast
        var positionTask: Task<Void, Never>?
        var nextPositionPoll = Date.distantPast
        func pollWatchesIfDue() {
            guard watchTask == nil, Date() >= nextWatchPoll else { return }
            guard (try? db.githubWatches().isEmpty) == false else {
                nextWatchPoll = Date().addingTimeInterval(60)
                return
            }
            nextWatchPoll = Date().addingTimeInterval(60)
            watchTask = Task {
                let results = await db.pollGitHubWatches()
                var hadError = false
                for item in results {
                    if item.error != nil { hadError = true }
                    if !item.changes.isEmpty {
                        server.broadcastSSE(event: "github.pr.changed", data: [
                            "repo": .string(item.watch.repo),
                            "number": .number(Double(item.watch.number)),
                            "changes": .array(item.changes.map { .string($0.rawValue) })
                        ])
                    }
                    if let repair = item.repair {
                        server.broadcastSSE(event: "github.repair.queued", data: [
                            "repairId": .string(repair.id),
                            "repo": .string(repair.repo),
                            "number": .number(Double(repair.number)),
                            "headSHA": .string(repair.headSHA)
                        ])
                    }
                }
                DispatchQueue.main.async {
                    if hadError { nextWatchPoll = Date().addingTimeInterval(300) }
                    watchTask = nil
                }
            }
        }
        func pollPositionGitHubIfDue() {
            guard positionTask == nil, Date() >= nextPositionPoll else { return }
            guard (try? db.autonomyPaused()) == false else {
                return
            }
            let pulls = (try? positions.openPulls()) ?? []
            let watchers = (try? positions.needsGitHubPolling()) ?? []
            let healthDue = (try? positions.hasPendingPostMergeChecks()) ?? false
            guard !pulls.isEmpty || !watchers.isEmpty || healthDue else {
                nextPositionPoll = Date().addingTimeInterval(120)
                return
            }
            let interval: TimeInterval = (watchers.isEmpty && !healthDue) ? 300 : 120
            nextPositionPoll = Date().addingTimeInterval(interval)
            positionTask = Task {
                var hadError = false
                do {
                    if !pulls.isEmpty { try await positions.follow(pulls) }
                } catch {
                    hadError = true
                    FileHandle.standardError.write(Data("Positions follow: \(error.localizedDescription)\n".utf8))
                }
                do {
                    if !watchers.isEmpty { try await positions.pollIssueEvents() }
                } catch {
                    hadError = true
                    FileHandle.standardError.write(Data("Positions issues: \(error.localizedDescription)\n".utf8))
                }
                do {
                    let health = try await positions.checkPostMergeHealth()
                    for outcome in health where outcome.status == .revertOpened {
                        server.broadcastSSE(event: "position.revert.opened", data: [
                            "positionId": .string(outcome.positionId),
                            "number": .number(Double(outcome.prNumber)),
                            "mergeSHA": .string(outcome.mergeSHA),
                            "url": .string(outcome.revertURL ?? "")
                        ])
                    }
                } catch {
                    hadError = true
                    FileHandle.standardError.write(Data("Positions health: \(error.localizedDescription)\n".utf8))
                }
                server.broadcastSSE(event: "position.events.updated", data: [
                    "hadError": .bool(hadError)
                ])
                DispatchQueue.main.async {
                    if hadError { nextPositionPoll = Date().addingTimeInterval(300) }
                    positionTask = nil
                }
            }
        }
        func scheduleCLI() {
            do {
                try AgentRuntime(store: db).resumeQueue()
                try WorkspaceManager(store: db, layout: layout).resumeFleet()
                for ended in try positions.sync() {
                    server.broadcastSSE(event: "position.shift.ended", data: [
                        "positionId": .string(ended.position),
                        "shiftId": .string(ended.id),
                        "status": .string(ended.status.rawValue)
                    ])
                }
                if try !db.autonomyPaused() {
                    for run in try runtime.scheduleDue() {
                        server.broadcastSSE(event: "bot.triggered", data: [
                            "botId": .string(run.botId), "runId": .string(run.id), "reason": .string(run.triggerReason)
                        ])
                    }
                    if try runtime.hasPendingWork() { try BotRuntime.launchWorker() }
                    for position in try positions.due() {
                        do {
                            let shift = try positions.start(position.id)
                            server.broadcastSSE(event: "position.shift.started", data: [
                                "positionId": .string(position.id),
                                "shiftId": .string(shift.id),
                                "reason": .string("schedule")
                            ])
                        } catch {
                            FileHandle.standardError.write(Data("Position \(position.name): \(error.localizedDescription)\n".utf8))
                        }
                    }
                    for item in try positions.dueByEvents() {
                        do {
                            let shift = try positions.start(item.position.id, triggerEvents: item.events)
                            server.broadcastSSE(event: "position.shift.started", data: [
                                "positionId": .string(item.position.id),
                                "shiftId": .string(shift.id),
                                "reason": .string("event"),
                                "eventCount": .number(Double(item.events.count))
                            ])
                        } catch {
                            FileHandle.standardError.write(Data("Position \(item.position.name): \(error.localizedDescription)\n".utf8))
                        }
                    }
                }
            } catch {
                FileHandle.standardError.write(Data("Runtime: \(error.localizedDescription)\n".utf8))
            }
            pollWatchesIfDue()
            pollPositionGitHubIfDue()
        }
        if execute { scheduleCLI() }
        // Background Bot schedule & heartbeat ticker (30s) when running standalone daemon
        let timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { _ in
            if execute { scheduleCLI() }
            guard (try? db.autonomyPaused()) == false else { return }
            guard let bots = try? db.listBots() else { return }
            let now = Date()
            for var bot in bots where bot.enabled {
                if execute && bot.runner.executableName != nil && bot.projectId != nil { continue }
                let due: String? = {
                    switch bot.scheduleKind {
                    case .manual: return nil
                    case .interval:
                        let ref = bot.lastRunAt ?? bot.createdAt
                        return now.timeIntervalSince(ref) >= Double(bot.intervalMinutes * 60) ? "interval" : nil
                    case .cron:
                        guard let matcher = CronExpressionMatcher(expression: bot.cronExpression),
                              matcher.matches(now) else { return nil }
                        if let last = bot.lastRunAt, Calendar.current.isDate(last, equalTo: now, toGranularity: .minute) {
                            return nil
                        }
                        return "cron"
                    case .heartbeat:
                        let ref = bot.lastHeartbeatAt ?? bot.createdAt
                        return now.timeIntervalSince(ref) >= Double(bot.heartbeatSeconds) ? "heartbeat" : nil
                    }
                }()
                guard let reason = due else { continue }
                let run = BotRunRecord(
                    botId: bot.id,
                    triggerReason: reason,
                    worktreeId: bot.worktreeId,
                    status: .queued,
                    summary: "Scheduled \(reason) check queued by toolula serve"
                )
                try? db.upsertBotRun(run)
                bot.lastRunAt = now
                if reason == "heartbeat" { bot.lastHeartbeatAt = now }
                bot.updatedAt = now
                try? db.upsertBot(bot)
                ConnectorDispatcher.notifyBotRun(bot: bot, status: "queued", reason: reason, summary: run.summary)
                server.broadcastSSE(event: "bot.triggered", data: [
                    "botId": .string(bot.id),
                    "botName": .string(bot.name),
                    "runId": .string(run.id),
                    "reason": .string(reason)
                ])
            }
        }
        RunLoop.main.add(timer, forMode: .common)

        let sigInt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        let sigTerm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        let shutdown: () -> Void = {
            server.stop()
            Foundation.exit(0)
        }
        sigInt.setEventHandler(handler: shutdown)
        sigTerm.setEventHandler(handler: shutdown)
        sigInt.resume()
        sigTerm.resume()
        withExtendedLifetime((sigInt, sigTerm)) { RunLoop.main.run() }
    }

    private static func handleAutonomy(_ args: ParsedArgs, db: ToolulaDatabase) throws {
        let sub = args.positionals.dropFirst().first ?? "status"
        switch sub {
        case "status":
            let status = try db.autonomyStatus()
            if args.isJSON {
                printJSON(CLIEnvelope(ok: true, result: status))
            } else {
                print("Autonomy:               \(status.paused ? "PAUSED" : "RUNNING")")
                print("Enabled bots:           \(status.enabledBots)")
                print("Active positions:       \(status.activePositions)")
                print("Queued position events: \(status.queuedPositionEvents)")
                print("Pending PR repairs:     \(status.pendingRepairs)")
                print("Pending bot requests:   \(status.pendingBotRuns)")
            }
        case "pause":
            try db.setAutonomyPaused(true)
            let status = try db.autonomyStatus()
            if args.isJSON {
                printJSON(CLIEnvelope(ok: true, result: status))
            } else {
                print("Autonomy paused.")
            }
        case "resume":
            try db.setAutonomyPaused(false)
            let status = try db.autonomyStatus()
            if args.isJSON {
                printJSON(CLIEnvelope(ok: true, result: status))
            } else {
                print("Autonomy resumed.")
            }
        default:
            throw CLIError("Usage: toolula autonomy status|pause|resume [--json]")
        }
    }

    private static func handleDaemon(_ args: ParsedArgs, layout: CorePathLayout) throws {
        let sub = args.positionals.dropFirst().first ?? "status"
        switch sub {
        case "status":
            if let desc = PelorusDaemonServer.readRunningDescriptor(layout: layout) {
                if args.isJSON {
                    printJSON(CLIEnvelope(ok: true, result: desc))
                } else {
                    print("Running: \(desc.baseURLString) (pid \(desc.pid), started \(desc.startedAt))")
                }
            } else {
                if args.isJSON {
                    struct OfflineReport: Encodable { let running: Bool; let rootPath: String }
                    printJSON(CLIEnvelope(ok: true, result: OfflineReport(running: false, rootPath: layout.root.path)))
                } else {
                    print("Orkyn Daemon is not running.")
                }
            }
        default:
            throw CLIError("Unknown daemon subcommand '\(sub)'")
        }
    }

    private static func handleWebhook(_ args: ParsedArgs, layout: CorePathLayout) throws {
        let sub = args.positionals.dropFirst().first ?? "send"
        guard sub == "send" else { throw CLIError("Usage: toolula webhook send --kind <kind> [--target <target>] [--summary <text>]") }
        guard let desc = PelorusDaemonServer.readRunningDescriptor(layout: layout) else {
            throw CLIError("Orkyn Daemon is not running. Start 'toolula serve' or launch Orkyn.app first.")
        }
        let kind = try args.requireOption("kind").lowercased()
        guard BotConnectorKind(rawValue: kind) != nil else {
            throw CLIError("Expected webhook, github, slack, linear or discord.")
        }
        let target = args.options["target"] ?? ""
        let summary = args.options["summary"] ?? "Manual webhook test"
        let eventName = args.options["event"] ?? "manual_test"

        guard let url = URL(string: "\(desc.baseURLString)/v1/webhooks/\(kind)") else {
            throw CLIError("Invalid daemon URL.")
        }
        var req = URLRequest(url: url, timeoutInterval: 8)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let payload: [String: String] = ["target": target, "event": eventName, "summary": summary]
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let sem = DispatchSemaphore(value: 0)
        var outData: Data?
        var reqErr: Error?
        URLSession.shared.dataTask(with: req) { data, response, err in
            outData = data
            reqErr = err
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                reqErr = CLIError("Webhook failed (HTTP \(http.statusCode))")
            }
            sem.signal()
        }.resume()
        sem.wait()

        if let reqErr { throw reqErr }
        if let outData, let text = String(data: outData, encoding: .utf8) {
            print(text)
        }
    }

    private static func printJSON<T: Encodable>(_ value: T) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(value), let text = String(data: data, encoding: .utf8) {
            print(text)
        }
    }

    private static func printHelp() {
        print("""
        toolula — Orkyn Workspace & Runtime CLI

        Usage: toolula <command> [options]

        Commands:
          status                               Show runtime database and index status
          sync                                 Index legacy ~/Toolula JSON data into SQLite
          agent-context                        Print machine-readable command schema
          project list|add|show|memory                Manage registered Git & folder projects
          worktree list|current|show|create|set|rm|changes|diff|merge
                                               Manage isolated worktrees, diffs & merges
          fleet runners|plan|list|workers|context|checkpoint|send|inbox|mailbox|post|resolve|check|budget|report|adopt
                                               Inspect & coordinate multi-agent fleets
          bots list|create|show|enable|pause|runs|connector-add|rm
          bots team --bot <id> [--allow <id> | --remove <id>]
          bots report --run <supervisor-run-id>
          bots memory --bot <id> [--file SOUL.md|MEMORY.md [--write]]
          github triggers | secret --repo <owner/name> | trigger-remove --repo <owner/name>
          github trigger --repo <owner/name> --allow <login,...> [--command /orkyn] [--auto-reply on|off] [--rotate]
          github replies [--all] | reply --run <id> [--post [--checked] | --dismiss]
                                               Signed GitHub comments request Bots; review replies to the thread
          chat status | connect --platform slack|discord|linear|feishu (tokens on stdin) | disconnect --platform <p>
          chat trigger --platform <p> --channel <id|team-key> --allow <member-id|email,...> [--label <name>] [--command !orkyn] [--auto-reply on|off]
          chat triggers [--platform <p>] | trigger-remove --platform <p> --channel <id>
          chat replies [--all] | reply --run <id> [--post [--checked] | --dismiss]
                                               Slack/Discord channel messages request Bots; review replies in the thread
                                               Manage persistent scheduled & heartbeat Bots
          account list|login NAME|use NAME|logout NAME|claude-status    Codex Bot profiles and Claude status line
          plugin list|install|inspect|enable|disable|rm|call|usage
                                               Install and run trusted Orkyn plugins
          runtime agent-submit --provider claude|codex|gemini --worktree <selector> [--session <uuid>] [--prompt <text>] [--model <name>] [--effort <level>] [--require-approval]
          runtime agent-requests
          runtime agent-approve|agent-reject --request <uuid>
          runtime agent-status [--session <uuid>]
          runtime agent-progress --session <uuid>
          runtime agent-cancel --session <uuid>
          runtime submit --bot <name> [--prompt <text>]
          runtime approve|reject|cancel|retry|status --run <id>
          runtime drain|watch                  Run approved jobs once or watch CLI schedules
          serve [--host 127.0.0.1] [--port 49210] [--execute-schedules]
                                               Start Orkyn local HTTP/SSE & webhook daemon
          daemon status                        Check running Orkyn daemon endpoint
          webhook send --kind <k> [--target <t>] [--summary <s>]
                                               Send a connector webhook to the active daemon
          ports [--worktree <sel>]             Detect local listening service ports
          search <query>                       Full-text search across indexed conversations
          memory list|add|rm                   Manage long-term memories

        Common Options:
          --json                               Emit machine-readable JSON
          -h, --help                           Show this help message
        """)
    }
}

private struct AgentContextCommand: Encodable {
    let name: String
    let summary: String
}

private struct AgentContextSchema: Encodable {
    let version: String
    let commands: [AgentContextCommand]

    static let current = AgentContextSchema(
        version: "0.1.0",
        commands: [
            .init(name: "status", summary: "Show Orkyn SQLite database and counts"),
            .init(name: "sync", summary: "Index legacy ~/Toolula JSON files into SQLite + FTS5"),
            .init(name: "project memory", summary: "Show notes for [--worktree SELECTOR], --save from stdin or --clear with --revision N"),
            .init(name: "runtime agent-progress", summary: "Latest 30 automatic observations for --session UUID"),
            .init(name: "project list", summary: "List registered Git repositories and folder workspaces"),
            .init(name: "project add", summary: "Register a Git repository or folder workspace"),
            .init(name: "project show", summary: "Show one registered project"),
            .init(name: "worktree list", summary: "List managed worktrees"),
            .init(name: "worktree current", summary: "Resolve the worktree containing the current working directory"),
            .init(name: "worktree show", summary: "Inspect one worktree by selector"),
            .init(name: "worktree create", summary: "Create a new Git worktree or child folder workspace"),
            .init(name: "worktree set", summary: "Update worktree displayName, status, comment, unread, or parent"),
            .init(name: "worktree rm", summary: "Remove a worktree"),
            .init(name: "worktree changes", summary: "List git status changes inside a worktree"),
            .init(name: "worktree merge", summary: "Commit & merge a child worktree branch into its parent"),
            .init(name: "fleet runners", summary: "Discover installed local CLI agents (claude, codex, gemini, aider)"),
            .init(name: "fleet send", summary: "Send a note from a worker checkout to --to <task number> --body <text>"),
            .init(name: "fleet context", summary: "Current assignment, checkpoints, checks, prerequisite receipts and directed notes"),
            .init(name: "fleet checkpoint", summary: "Save progress from the worker checkout with --revision N --done TEXT --verification TEXT --next TEXT [--blocker TEXT]"),
            .init(name: "fleet inbox", summary: "Read messages for the current worker checkout"),
            .init(name: "fleet check", summary: "Recheck the integration snapshot for --worker <id>"),
            .init(name: "fleet backup", summary: "Show or set one automatic failover per task --run <id> [--provider <agent>|off]"),
            .init(name: "fleet budget", summary: "Show or update --run <id> [--tokens N|off] [--usd N|off] [--rate USD-per-million|off]"),
            .init(name: "fleet report", summary: "Acceptance criteria, verification history and merges for --run <id> [--format markdown]"),
            .init(name: "fleet plan", summary: "Show a supervisor draft (--worktree) or a dispatched plan (--run)"),
            .init(name: "fleet list", summary: "List orchestrated fleet runs"),
            .init(name: "fleet workers", summary: "List isolated workers and diff metrics"),
            .init(name: "fleet mailbox", summary: "Inspect inter-agent and Needs-You approval mailbox items"),
            .init(name: "fleet adopt", summary: "Merge an isolated worker branch into its parent worktree"),
            .init(name: "bots list", summary: "List persistent scheduled and heartbeat Bots"),
            .init(name: "bots team", summary: "List, allow or remove Bot delegation targets"),
            .init(name: "bots report", summary: "Review delegated tasks and results for --run"),
            .init(name: "bots memory", summary: "Show the folder, read --file SOUL.md|MEMORY.md, or replace it from stdin with --write"),
            .init(name: "bots create", summary: "Create a persistent Bot with role, schedule, and worktree isolation"),
            .init(name: "bots runs", summary: "Inspect Bot execution history and diff stats"),
            .init(name: "github trigger", summary: "Accept signed /orkyn comments for --repo from --allow logins; prints a new webhook secret"),
            .init(name: "github replies", summary: "List unpublished replies to GitHub threads"),
            .init(name: "github reply", summary: "Show, --post (after review) or --dismiss the reply for --run"),
            .init(name: "chat connect", summary: "Save a Slack (xapp- and xoxb-) or Discord bot token, or a Linear API key, read from stdin to the Keychain"),
            .init(name: "chat trigger", summary: "Accept !orkyn messages in a Slack or Discord --channel, or Linear issue comments in a team (--channel ENG), from --allow member IDs or emails"),
            .init(name: "chat replies", summary: "List unpublished replies to Slack and Discord threads"),
            .init(name: "chat reply", summary: "Show, --post (after review) or --dismiss the chat reply for --run"),
            .init(name: "bots connector-add", summary: "Bind a Slack, GitHub, Linear, Discord, or Webhook connector to a Bot"),
            .init(name: "plugin install", summary: "Install an Orkyn plugin from GitHub or a local folder"),
            .init(name: "plugin usage", summary: "Collect local model/agent token usage across Claude, Antigravity, Gemini & Codex"),
            .init(name: "runtime agent-submit", summary: "Submit a native coding turn with --provider, --worktree and a prompt on stdin"),
            .init(name: "runtime agent-requests", summary: "Show pending native turn and tool approvals"),
            .init(name: "runtime agent-approve", summary: "Allow one approval with --request"),
            .init(name: "runtime agent-reject", summary: "Reject one approval with --request"),
            .init(name: "runtime agent-status", summary: "List active coding turns or read a transcript with --session"),
            .init(name: "runtime agent-cancel", summary: "Stop an active coding turn with --session"),
            .init(name: "runtime submit", summary: "Start a background CLI Bot with --bot and optional --prompt"),
            .init(name: "runtime reject", summary: "Decline an unapproved Bot request with --run"),
            .init(name: "runtime approve", summary: "Approve a queued CLI Bot with --run"),
            .init(name: "runtime cancel", summary: "Cancel a background job with --run"),
            .init(name: "runtime retry", summary: "Retry a failed or cancelled job with --run"),
            .init(name: "runtime status", summary: "Read a background job with --run or list recent jobs"),
            .init(name: "runtime watch", summary: "Run scheduled CLI Bots without the GUI"),
            .init(name: "autonomy status|pause|resume", summary: "Inspect or toggle the global autonomy Kill Switch"),
            .init(name: "serve", summary: "Start the Orkyn HTTP/SSE daemon, Bot cron loop, and inbound webhook gateway"),
            .init(name: "daemon status", summary: "Inspect the currently active Orkyn daemon endpoint and PID"),
            .init(name: "webhook send", summary: "Send a test event to the active webhook gateway"),
            .init(name: "search", summary: "Full-text search indexed messages across conversations"),
            .init(name: "memory list", summary: "List long-term memories"),
            .init(name: "memory add", summary: "Add a long-term memory entry"),
            .init(name: "memory rm", summary: "Remove a long-term memory entry")
        ]
    )
}

ToolulaCLI.main()

/// Set from a signal handler queue and read by the host loop.
private final class AgentHostExit: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var requested: Bool { lock.withLock { value } }
    func request() { lock.withLock { value = true } }
}
