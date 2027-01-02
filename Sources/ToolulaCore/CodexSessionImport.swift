import Foundation

/// Reads Codex rollouts from the system login and every registered identity. Orkyn never writes to them.
public struct CodexSessionImport: Sendable {
    /// Only the newest rollouts per home are considered, so a large history stays cheap to list.
    public static let scanLimit = 400
    private let profiles: BotProfiles

    public init(profiles: BotProfiles = BotProfiles()) { self.profiles = profiles }

    private var homes: [(String, URL)] {
        (["default"] + profiles.names()).compactMap { name in (try? profiles.home(for: name)).map { (name, $0) } }
    }

    /// Threads started in `directory` or a folder inside it, newest first.
    public func sessions(in directory: String, store: ToolulaDatabase? = nil) -> [ExternalAgentSession] {
        let target = URL(fileURLWithPath: directory).standardizedFileURL.path
        return allSessions(store: store).filter { ExternalSessions.contains(target, $0.directory) }
    }

    /// Recent threads from every home, newest first.
    public func allSessions(store: ToolulaDatabase? = nil) -> [ExternalAgentSession] {
        let imported = (try? store.map { try ClaudeSessionImport.importedIDs($0, provider: .codex) }) ?? []
        let started = (try? store.map { try ClaudeSessionImport.startedIDs($0, provider: .codex) }) ?? []
        var found: [UUID: ExternalAgentSession] = [:]
        for (name, home) in homes {
            var children: [UUID: [LocalChild]] = [:]
            for (file, modified) in CodexRollouts.files(in: home).sorted(by: { $0.1 > $1.1 }).prefix(Self.scanLimit) {
                guard let head = Self.head(file), let cwd = head.cwd, let id = head.id ?? CodexRollouts.thread(file),
                      !started.contains(id), let title = head.prompt else { continue }
                if let parent = head.parent {
                    if parent != id { children[parent, default: []].append(LocalChild(file: file, source: .codex, title: ExternalSessions.title(title))) }
                    continue
                }
                // The same thread can exist in two homes after a switch. Keep the newest copy.
                if let existing = found[id], existing.updatedAt >= modified { continue }
                found[id] = ExternalAgentSession(id: id, provider: .codex, codexProfile: name,
                                                 title: ExternalSessions.title(title),
                                                 updatedAt: modified, file: file, imported: imported.contains(id), directory: cwd)
            }
            for (id, items) in children where found[id]?.codexProfile == name { found[id]?.children = items }
        }
        return found.values.sorted { $0.updatedAt > $1.updatedAt }
    }

    @discardableResult
    public func importSession(_ external: ExternalAgentSession, worktree: WorktreeRecord, into store: ToolulaDatabase) throws -> AgentSession {
        var session = try ClaudeSessionImport.save(external, entries: try Self.entries(from: external.file), worktree: worktree, into: store)
        // A later import from another identity's home moves the thread there.
        if session.codexProfile != external.codexProfile, !session.busy {
            session.codexProfile = external.codexProfile
            try store.saveAgentSession(session)
        }
        return session
    }

    // MARK: - Parsing

    private struct Head { var parent: UUID?; var id: UUID?; var cwd: String?; var prompt: String? }

