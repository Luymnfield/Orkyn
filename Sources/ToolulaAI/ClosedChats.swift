import Foundation
import ToolulaCore

/// Only references are retained, never transcripts, terminal commands or unsent prompts.
struct ClosedChats {
    struct Entry {
        let worktree: String
        let leaf: UUID
        let tab: WorkspaceTab
    }
    private var recent: [Entry] = []

    mutating func record(_ tabs: [WorkspaceTab], leaf: UUID, worktree: String?) {
        guard let worktree else { return }
        for tab in tabs {
            switch tab.kind {
            case .agent, .chat: break
            default: continue
            }
            recent.removeAll { $0.worktree == worktree && $0.tab.kind == tab.kind }
            recent.append(Entry(worktree: worktree, leaf: leaf, tab: tab))
        }
        if recent.count > 30 { recent.removeFirst(recent.count - 30) }
    }

    mutating func pop(in worktree: String) -> Entry? {
        guard let index = recent.lastIndex(where: { $0.worktree == worktree }) else { return nil }
        return recent.remove(at: index)
    }
}

extension WorkspacePaneNode {
    func location(of kind: WorkspaceTabKind) -> (leaf: UUID, tab: UUID)? {
        switch self {
        case .leaf(let leaf, let tabs, _):
            return tabs.first { $0.kind == kind }.map { (leaf, $0.id) }
        case .split(_, _, _, let first, let second):
            return first.location(of: kind) ?? second.location(of: kind)
        }
    }
}
