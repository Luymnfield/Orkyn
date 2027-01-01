import Foundation

/// A read-only reference, never a resumable CLI session. Resolve only files discovered by the importer.
public struct LocalChild: Identifiable, Equatable, Sendable {
    enum Source: Sendable { case claude, worker, codex }
    let file: URL
    let source: Source
    public let title: String
    public var id: String { file.path }

    public func read() throws -> [AgentEntry] {
        guard Self.regular(file) else { throw CocoaError(.fileReadNoPermission) }
        switch source {
        case .codex: return try CodexSessionImport.entries(from: file)
        case .claude, .worker: return try ClaudeSessionImport.entries(from: file, worker: source == .worker)
        }
    }

    static func regular(_ url: URL) -> Bool {
        guard let v = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { return false }
        return v.isRegularFile == true && v.isSymbolicLink != true
    }

    static func metadata(_ url: URL) -> AgentJSON? {
        guard regular(url), let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size <= 2_000_000, let data = try? Data(contentsOf: url) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? AgentJSON
    }

    static func workers(_ session: ExternalAgentSession) -> [Self] {
        let base = session.file.deletingPathExtension()
        let dir = base.appendingPathComponent("subagents")
        guard dir.resolvingSymlinksInPath().path == session.file.deletingLastPathComponent().resolvingSymlinksInPath()
            .appendingPathComponent(base.lastPathComponent).appendingPathComponent("subagents").path else { return [] }
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "jsonl" && $0.lastPathComponent.hasPrefix("agent-") && regular($0) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }.map { file in
                let base = file.deletingPathExtension()
                let description = metadata(base.appendingPathExtension("meta.json"))?["description"] as? String
                return LocalChild(file: file, source: .worker, title: ExternalSessions.title(description ?? base.lastPathComponent))
            }
    }

    /// Desktop session IDs and CLI IDs are distinct. Map them within one account at a time.
    static func link(_ sessions: inout [ExternalAgentSession], transcripts: [UUID: URL], desktop: URL) {
        struct Record { let id: UUID, parent: String?, title: String? }
        let fm = FileManager.default
        func children(_ dir: URL) -> [URL] {
            ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isSymbolicLinkKey])) ?? [])
                .filter { (try? $0.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false }
        }
        var indices: [UUID: Int] = [:]
        for i in sessions.indices {
            indices[sessions[i].id] = i
            sessions[i].children = workers(sessions[i])
        }
        for account in children(desktop).flatMap(children) {
            var records: [String: Record] = [:]
            for file in children(account) where (file.lastPathComponent.hasPrefix("local-") || file.lastPathComponent.hasPrefix("local_")) && file.pathExtension == "json" {
                guard let object = metadata(file), let key = object["sessionId"] as? String,
                      let raw = object["cliSessionId"] as? String, let id = UUID(uuidString: raw) else { continue }
                let parent = (object["spawnedFrom"] as? AgentJSON)?["sessionId"] as? String ?? object["forkedFromSessionId"] as? String
                records[key] = Record(id: id, parent: parent, title: object["title"] as? String)
            }
            for record in records.values {
                guard let key = record.parent, let parent = records[key], let i = indices[parent.id],
                      let child = transcripts[record.id], record.id != parent.id else { continue }
                let fallback = indices[record.id].map { sessions[$0].title } ?? child.deletingPathExtension().lastPathComponent
                guard !sessions[i].children.contains(where: { $0.file == child }) else { continue }
                sessions[i].children.append(Self(file: child, source: .claude,
                                                title: ExternalSessions.title(record.title ?? fallback)))
            }
        }
        for i in sessions.indices { sessions[i].children.sort { $0.title < $1.title } }
    }
}