    private static func head(_ file: URL, bytes: Int = 512 * 1024) -> Head? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: bytes) else { return nil }
        var head = Head()
        for line in data.split(separator: 10) {
            guard let json = try? JSONSerialization.jsonObject(with: Data(line)) as? AgentJSON,
                  let payload = json["payload"] as? AgentJSON else { continue }
            if json["type"] as? String == "session_meta" {
                head.id = (payload["id"] as? String).flatMap(UUID.init(uuidString:))
                head.cwd = (payload["cwd"] as? String).map { URL(fileURLWithPath: $0).standardizedFileURL.path }
                // Subagent threads are part of their parent conversation.
                let sub = (payload["source"] as? AgentJSON)?["subagent"] as? AgentJSON
                let spawn = sub?["thread_spawn"] as? AgentJSON
                let raw = payload["parent_thread_id"] as? String ?? spawn?["parent_thread_id"] as? String
                if payload["thread_source"] as? String == "subagent" || raw != nil || sub != nil {
                    guard let raw, let parent = UUID(uuidString: raw) else { return nil }
                    head.parent = parent
                }
            }
            if head.prompt == nil, let prompt = userPrompt(json) { head.prompt = prompt }
            if head.cwd != nil && head.prompt != nil { break }
        }
        return head
    }

    private static func text(_ value: Any?) -> String? {
        guard let value = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }

    private static func joined(_ content: Any?) -> String? {
        guard let blocks = content as? [AgentJSON] else { return text(content) }
        return text(blocks.compactMap { $0["text"] as? String }.joined(separator: "\n"))
    }

    /// Typed prompts only, in both the item and the older event format.
    static func userPrompt(_ json: AgentJSON) -> String? {
        guard let payload = json["payload"] as? AgentJSON else { return nil }
        let value: String?
        switch payload["type"] as? String {
        case "item_completed":
            guard let item = payload["item"] as? AgentJSON, item["type"] as? String == "UserMessage" else { return nil }
            value = joined(item["content"])
        case "user_message": value = text(payload["message"])
        default: return nil
        }
        guard let value, !value.hasPrefix("<environment_context>"), !value.hasPrefix("<user_instructions>") else { return nil }
        return value
    }

    static func entries(from file: URL) throws -> [AgentEntry] {
        let reader = try FileHandle(forReadingFrom: file)
        defer { try? reader.close() }
        var items: [AgentEntry] = [], events: [AgentEntry] = []
        var usesItems = false
        func handle(_ line: Data) {
            guard let json = try? JSONSerialization.jsonObject(with: line) as? AgentJSON,
                  let payload = json["payload"] as? AgentJSON else { return }
            if let prompt = userPrompt(json) {
                let entry = AgentEntry(.user, String(prompt.prefix(20_000)))
                if payload["type"] as? String == "item_completed" { items.append(entry) } else { events.append(entry) }
            }
            switch payload["type"] as? String {
            case "item_completed":
                usesItems = true
                guard let item = payload["item"] as? AgentJSON else { return }
                switch item["type"] as? String {
                case "AgentMessage":
                    if let value = joined(item["content"]) { items.append(AgentEntry(.assistant, String(value.prefix(20_000)))) }
                case "CommandExecution":
                    let command = (item["command"] as? [String])?.last ?? text(item["command"]) ?? ""
                    let code = item["exit_code"] as? Int ?? item["exitCode"] as? Int
                    items.append(AgentEntry(.tool, "command", detail: String(command.prefix(4096)),
                                            succeeded: code.map { $0 == 0 } ?? (item["status"] as? String).map { $0 != "failed" }))
                case "FileChange":
                    let paths = ((item["changes"] as? AgentJSON)?.keys).map { Array($0).sorted() } ?? []
                    for path in paths.prefix(20) { items.append(AgentEntry(.tool, "fileChange", detail: path, succeeded: true)) }
                case "McpToolCall":
                    items.append(AgentEntry(.tool, String((text(item["tool"]) ?? "tool").prefix(512)),
                                            succeeded: (item["status"] as? String).map { $0 != "failed" }))
                default: return
                }
            case "agent_message":
                if let value = text(payload["message"]) { events.append(AgentEntry(.assistant, String(value.prefix(20_000)))) }
            case "exec_command_begin":
                let command = (payload["command"] as? [String])?.last ?? ""
                events.append(AgentEntry(.tool, "command", detail: String(command.prefix(4096))))
            default: return
            }
        }
        var pending = Data()
        while let chunk = try reader.read(upToCount: 1 << 20), !chunk.isEmpty {
            pending.append(chunk)
            while let newline = pending.firstIndex(of: 10) {
                let line = pending[pending.startIndex..<newline]
                if line.count <= 16 * 1024 * 1024 { handle(Data(line)) }
                pending.removeSubrange(pending.startIndex...newline)
            }
            if pending.count > 16 * 1024 * 1024 { pending.removeAll() }
        }
        if !pending.isEmpty { handle(pending) }
        return ClaudeSessionImport.bounded(usesItems ? items : events)
    }
}

