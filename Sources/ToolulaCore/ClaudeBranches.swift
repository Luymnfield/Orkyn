import Foundation

/// How full the model's memory of a conversation is.
public struct AgentContext: Codable, Equatable, Sendable {
    public let used: Int
    public internal(set) var limit: Int?

    public init(used: Int, limit: Int?) {
        self.used = used
        self.limit = limit
    }

    /// From 0 to 1. Nil until the limit is known.
    public var level: Double? { limit.flatMap { $0 > 0 ? min(1, max(0, Double(used) / Double($0))) : nil } }

    public static func short(_ tokens: Int) -> String {
        tokens < 1000 ? "\(tokens)" : tokens < 999_500 ? "\(Int((Double(tokens) / 1000).rounded()))k"
            : (Double(tokens) / 1_000_000).formatted(.number.precision(.fractionLength(0...1)).locale(Locale(identifier: "en_US"))) + "M"
    }
}

extension AgentEntry {
    /// An entry that stands for something Orkyn or the CLI did with the conversation itself.
    public static let compacted = "/compact", restored = "/rewind"

    /// How much was in the conversation before and after it was shortened.
    public var compaction: (before: Int, after: Int)? {
        guard kind == .tool, text == Self.compacted else { return nil }
        let numbers = detail.split(separator: " ").compactMap { Int($0) }
        return numbers.count == 2 ? (numbers[0], numbers[1]) : nil
    }
    public var restoredFiles: [String]? { kind == .tool && text == Self.restored ? detail.split(separator: "\n").map(String.init) : nil }
}

/// Questions to Claude Code outside a turn. Nothing is sent to a model.
public enum ClaudeControl {
    static let checkpoints = "CLAUDE_CODE_ENABLE_SDK_FILE_CHECKPOINTING"

    public struct Command: Equatable, Hashable, Sendable, Identifiable {
        public let name: String
        public let detail: String
        public let hint: String
        public var id: String { name }

        public init(name: String, detail: String, hint: String = "") {
            self.name = name
            self.detail = detail
            self.hint = hint
        }
    }

    public struct Share: Equatable, Sendable {
        /// The conversation itself, or what comes with it, such as tools and instructions.
        public let conversation: Int
        public let overhead: Int
        public let context: AgentContext
    }

    /// What `/` offers in a folder: the CLI's own commands, and skills of the user, the project and plugins.
    public static func commands(in directory: String, executable: String? = nil) throws -> [Command] {
        let reply = try ask([], directory: directory, options: ["--no-session-persistence", "--strict-mcp-config"], executable: executable)[0]
        return (reply["commands"] as? [AgentJSON] ?? []).compactMap { item in
            guard let name = item["name"] as? String, !name.isEmpty, !name.hasPrefix("_"), !own.contains(name) else { return nil }
            var detail = item["description"] as? String ?? ""
            if let ending = item["descriptionEnding"] as? String, detail.hasSuffix(ending) { detail.removeLast(ending.count) }
            return Command(name: name, detail: detail.replacingOccurrences(of: "\n", with: " "), hint: item["argumentHint"] as? String ?? "")
        }
    }

    /// Orkyn has its own controls for these, or they only make sense in a terminal.
    private static let own: Set<String> = ["clear", "model", "effort", "color", "focus", "heapdump", "workflow-launch-exec", "rename"]

    public static func share(_ session: AgentSession, directory: String, executable: String? = nil) throws -> Share? {
        guard session.provider == .claude, let id = session.ownRemoteID else { return nil }
        let options = ["--resume", id.uuidString.lowercased(), "--no-session-persistence"] + NativeAgent.flag(session.model)
        let reply = try ask([["subtype": "get_context_usage"]], directory: directory, options: options, executable: executable)[1]
        guard let used = reply["totalTokens"] as? Int, let limit = reply["maxTokens"] as? Int, limit > 0 else { return nil }
        let talk = (reply["categories"] as? [AgentJSON] ?? []).first { $0["id"] as? String == "messages" }?["tokens"] as? Int ?? 0
        return Share(conversation: talk, overhead: max(0, used - talk), context: AgentContext(used: used, limit: limit))
    }

