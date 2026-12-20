import Foundation
import ToolulaCore

/// Bridges the macOS SwiftUI app (`ToolulaAI`) to the UI-independent `ToolulaCore` database and workspace manager.
@MainActor
final class CoreBridge {
    static let shared = CoreBridge()

    let layout: CorePathLayout
    let database: ToolulaDatabase?
    let workspaces: WorkspaceManager?
    private let queue = DispatchQueue(label: "toolula.core.bridge", qos: .utility)

    private init() {
        let env = ProcessInfo.processInfo.environment
        let isXCTest = env["XCTestConfigurationFilePath"] != nil
        let hasTestHome = !(env["TOOLULA_TEST_HOME"] ?? "").isEmpty
        let resolvedLayout: CorePathLayout
        if isXCTest && !hasTestHome {
            resolvedLayout = CorePathLayout(root: FileManager.default.temporaryDirectory.appendingPathComponent("toolula-xctest-\(UUID().uuidString)", isDirectory: true))
        } else {
            resolvedLayout = .default
        }
        self.layout = resolvedLayout
        let db = try? ToolulaDatabase(layout: resolvedLayout)
        self.database = db
        self.workspaces = db.map { WorkspaceManager(store: $0, layout: resolvedLayout) }
    }

    /// Indexes legacy JSON conversations and memories into SQLite + FTS5 in the background.
    func syncOnLaunch() {
        guard let db = database else { return }
        let layout = self.layout
        queue.async {
            _ = try? db.importLegacyFiles(layout: layout)
        }
    }

    /// Mirrors a saved `Conversation` into `ToolulaCore`'s SQLite + FTS5 search index.
    func indexConversations(_ conversations: [Conversation]) {
        guard let db = database else { return }
        let records: [(ConversationIndexRecord, [IndexedMessage])] = conversations.map { conv in
            let idx = ConversationIndexRecord(
                id: conv.id,
                title: conv.title,
                model: conv.model,
                worktreeId: nil,
                workDir: conv.workDir,
                messageCount: conv.messages.count,
                createdAt: conv.created,
                updatedAt: conv.updated
            )
            let msgs = conv.messages.enumerated().map { seq, m in
                IndexedMessage(
                    id: m.id,
                    conversationId: conv.id,
                    seq: seq,
                    role: m.role,
                    text: m.text,
                    reasoning: m.reasoning,
                    toolName: m.toolName
                )
            }
            return (idx, msgs)
        }
        queue.async {
            for (idx, msgs) in records {
                _ = try? db.upsertConversation(idx, messages: msgs)
            }
        }
    }

    func removeConversation(id: UUID) {
        guard let db = database else { return }
        queue.async {
            _ = try? db.deleteConversation(id: id)
        }
    }
}