/// Conversations started outside Orkyn, for every CLI that keeps local transcripts.
public enum ExternalSessions {
    /// A one-line title without tool-injected wrappers such as `<system-reminder>…</system-reminder>` or `[Context …]`.
    static func title(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let end = text.range(of: "[End of prior conversation context.", options: .backwards),
           let bracket = text[end.upperBound...].firstIndex(of: "]") {
            text = String(text[text.index(after: bracket)...])
        }
        // A pasted block can follow an attachment marker or appear in the middle of a request.
        if text.contains("<pasted_content") {
            text = text.replacingOccurrences(of: #"(?s)<pasted_content\b[^>]*?/>|<pasted_content\b.*?(?:</pasted_content>|$)"#, with: " ", options: .regularExpression)
        }
        while let open = text.range(of: #"^\s*<([A-Za-z_-]+)[^>]*>"#, options: .regularExpression) {
            let tag = String(text[open].drop { $0 != "<" }.dropFirst().prefix { $0.isLetter || $0 == "_" || $0 == "-" })
            guard let close = text.range(of: "</\(tag)>", range: open.upperBound..<text.endIndex) else { break }
            text.removeSubrange(text.startIndex..<close.upperBound)
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasPrefix("["), let end = text.firstIndex(of: "]"), text.distance(from: text.startIndex, to: end) < 200 {
            let rest = text[text.index(after: end)...].trimmingCharacters(in: .whitespacesAndNewlines)
            if rest.isEmpty { break }
            text = rest
        }
        if text.hasPrefix("Background (from the session that started this one):") {
            let lines = text.split(whereSeparator: \.isNewline).dropFirst()
            if let request = lines.first(where: { $0.hasPrefix("[user] ") || $0.hasPrefix("User: ") }) ?? lines.first {
                text = String(request).replacingOccurrences(of: #"^(?:\[user\]|User:)\s*"#, with: "", options: .regularExpression)
            }
        }
        var fallback: String?
        for line in text.split(whereSeparator: \.isNewline) {
            // Keep macOS attachment paths together while looking for text after them.
            var value = String(line)
            if value.contains("/Library/Application Support/") {
                value = value.replacingOccurrences(of: "/Library/Application Support/", with: "/Library/Application%20Support/")
            }
            // Links in prose often have no space before them, especially in Chinese.
            if value.contains("://") {
                value = value.replacingOccurrences(of: #"(?<=\S)https?://(?:[^/\s@]+@)?([^/\s?#，。]+)[^\s，。]*"#,
                                                   with: "$1", options: .regularExpression)
            }
            var words: [String] = []
            for part in value.split(whereSeparator: \.isWhitespace) {
                let token = String(part)
                let short: String
                if token.hasPrefix("https://") || token.hasPrefix("http://"),
                   let host = URL(string: token)?.host {
                    short = host
                } else if token.hasPrefix("~/") || token.hasPrefix("./") || token.hasPrefix("file:///")
                            || (token.hasPrefix("/") && token.dropFirst().contains("/")) {
                    short = (token as NSString).lastPathComponent
                } else {
                    words.append(token)
                    if words.count >= 80 { break }
                    continue
                }
                if words.isEmpty { fallback = fallback ?? short }
                else { words.append(short) }
            }
            if !words.isEmpty { return String(words.joined(separator: " ").prefix(80)) }
        }
        return String((fallback ?? String(localized: "新会话")).prefix(80))
    }

    /// `folder` is `path` or one of its parents. The home folder and `/` only hold sessions launched directly in them.
    static func contains(_ folder: String, _ path: String) -> Bool {
        if path == folder { return true }
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        return folder != "/" && folder != home && path.hasPrefix(folder + "/")
    }

    /// Every local Claude Code session and recent Codex thread, newest first.
    public static func all(store: ToolulaDatabase?, layout: CorePathLayout = .default,
                           claude: ClaudeSessionImport = ClaudeSessionImport()) -> [ExternalAgentSession] {
        (claude.allSessions(store: store) + CodexSessionImport(profiles: BotProfiles(layout: layout)).allSessions(store: store))
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    /// The most specific of `folders` (standardized) that contains `directory`.
    public static func owner(of directory: String, among folders: Set<String>) -> String? {
        folders.filter { contains($0, directory) }.max { $0.count < $1.count }
    }

    /// Each session goes to the most specific folder that contains its launch folder.
    public static func grouped(by folders: [String], store: ToolulaDatabase?, layout: CorePathLayout = .default,
                               claude: ClaudeSessionImport = ClaudeSessionImport()) -> [String: [ExternalAgentSession]] {
        group(all(store: store, layout: layout, claude: claude), by: folders)
    }

    public static func group(_ sessions: [ExternalAgentSession], by folders: [String]) -> [String: [ExternalAgentSession]] {
        let targets = Set(folders.map { URL(fileURLWithPath: $0).standardizedFileURL.path })
        var groups: [String: [ExternalAgentSession]] = [:]
        for item in sessions {
            guard let owner = owner(of: item.directory, among: targets) else { continue }
            groups[owner, default: []].append(item)
        }
        return groups.mapValues { $0.sorted { $0.updatedAt > $1.updatedAt } }
    }

    /// Sessions for `directory`, leaving out those that belong to a more specific folder in `others`.
    public static func list(in directory: String, others: [String] = [], store: ToolulaDatabase?,
                            layout: CorePathLayout = .default) -> [ExternalAgentSession] {
        let target = URL(fileURLWithPath: directory).standardizedFileURL.path
        let nested = others.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
            .filter { $0 != target && contains(target, $0) }
        return (ClaudeSessionImport().sessions(in: target, store: store)
            + CodexSessionImport(profiles: BotProfiles(layout: layout)).sessions(in: target, store: store))
            .filter { item in !nested.contains { contains($0, item.directory) } }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    @discardableResult
    public static func importSession(_ item: ExternalAgentSession, worktree: WorktreeRecord, into store: ToolulaDatabase,
                                     layout: CorePathLayout = .default) throws -> AgentSession {
        switch item.provider {
        case .codex: return try CodexSessionImport(profiles: BotProfiles(layout: layout)).importSession(item, worktree: worktree, into: store)
        default: return try ClaudeSessionImport().importSession(item, worktree: worktree, into: store)
        }
    }
}