    /// Blocks until Claude Code has answered everything. The first answer belongs to the greeting.
    static func ask(_ requests: [AgentJSON], directory: String, options: [String], executable: String? = nil, seconds: Double = 30) throws -> [AgentJSON] {
        guard let binary = executable ?? NativeAgent.claude.executable else { throw BotRuntime.Failure("CLI unavailable: Claude Code") }
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: binary)
        // The user's hooks belong to real turns.
        process.arguments = ["--print", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                             "--settings", #"{"disableAllHooks":true}"#] + options
        process.currentDirectoryURL = URL(fileURLWithPath: directory, isDirectory: true)
        process.environment = ProcessInfo.processInfo.environment.merging(AgentProcess.environment.merging([checkpoints: "1"]) { $1 }) { $1 }
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let all = [["subtype": "initialize"]] + requests
        let frames = try all.enumerated().reduce(into: Data()) { data, item in
            data += try JSONSerialization.data(withJSONObject: ["type": "control_request", "request_id": "\(item.offset)", "request": item.element] as AgentJSON) + Data([10])
        }
        try process.run()
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { if process.isRunning { process.terminate() } }
        // The program may end before it has read everything; that must not end Orkyn.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try? input.fileHandleForWriting.write(contentsOf: frames)
        var replies: [Int: AgentJSON] = [:], rest = Data()
        while replies.count < all.count {
            let chunk = output.fileHandleForReading.availableData
            if chunk.isEmpty { break }
            rest += chunk
            while let end = rest.firstIndex(of: 10) {
                let line = rest[..<end]
                rest = Data(rest[rest.index(after: end)...])
                guard let frame = try? JSONSerialization.jsonObject(with: line) as? AgentJSON, frame["type"] as? String == "control_response",
                      let response = frame["response"] as? AgentJSON, let index = (response["request_id"] as? String).flatMap(Int.init) else { continue }
                replies[index] = response["response"] as? AgentJSON ?? ["error": response["error"] ?? ""]
            }
        }
        try? input.fileHandleForWriting.close()
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) { if process.isRunning { process.terminate() } }
        process.waitUntilExit()
        guard replies.count == all.count else { throw BotRuntime.Failure("Claude Code did not answer.") }
        return all.indices.map { replies[$0] ?? [:] }
    }
}

/// `/command` at the start of a message.
public enum AgentCommands {
    /// What was typed after the slash, while the caret is still in the name.
    public static func query(in text: String, caret: Int) -> String? {
        let whole = text as NSString
        guard whole.hasPrefix("/"), caret > 0, caret <= whole.length else { return nil }
        let typed = whole.substring(with: NSRange(location: 1, length: caret - 1))
        return typed.contains(where: { $0.isWhitespace || $0 == "/" }) ? nil : typed
    }

    /// The best matches first: how a name begins, how one of its words begins, then what it contains, then what it does.
    /// Within one rank the given order stays.
    public static func search(_ query: String, in commands: [ClaudeControl.Command]) -> [ClaudeControl.Command] {
        guard !query.isEmpty else { return commands }
        func rank(_ command: ClaudeControl.Command) -> Int? {
            if command.name.range(of: query, options: [.caseInsensitive, .anchored]) != nil { return 0 }
            let words = command.name.split { !$0.isLetter && !$0.isNumber }
            if words.contains(where: { $0.range(of: query, options: [.caseInsensitive, .anchored]) != nil }) { return 1 }
            if command.name.localizedCaseInsensitiveContains(query) { return 2 }
            return command.detail.localizedCaseInsensitiveContains(query) ? 3 : nil
        }
        return commands.enumerated().compactMap { item in rank(item.element).map { ($0, item.offset, item.element) } }
            .sorted { ($0.0, $0.1) < ($1.0, $1.1) }.map(\.2)
    }
}

/// Where one of the user's messages is in Claude Code's own record of a conversation.
struct ClaudeBranch {
    let message: String
    /// The conversation up to here does not know the message yet.
    let parent: String

