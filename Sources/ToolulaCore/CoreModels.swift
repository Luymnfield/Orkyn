import Foundation

/// Kind of registered project root.
public enum ProjectKind: String, Codable, Sendable, CaseIterable {
    case git
    case folder
}

/// Lifecycle state of an Orca-style workspace/worktree.
public enum WorkspaceStatus: String, Codable, Sendable, CaseIterable {
    case idle
    case working
    case inReview = "in-review"
    case blocked
    case done
}

/// External review or issue reference attached to a worktree.
public struct LinkedReference: Codable, Sendable, Hashable {
    public var kind: String
    public var identifier: String
    public var url: String?

    public init(kind: String, identifier: String, url: String? = nil) {
        self.kind = kind
        self.identifier = identifier
        self.url = url
    }
}

/// Registered repository or native folder workspace.
public struct ProjectRecord: Codable, Sendable, Identifiable, Hashable {
    public var id: String
    public var name: String
    public var rootPath: String
    public var kind: ProjectKind
    public var defaultBaseRef: String?
    public var worktreeBasePath: String?
    public var hidden: Bool
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: String = "proj_" + UUID().uuidString.prefix(8).lowercased(),
        name: String,
        rootPath: String,
        kind: ProjectKind,
        defaultBaseRef: String? = nil,
        worktreeBasePath: String? = nil,
        hidden: Bool = false,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.rootPath = rootPath
        self.kind = kind
        self.defaultBaseRef = defaultBaseRef
        self.worktreeBasePath = worktreeBasePath
        self.hidden = hidden
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

/// Tracked checkout or folder workspace unit within a project.
public struct WorktreeRecord: Codable, Sendable, Identifiable, Hashable {
    /// Canonical two-part ID matching Orca semantics: `<projectId>::<path>`.
    public var id: String
    public var projectId: String
    public var name: String
    public var displayName: String?
    public var path: String
    public var branch: String?
    public var baseRef: String?
    public var parentWorktreeId: String?
    public var status: WorkspaceStatus
    public var comment: String?
    public var unread: Bool
    public var linkedRefs: [LinkedReference]
    public var isMain: Bool
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        projectId: String,
        name: String,
        displayName: String? = nil,
        path: String,
        branch: String? = nil,
        baseRef: String? = nil,
        parentWorktreeId: String? = nil,
        status: WorkspaceStatus = .idle,
        comment: String? = nil,
        unread: Bool = false,
        linkedRefs: [LinkedReference] = [],
        isMain: Bool = false,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        let normalizedPath = URL(fileURLWithPath: path).standardizedFileURL.path
        self.id = "\(projectId)::\(normalizedPath)"
        self.projectId = projectId
        self.name = name
        self.displayName = displayName
        self.path = normalizedPath
        self.branch = branch
        self.baseRef = baseRef
        self.parentWorktreeId = parentWorktreeId
        self.status = status
        self.comment = comment
        self.unread = unread
        self.linkedRefs = linkedRefs
        self.isMain = isMain
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

/// Lightweight conversation metadata indexed in SQLite.
public struct ConversationIndexRecord: Codable, Sendable, Identifiable, Hashable {
    public var id: UUID
    public var title: String
    public var model: String
    public var worktreeId: String?
    public var workDir: String
    public var messageCount: Int
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID,
        title: String,
        model: String,
        worktreeId: String? = nil,
        workDir: String,
        messageCount: Int,
        createdAt: Date,
        updatedAt: Date
    ) {
        self.id = id
        self.title = title
        self.model = model
        self.worktreeId = worktreeId
        self.workDir = workDir
        self.messageCount = messageCount
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

/// Indexed message row used for full-text search.
public struct IndexedMessage: Codable, Sendable, Hashable {
    public var id: UUID
    public var conversationId: UUID
    public var seq: Int
    public var role: String
    public var text: String
    public var reasoning: String
    public var toolName: String?

    public init(
        id: UUID,
        conversationId: UUID,
        seq: Int,
        role: String,
        text: String,
        reasoning: String = "",
        toolName: String? = nil
    ) {
        self.id = id
        self.conversationId = conversationId
        self.seq = seq
        self.role = role
        self.text = text
        self.reasoning = reasoning
        self.toolName = toolName
    }
}

/// Full-text search match across conversations and messages.
public struct SearchHit: Codable, Sendable, Hashable {
    public var conversationId: UUID
    public var conversationTitle: String
    public var worktreeId: String?
    public var workDir: String
    public var messageId: UUID
    public var role: String
    public var snippet: String
    public var updatedAt: Date

    public init(
        conversationId: UUID,
        conversationTitle: String,
        worktreeId: String?,
        workDir: String,
        messageId: UUID,
        role: String,
        snippet: String,
        updatedAt: Date
    ) {
        self.conversationId = conversationId
        self.conversationTitle = conversationTitle
        self.worktreeId = worktreeId
        self.workDir = workDir
        self.messageId = messageId
        self.role = role
        self.snippet = snippet
        self.updatedAt = updatedAt
    }
}

/// Long-term memory entry stored in SQLite (compatible with legacy `memory.json`).
public struct MemoryRecord: Codable, Sendable, Identifiable, Hashable {
    public var id: UUID
    public var text: String
    public var createdAt: Date

    public var shortId: String { String(id.uuidString.prefix(6)).lowercased() }

    public init(id: UUID = UUID(), text: String, createdAt: Date = Date()) {
        self.id = id
        self.text = text
        self.createdAt = createdAt
    }
}

/// Changed file entry reported by git status inside a worktree.
public struct ChangedFile: Codable, Sendable, Hashable {
    public var status: String
    public var path: String

    public init(status: String, path: String) {
        self.status = status
        self.path = path
    }
}

/// Summary returned by `toolula status` and legacy import.
public struct CoreStatusReport: Codable, Sendable, Hashable {
    public var rootPath: String
    public var databasePath: String
    public var projectCount: Int
    public var worktreeCount: Int
    public var conversationCount: Int
    public var messageCount: Int
    public var memoryCount: Int

    public init(
        rootPath: String,
        databasePath: String,
        projectCount: Int,
        worktreeCount: Int,
        conversationCount: Int,
        messageCount: Int,
        memoryCount: Int
    ) {
        self.rootPath = rootPath
        self.databasePath = databasePath
        self.projectCount = projectCount
        self.worktreeCount = worktreeCount
        self.conversationCount = conversationCount
        self.messageCount = messageCount
        self.memoryCount = memoryCount
    }
}
