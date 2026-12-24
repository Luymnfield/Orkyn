import Foundation

/// Split orientation for workspace panes.
public enum SplitAxis: String, Codable, Sendable {
    case horizontal
    case vertical
}

/// Creative Studio mode that can be embedded as a workspace tab.
public enum StudioEmbedKind: String, Codable, Sendable, CaseIterable {
    case photo
    case image
    case video
}

/// Content kind inside a workspace tab.
public enum WorkspaceTabKind: Codable, Sendable, Hashable {
    case chat(conversationId: UUID)
    case agent(sessionId: UUID)
    case terminal(handle: String)
    case browser(pageId: String, profileId: String, url: String)
    case linear
    case github
    case diff(path: String, staged: Bool)
    case changes
    case file(path: String, line: Int?)
    case studio(StudioEmbedKind)
}

/// Single tab inside a workspace pane.
public struct WorkspaceTab: Codable, Sendable, Identifiable, Hashable {
    public var id: UUID
    public var title: String
    public var kind: WorkspaceTabKind

    public init(id: UUID = UUID(), title: String, kind: WorkspaceTabKind) {
        self.id = id
        self.title = title
        self.kind = kind
    }
}

/// Recursive split-tree layout persisted per worktree.
public indirect enum WorkspacePaneNode: Codable, Sendable, Identifiable, Hashable {
    case leaf(id: UUID, tabs: [WorkspaceTab], activeTabId: UUID?)
    case split(id: UUID, axis: SplitAxis, ratio: Double, first: WorkspacePaneNode, second: WorkspacePaneNode)

    public var id: UUID {
        switch self {
        case .leaf(let id, _, _): return id
        case .split(let id, _, _, _, _): return id
        }
    }

    public static func emptyLeaf() -> WorkspacePaneNode {
        .leaf(id: UUID(), tabs: [], activeTabId: nil)
    }

    public var firstLeafId: UUID {
        switch self {
        case .leaf(let id, _, _): return id
        case .split(_, _, _, let first, _): return first.firstLeafId
        }
    }

    public func containsLeaf(_ targetId: UUID) -> Bool {
        switch self {
        case .leaf(let id, _, _): return id == targetId
        case .split(_, _, _, let a, let b): return a.containsLeaf(targetId) || b.containsLeaf(targetId)
        }
    }

    public func updatingLeaf(_ targetId: UUID, _ transform: (UUID, [WorkspaceTab], UUID?) -> WorkspacePaneNode) -> WorkspacePaneNode {
        switch self {
        case .leaf(let id, let tabs, let active):
            return id == targetId ? transform(id, tabs, active) : self
        case .split(let id, let axis, let ratio, let first, let second):
            return .split(
                id: id,
                axis: axis,
                ratio: ratio,
                first: first.updatingLeaf(targetId, transform),
                second: second.updatingLeaf(targetId, transform)
            )
        }
    }

    public func splittingLeaf(_ targetId: UUID, axis: SplitAxis, newTab: WorkspaceTab?, newLeafId: UUID = UUID()) -> WorkspacePaneNode {
        updatingLeaf(targetId) { id, tabs, active in
            let secondLeaf = WorkspacePaneNode.leaf(
                id: newLeafId,
                tabs: newTab.map { [$0] } ?? [],
                activeTabId: newTab?.id
            )
            return .split(
                id: UUID(),
                axis: axis,
                ratio: 0.5,
                first: .leaf(id: id, tabs: tabs, activeTabId: active),
                second: secondLeaf
            )
        }
    }

    public func removingLeaf(_ targetId: UUID) -> WorkspacePaneNode? {
        switch self {
        case .leaf(let id, _, _):
            return id == targetId ? nil : self
        case .split(let id, let axis, let ratio, let first, let second):
            let newFirst = first.removingLeaf(targetId)
            let newSecond = second.removingLeaf(targetId)
            switch (newFirst, newSecond) {
            case (nil, nil): return nil
            case (let remaining?, nil): return remaining
            case (nil, let remaining?): return remaining
            case (let a?, let b?): return .split(id: id, axis: axis, ratio: ratio, first: a, second: b)
            }
        }
    }

    public func updatingSplitRatio(_ splitId: UUID, ratio: Double) -> WorkspacePaneNode {
        switch self {
        case .leaf:
            return self
        case .split(let id, let axis, let cur, let first, let second):
            let nextRatio = id == splitId ? min(0.85, max(0.15, ratio)) : cur
            return .split(
                id: id,
                axis: axis,
                ratio: nextRatio,
                first: first.updatingSplitRatio(splitId, ratio: ratio),
                second: second.updatingSplitRatio(splitId, ratio: ratio)
            )
        }
    }
}

/// User annotation saved on an embedded browser page for agent consumption.
public struct BrowserAnnotation: Codable, Sendable, Identifiable, Hashable {
    public var id: UUID
    public var pageId: String
    public var url: String
    public var note: String
    public var selector: String?
    public var sent: Bool
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        pageId: String,
        url: String,
        note: String,
        selector: String? = nil,
        sent: Bool = false,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.pageId = pageId
        self.url = url
        self.note = note
        self.selector = selector
        self.sent = sent
        self.createdAt = createdAt
    }
}

/// Named browser session profile for isolated cookies/storage.
public struct BrowserProfile: Codable, Sendable, Identifiable, Hashable {
    public var id: String
    public var name: String
    public var createdAt: Date

    public init(id: String, name: String, createdAt: Date = Date()) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
    }
}