    /// Plan first, and where a branch leaves the original.
    static func arguments(_ launch: AgentLaunch) -> [String] {
        (launch.planning ? ["--permission-mode", "plan"] : [])
            + (launch.fork.map { ["--fork-session", "--resume-session-at", $0] } ?? [])
    }

    static func record(_ session: UUID, home: URL) -> URL? {
        let projects = home.appendingPathComponent(".claude/projects", isDirectory: true)
        let name = session.uuidString.lowercased() + ".jsonl"
        return ((try? FileManager.default.contentsOfDirectory(atPath: projects.path)) ?? []).lazy
            .map { projects.appendingPathComponent($0).appendingPathComponent(name) }.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Messages carry the ID of their entry. Older ones, and those written in a terminal, are found by their words.
    static func find(_ entry: AgentEntry, in session: AgentSession, home: URL, pictures: URL = AgentAttachments.folder) throws -> ClaudeBranch? {
        guard let id = session.remoteID, let file = record(id, home: home) else { return nil }
        let data = try Data(contentsOf: file, options: .mappedIfSafe)
        let key = entry.id.uuidString.lowercased(), words = AgentAttachments.wire(entry.text, in: pictures).text
        let newline = Data([10]), kind = Data(#""type":"user""#.utf8)
        var alike: [ClaudeBranch] = [], start = data.startIndex
        while start < data.endIndex {
            let end = data.range(of: newline, in: start..<data.endIndex)?.lowerBound ?? data.endIndex
            let line = data[start..<end]
            start = end < data.endIndex ? end + 1 : end
            guard line.range(of: kind) != nil,
                  let item = try? JSONSerialization.jsonObject(with: line) as? AgentJSON, item["type"] as? String == "user",
                  item["isSidechain"] as? Bool != true, item["isMeta"] as? Bool != true, let uuid = item["uuid"] as? String else { continue }
            let found = ClaudeBranch(message: uuid, parent: item["parentUuid"] as? String ?? "")
            if uuid == key { return found }
            let content = (item["message"] as? AgentJSON)?["content"]
            if content as? String == words || (content as? [AgentJSON])?.first?["text"] as? String == words { alike.append(found) }
        }
        // The same words may have been sent more than once.
        guard let place = session.entries.firstIndex(where: { $0.id == entry.id }) else { return nil }
        let later = session.entries[(place + 1)...].filter { $0.kind == .user && !$0.isSteered && $0.text == entry.text }.count
        return alike.count > later ? alike[alike.count - 1 - later] : nil
    }
}

extension AgentRuntime {
    /// What taking back Claude's edits since a message would change.
    public struct Rewind: Equatable, Sendable {
        public let files: [String]
        public let insertions: Int
        public let deletions: Int
    }

    /// Whether the conversation can go on from before this entry.
    public static func branches(_ session: AgentSession, at entry: AgentEntry) -> Bool {
        session.provider == .claude && session.duty == nil && entry.kind == .user && !entry.isSteered && entry.text != AgentEntry.compacted
            && !entry.text.hasPrefix(Orchestration.mark)
    }

    /// A conversation that goes on from before one of the user's messages. The original stays as it is.
    public func branch(_ session: AgentSession, before id: UUID, restored: [String] = [],
                       home: URL = FileManager.default.homeDirectoryForCurrentUser) throws -> AgentSession {
        guard let place = session.entries.firstIndex(where: { $0.id == id }), Self.branches(session, at: session.entries[place]) else {
            throw AgentRunError.wrongSession
        }
        var next = AgentSession(worktreeId: session.worktreeId, provider: session.provider)
        next.model = session.model
        next.effort = session.effort
        next.requireApproval = session.requireApproval
        next.planning = session.planning
        next.entries = Array(session.entries[..<place])
        if next.entries.contains(where: { $0.kind == .user }), session.remoteID != nil {
            guard let found = try ClaudeBranch.find(session.entries[place], in: session, home: home), !found.parent.isEmpty else {
                throw BotRuntime.Failure(String(localized: "Claude Code 里已经找不到这条消息之前的对话。"))
            }
            next.remoteID = session.remoteID
            next.fork = found.parent
            next.claudeThreadUSD = session.claudeThreadUSD
            next.branched = true
        } else {
            next.entries = []
        }
        if !restored.isEmpty { next.entries.append(AgentEntry(.tool, AgentEntry.restored, detail: restored.joined(separator: "\n"), succeeded: true)) }
        // Not in the history until it has a message of its own.
        next.prepared = true
        try database.saveAgentSession(next)
        return next
    }

    /// Nil when Claude Code kept no earlier version for this message. Changes nothing.
    public func rewindPreview(_ session: AgentSession, to id: UUID, home: URL = FileManager.default.homeDirectoryForCurrentUser,
                              executable: String? = nil) throws -> Rewind? {
        guard let tree = try database.worktree(id: session.worktreeId), let found = try message(id, of: session, home: home) else { return nil }
        return try Self.rewind(session, to: found, directory: tree.path, dry: true, executable: executable)
    }

    /// Gives the files Claude edited since the message their earlier content. `keep` gets the present versions first.
    public func rewind(_ session: AgentSession, to id: UUID, expecting plan: Rewind, home: URL = FileManager.default.homeDirectoryForCurrentUser,
                       executable: String? = nil, keep: @Sendable (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }) throws {
        try validateIdle(session)
        guard let found = try message(id, of: session, home: home) else { throw AgentRunError.wrongSession }
        try WorkspaceManager(store: database, layout: database.layout).reserving(session.worktreeId) { tree in
            // What the user agreed to must still be what happens.
            guard try Self.rewind(session, to: found, directory: tree.path, dry: true, executable: executable) == plan else { throw GitIssue.stale }
            try Self.keepCopies(plan.files, root: tree.path, keep: keep)
            _ = try Self.rewind(session, to: found, directory: tree.path, dry: false, executable: executable)
        }
    }

    private func message(_ id: UUID, of session: AgentSession, home: URL) throws -> String? {
        guard let entry = session.entries.first(where: { $0.id == id }), Self.branches(session, at: entry), session.ownRemoteID != nil else { return nil }
        return try ClaudeBranch.find(entry, in: session, home: home)?.message
    }

    private static func rewind(_ session: AgentSession, to message: String, directory: String, dry: Bool, executable: String?) throws -> Rewind? {
        guard let id = session.ownRemoteID else { return nil }
        var request: AgentJSON = ["subtype": "rewind_files", "user_message_id": message]
        if dry { request["dry_run"] = true }
        let reply = try ClaudeControl.ask([request], directory: directory, options: ["--resume", id.uuidString.lowercased(), "--strict-mcp-config"],
                                          executable: executable, seconds: 60)[1]
        guard reply["canRewind"] as? Bool == true else {
            if dry { return nil }
            throw BotRuntime.Failure(reply["error"] as? String ?? "Claude Code could not restore the files.")
        }
        return Rewind(files: (reply["filesChanged"] as? [String] ?? []).sorted(), insertions: reply["insertions"] as? Int ?? 0, deletions: reply["deletions"] as? Int ?? 0)
    }

    /// Edits the user made to these files since then would be lost otherwise.
    private static func keepCopies(_ files: [String], root: String, keep: (URL) throws -> Void) throws {
        let manager = FileManager.default
        let present = files.filter { manager.fileExists(atPath: $0) }
        guard !present.isEmpty else { return }
        let time = DateFormatter()
        time.locale = Locale(identifier: "en_US_POSIX")
        time.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let base = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let folder = base.appendingPathComponent("Orkyn \(URL(fileURLWithPath: root).lastPathComponent) \(time.string(from: Date()))", isDirectory: true)
        defer { try? manager.removeItem(at: base) }
        let own = URL(fileURLWithPath: root).resolvingSymlinksInPath().path + "/"
        for file in present {
            let path = URL(fileURLWithPath: file).resolvingSymlinksInPath().path
            let copy = folder.appendingPathComponent(path.hasPrefix(own) ? String(path.dropFirst(own.count)) : String(path.dropFirst()))
            try manager.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
            try manager.copyItem(atPath: path, toPath: copy.path)
        }
        try keep(folder)
    }
}
