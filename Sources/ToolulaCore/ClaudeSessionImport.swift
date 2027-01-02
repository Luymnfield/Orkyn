import Foundation

/// A CLI conversation started outside Orkyn: Claude Code under `~/.claude/projects`, Codex under `CODEX_HOME/sessions`.
public struct ExternalAgentSession: Identifiable, Equatable, Sendable {
    public let id: UUID
    public var provider: NativeAgent = .claude
    /// The Codex identity whose home holds the thread.
    public var codexProfile: String?
    public let title: String
    public let updatedAt: Date
    public let file: URL
    /// Imported before. Opening it again reads turns added in a terminal since then.
    public let imported: Bool
    /// The folder the CLI was launched in.
    public var directory = ""
    public var children: [LocalChild] = []
}

/// Reads Claude Code's local transcripts. Orkyn never writes to them; `claude --resume` keeps ownership.
public struct ClaudeSessionImport: Sendable {
    public static let entryLimit = 400
    private let projects: URL

    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        projects = home.appendingPathComponent(".claude/projects", isDirectory: true)
    }

    /// Claude Code stores each launch folder under a name with every non-alphanumeric character replaced by `-`.
    static func folderNames(for path: String) -> Set<String> {
        func keep(_ value: UInt32) -> Bool { (48...57).contains(value) || (65...90).contains(value) || (97...122).contains(value) }
        let byCharacter = String(path.map { c in c.unicodeScalars.count == 1 && keep(c.unicodeScalars.first!.value) ? c : "-" })
        let byScalar = String(path.unicodeScalars.map { keep($0.value) ? Character($0) : "-" })
        let byUnit = String(path.utf16.map { keep(UInt32($0)) ? Character(Unicode.Scalar(UInt8($0))) : "-" })
        return [byCharacter, byScalar, byUnit]
    }

    /// Sessions launched in `directory` or a folder inside it, newest first. Only the head and tail of each file are read.
    public func sessions(in directory: String, store: ToolulaDatabase? = nil) -> [ExternalAgentSession] {
        let target = URL(fileURLWithPath: directory).standardizedFileURL.path
        let names = Self.folderNames(for: target)
        // Subfolders encode as the parent's name plus `-…`. The recorded cwd decides.
        return scan(store: store) { folder in names.contains { folder == $0 || folder.hasPrefix($0 + "-") } }
            .filter { ExternalSessions.contains(target, $0.directory) }
    }

    /// Every session on this Mac, newest first.
    public func allSessions(store: ToolulaDatabase? = nil) -> [ExternalAgentSession] {
        scan(store: store) { _ in true }
    }

    private func scan(store: ToolulaDatabase?, folders include: (String) -> Bool) -> [ExternalAgentSession] {
        let fm = FileManager.default
        let folders = ((try? fm.contentsOfDirectory(atPath: projects.path)) ?? []).filter(include)
        let imported = (try? store.map { try Self.importedIDs($0) }) ?? []
        let started = (try? store.map { try Self.startedIDs($0) }) ?? []
        var found: [ExternalAgentSession] = []
        var transcripts: [UUID: URL] = [:]
        for folder in folders {
            let dir = projects.appendingPathComponent(folder, isDirectory: true)
            let files = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey, .isSymbolicLinkKey])) ?? []
            for file in files where file.pathExtension == "jsonl" {
                guard let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent),
                      let values = try? file.resourceValues(forKeys: [.contentModificationDateKey, .isSymbolicLinkKey]),
                      values.isSymbolicLink != true, !started.contains(id), LocalChild.regular(file) else { continue }
                transcripts[id] = file
                guard
                      let head = Self.peek(file, from: .head), let cwd = head.cwd, let prompt = head.prompt
                else { continue }
                let title = Self.peek(file, from: .tail)?.title ?? head.title ?? prompt
                found.append(ExternalAgentSession(id: id, title: ExternalSessions.title(title),
                                                   updatedAt: values.contentModificationDate ?? .distantPast,
                                                   file: file, imported: imported.contains(id), directory: cwd))
            }
        }
        LocalChild.link(&found, transcripts: transcripts, desktop: projects.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Library/Application Support/Claude/claude-code-sessions"))
        return found.sorted { $0.updatedAt > $1.updatedAt }
    }

    /// Imported conversations reuse the Claude session ID as their Orkyn ID.
    static func importedIDs(_ store: ToolulaDatabase, provider: NativeAgent = .claude) throws -> Set<UUID> {
        Set(try store.db.query("""
            SELECT id FROM agent_sessions WHERE provider=? AND upper(id)=upper(json_extract(transcript,'$.remoteID'))
            """, [.text(provider.rawValue)]).compactMap { $0.string("id").flatMap(UUID.init(uuidString:)) })
    }

    /// Claude sessions started from Orkyn. They already appear in its history.
    static func startedIDs(_ store: ToolulaDatabase, provider: NativeAgent = .claude) throws -> Set<UUID> {
        Set(try store.db.query("""
            SELECT json_extract(transcript,'$.remoteID') AS rid FROM agent_sessions
            WHERE provider=? AND json_extract(transcript,'$.remoteID') IS NOT NULL
              AND upper(id)!=upper(json_extract(transcript,'$.remoteID'))
            """, [.text(provider.rawValue)]).compactMap { $0.string("rid").flatMap(UUID.init(uuidString:)) })
    }

    /// Shared by every importer. The Orkyn ID equals the CLI session ID, so importing again refreshes.
    static func save(_ external: ExternalAgentSession, entries: [AgentEntry], worktree: WorktreeRecord,
                     into store: ToolulaDatabase) throws -> AgentSession {
        if let existing = try store.agentSession(id: external.id, worktreeId: worktree.id) {
            guard !existing.busy, existing.provider == external.provider else { return existing }
            let kept = existing.entries.filter { $0.kind != .failure && $0.kind != .interrupted && $0.kind != .terminal }.count
            guard entries.count >= kept else { return existing }
            // Nothing new. Saving would only make an open conversation draw everything again.
            guard !existing.entries.elementsEqual(entries, by: { $0.kind == $1.kind && $0.text == $1.text && $0.detail == $1.detail && $0.succeeded == $1.succeeded }) else { return existing }
            var refreshed = existing
            refreshed.entries = entries
            try store.saveAgentSession(refreshed)
            return refreshed
        }
        guard !(try startedIDs(store, provider: external.provider)).contains(external.id),
              try store.db.query("SELECT 1 FROM agent_sessions WHERE upper(id)=upper(?)", [.text(external.id.uuidString)]).isEmpty else {
            throw BotRuntime.Failure(String(localized: "这个会话已在 Orkyn 中打开过，请从编程会话历史继续。"))
        }
        var session = AgentSession(id: external.id, worktreeId: worktree.id, provider: external.provider)
        session.remoteID = external.id
        session.codexProfile = external.codexProfile
        session.entries = entries
        try store.saveAgentSession(session)
        return session
    }

    /// Clips long transcripts, keeping the original request.
    static func bounded(_ entries: [AgentEntry], limit: Int = entryLimit) -> [AgentEntry] {
        guard entries.count > limit else { return entries }
        var kept = Array(entries.suffix(limit - 2))
        if let first = entries.first(where: { $0.kind == .user }), !kept.contains(where: { $0.id == first.id }) {
            kept.insert(contentsOf: [first, AgentEntry(.interrupted, detail: "omitted")], at: 0)
        }
        return kept
    }

    /// Import or refresh the conversation. The Orkyn ID equals the Claude session ID, so this is idempotent.
    @discardableResult
    public func importSession(_ external: ExternalAgentSession, worktree: WorktreeRecord, into store: ToolulaDatabase) throws -> AgentSession {
        try Self.save(external, entries: try Self.entries(from: external.file), worktree: worktree, into: store)
    }

    // MARK: - Parsing

    private enum Edge { case head, tail }
    private struct Peek: Sendable { var cwd: String?; var prompt: String?; var title: String? }

    private static let heads = FileMemo<Peek>(), tails = FileMemo<Peek>()

    private static func peek(_ file: URL, from edge: Edge) -> Peek? {
        (edge == .head ? heads : tails).value(file) { read(file, from: edge) }
    }

    private static func read(_ file: URL, from edge: Edge, bytes: UInt64 = 256 * 1024) -> Peek? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        if edge == .tail, let size = try? handle.seekToEnd(), size > bytes { try? handle.seek(toOffset: size - bytes) }
        else { try? handle.seek(toOffset: 0) }
        guard let data = try? handle.read(upToCount: Int(bytes)) else { return nil }
        var lines = data.split(separator: 10)
        if edge == .tail { lines = Array(lines.dropFirst().reversed()) }   // The first slice may be partial.
        var peek = Peek()
        for line in lines {
            guard let json = try? JSONSerialization.jsonObject(with: Data(line)) as? AgentJSON else { continue }
            if peek.title == nil, json["type"] as? String == "ai-title" { peek.title = text(json["aiTitle"]) }
            if peek.title == nil, json["type"] as? String == "summary" { peek.title = text(json["summary"]) }
            if edge == .tail { if peek.title != nil { break } else { continue } }
            if peek.cwd == nil, let cwd = json["cwd"] as? String { peek.cwd = URL(fileURLWithPath: cwd).standardizedFileURL.path }
            if peek.prompt == nil, json["type"] as? String == "user", let prompt = userText(json) { peek.prompt = prompt }
            if peek.cwd != nil && peek.prompt != nil && peek.title != nil { break }
        }
        return peek
    }

    private static func text(_ value: Any?) -> String? {
        guard let value = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }

    private static func visible(_ json: AgentJSON) -> Bool {
        json["isSidechain"] as? Bool != true && json["isMeta"] as? Bool != true && json["isCompactSummary"] as? Bool != true
    }

    /// Typed prompts only. Tool results, slash-command wrappers and injected context are skipped.
    static func userText(_ json: AgentJSON) -> String? {
        guard visible(json), let message = json["message"] as? AgentJSON else { return nil }
        let raw: String?
        if let content = message["content"] as? String { raw = content }
        else if let blocks = message["content"] as? [AgentJSON] {
            let texts = blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
            raw = texts.isEmpty ? nil : texts.joined(separator: "\n")
        } else { raw = nil }
        guard let value = text(raw) else { return nil }
        for prefix in ["<command-", "<local-command", "<system-reminder>", "Caveat: ", "[Request interrupted"] where value.hasPrefix(prefix) {
            return nil
        }
        return value
    }

    static func entries(from file: URL, worker: Bool = false) throws -> [AgentEntry] {
        try TranscriptFile.latest(file, limit: entryLimit) { parser(worker: worker) }
    }

    static func parser(worker: Bool = false) -> TranscriptFile.Parser {
        var entries: [AgentEntry] = []
        var tools: [String: UUID] = [:]
        var lastMessage: String?
        func handle(_ line: Data) {
            guard var json = try? JSONSerialization.jsonObject(with: line) as? AgentJSON else { return }
            if worker { json.removeValue(forKey: "isSidechain") }
            guard visible(json),
                  let message = json["message"] as? AgentJSON else { return }
            switch json["type"] as? String {
            case "user":
                if let blocks = message["content"] as? [AgentJSON] {
                    for block in blocks where block["type"] as? String == "tool_result" {
                        guard let ref = block["tool_use_id"] as? String, let id = tools[ref],
                              let index = entries.lastIndex(where: { $0.id == id }) else { continue }
                        entries[index].succeeded = block["is_error"] as? Bool != true
                    }
                }
                if let prompt = userText(json) { entries.append(AgentEntry(.user, String(prompt.prefix(20_000)))) }
                lastMessage = nil
            case "assistant":
                let messageID = message["id"] as? String
                for block in message["content"] as? [AgentJSON] ?? [] {
                    switch block["type"] as? String {
                    case "text":
                        guard let value = text(block["text"]) else { continue }
                        if let messageID, messageID == lastMessage, entries.last?.kind == .assistant {
                            entries[entries.count - 1].text += "\n\n" + value
                        } else { entries.append(AgentEntry(.assistant, String(value.prefix(20_000)))) }
                    case "tool_use":
                        let input = block["input"] as? AgentJSON ?? [:]
                        let detail = ["command", "file_path", "path", "pattern", "url", "description"]
                            .compactMap { text(input[$0]) }.first ?? ""
                        let entry = AgentEntry(.tool, String((block["name"] as? String ?? "Tool").prefix(512)),
                                               detail: String(detail.prefix(4096)))
                        if let ref = block["id"] as? String { tools[ref] = entry.id }
                        entries.append(entry)
                    default: continue
                    }
                    lastMessage = messageID
                }
            default: return
            }
        }
        return (handle, { entries })
    }
}
