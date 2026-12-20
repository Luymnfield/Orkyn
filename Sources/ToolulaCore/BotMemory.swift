import Foundation
import Darwin

/// A Bot's curated Markdown is separate from the automatic SQLite journal and from project files.
public struct BotMemory: Sendable {
    public enum Document: String, CaseIterable, Sendable {
        case soul = "SOUL.md"
        case memory = "MEMORY.md"
    }

    public enum Failure: LocalizedError {
        case unsafe, invalid, conflict
        public var errorDescription: String? {
            switch self {
            case .unsafe: return String(localized: "无法安全打开 Bot 记忆文件，请检查目录、权限和链接。")
            case .invalid: return String(localized: "每份 Bot 记忆文件须为 UTF-8 纯文本，最多 16 KB，换行格式须一致。")
            case .conflict: return String(localized: "文件已在其他位置修改。请复制草稿，重新载入后再编辑。")
            }
        }
    }

    public static let limit = 16 * 1024
    public let root: URL
    private let folder: String
    public var directory: URL { root.appendingPathComponent(folder, isDirectory: true) }

    public init(bot: BotRecord, layout: CorePathLayout = .default) {
        root = layout.root
        // Encode arbitrary imported IDs injectively even on a case-insensitive volume.
        func component(_ id: String?) -> String {
            guard let id else { return "none" }
            if !id.isEmpty && id.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 95 || $0 == 45 }) {
                return "id-" + id
            }
            return "hex-" + id.utf8.map { String(format: "%02x", $0) }.joined()
        }
        folder = ["Data", "Bots", component(bot.id), component(bot.projectId), component(bot.worktreeId)].joined(separator: "/")
    }

    /// Keep a descriptor to each parent until its child is open. Never open a checkout's SOUL.md.
    private func prepare(_ file: Document) throws {
        var dir = open(root.path, O_RDONLY | O_CLOEXEC | O_DIRECTORY)
        guard dir >= 0 else { throw Failure.unsafe }
        defer { close(dir) }
        for part in folder.split(separator: "/") {
            let name = String(part)
            guard mkdirat(dir, name, 0o700) == 0 || errno == EEXIST else { throw Failure.unsafe }
            let next = openat(dir, name, O_DIRECTORY | O_NOFOLLOW | O_RDONLY | O_CLOEXEC)
            guard next >= 0 else { throw Failure.unsafe }
            close(dir)
            dir = next
        }
        let name = file.rawValue
        let fd = openat(dir, name, O_CREAT | O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure.unsafe }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_nlink == 1 else { throw Failure.unsafe }
        guard info.st_size <= Self.limit else { throw Failure.invalid }
    }

    public func read(_ file: Document) throws -> WorktreeEdit {
        try prepare(file)
        do {
            let snapshot = try WorktreeEdit(root: root, path: folder + "/" + file.rawValue)
            guard snapshot.editable, snapshot.text.utf8.count <= Self.limit else { throw Failure.invalid }
            return snapshot
        } catch is WorktreeFiles.ReadError { throw Failure.invalid }
        catch let failure as Failure { throw failure }
        catch { throw Failure.unsafe }
    }

    @discardableResult
    public func save(_ file: Document, text: String, replacing previous: WorktreeEdit) throws -> WorktreeEdit {
        guard previous.root == root, previous.path == folder + "/" + file.rawValue else { throw Failure.unsafe }
        guard !text.utf8.contains(0), text.utf8.count <= Self.limit else { throw Failure.invalid }
        do { return try previous.saving(text, limit: Self.limit) }
        catch WorktreeEdit.Failure.changed { throw Failure.conflict }
        catch WorktreeFiles.ReadError.tooLarge { throw Failure.invalid }
    }

    public func context() throws -> String {
        try Document.allCases.compactMap { file -> String? in
            let text = try read(file).text.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : "## \(file.rawValue)\n\(text)"
        }.joined(separator: "\n\n")
    }
}

extension ToolulaDatabase {
    /// A retry must not carry a frozen prompt to a newly bound checkout.
    public func matchesMemoryScope(run: String, bot: BotRecord) throws -> Bool {
        try db.query("""
            SELECT 1 FROM bot_memory_runs m JOIN bot_runs r ON r.id=m.run_id
            WHERE m.run_id=? AND r.bot_id=? AND m.project_id IS ? AND m.worktree_id IS ?
            """, [.text(run), .text(bot.id), bot.projectId.map(SQLValue.text) ?? .null,
                  bot.worktreeId.map(SQLValue.text) ?? .null]).first != nil
    }

    /// Keep the latest preferences if the user edits a Bot while a run finishes.
    public func appendBotJournal(botID: String, run: String, entry: String) throws {
        guard let bot = try getBot(selector: botID), try matchesMemoryScope(run: run, bot: bot) else { return }
        let line = entry.components(separatedBy: .newlines).joined(separator: " ")
        let journal = (bot.memoryJournal.split(separator: "\n").map(String.init) + [line]).suffix(12).joined(separator: "\n")
        try db.run("UPDATE bots SET memory_journal=?,updated_at=? WHERE id=?",
                   [.text(journal), .double(Date().timeIntervalSince1970), .text(botID)])
    }
}
