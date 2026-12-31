import SwiftUI
import UniformTypeIdentifiers
import ToolulaCore

extension UTType {
    static let workspaceTab = UTType(exportedAs: "com.toolula.workspace-tab")
}

struct WorkspaceDrag: Codable, Transferable {
    let tree: String
    let leaf, tab: UUID
    // A drag is a reference into this process, never an externally supplied tab or file.
    static let local = UUID()
    var instance = local
    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .workspaceTab).visibility(.ownProcess)
    }
}

enum PaneDrop: CaseIterable {
    case center, left, right, top, bottom

    static func at(_ point: CGPoint, in size: CGSize) -> Self {
        let x = point.x / max(1, size.width), y = point.y / max(1, size.height)
        let closest = min(x, 1-x, y, 1-y)
        guard closest < 0.24 else { return .center }
        if closest == x { return .left }
        if closest == 1-x { return .right }
        return closest == y ? .top : .bottom
    }
}

extension WorkspacePaneNode {
    var paneIDs: [UUID] {
        switch self {
        case .leaf(let id, _, _): return [id]
        case .split(_, _, _, let a, let b): return a.paneIDs + b.paneIDs
        }
    }

    func visible(in window: UUID?, owners: [UUID: UUID]) -> Self? {
        switch self {
        case .leaf(let id, _, _): return owners[id] == window ? self : nil
        case .split(let id, let axis, let ratio, let a, let b):
            let first = a.visible(in: window, owners: owners), second = b.visible(in: window, owners: owners)
            guard let first, let second else { return first ?? second }
            return .split(id: id, axis: axis, ratio: ratio, first: first, second: second)
        }
    }

    /// Keep the original tab identity so editors, PTYs and agent sessions survive the move.
    func relocating(_ drag: WorkspaceDrag, to destination: UUID, edge: PaneDrop,
                    before: UUID? = nil, newLeaf: UUID) -> Self? {
        guard containsLeaf(destination), drag.tab != before else { return nil }
        var tab: WorkspaceTab?
        var empty = false
        var root = updatingLeaf(drag.leaf) { id, tabs, active in
            guard let index = tabs.firstIndex(where: { $0.id == drag.tab }) else {
                return .leaf(id: id, tabs: tabs, activeTabId: active)
            }
            var rest = tabs
            tab = rest.remove(at: index)
            empty = rest.isEmpty
            return .leaf(id: id, tabs: rest, activeTabId: active == drag.tab ? rest.last?.id : active)
        }
        guard let tab, !(empty && destination == drag.leaf && edge != .center) else { return nil }
        if empty && destination != drag.leaf { root = root.removingLeaf(drag.leaf) ?? root }
        return root.updatingLeaf(destination) { id, tabs, active in
            if edge == .center {
                var next = tabs
                next.insert(tab, at: before.flatMap { key in tabs.firstIndex { $0.id == key } } ?? tabs.count)
                return .leaf(id: id, tabs: next, activeTabId: tab.id)
            }
            let old = Self.leaf(id: id, tabs: tabs, activeTabId: active)
            let moved = Self.leaf(id: newLeaf, tabs: [tab], activeTabId: tab.id)
            let front = edge == .left || edge == .top
            return .split(id: UUID(), axis: edge == .left || edge == .right ? .horizontal : .vertical,
                          ratio: 0.5, first: front ? moved : old, second: front ? old : moved)
        }
    }
}

extension WorkbenchState {
    var mainLayout: WorkspacePaneNode { activeLayout.visible(in: nil, owners: paneWindows) ?? activeLayout }
    var floatingWindows: [UUID] { Array(Set(activeLayout.paneIDs.compactMap { paneWindows[$0] })).sorted { $0.uuidString < $1.uuidString } }

    func restorePanes(_ tree: String?) {
        guard let tree else { paneWindows = [:]; return }
        let defaults = UserDefaults.standard
        let data = defaults.data(forKey: "paneWindows." + tree) ?? Data()
        paneWindows = (try? JSONDecoder().decode([UUID: UUID].self, from: data)) ?? [:]
        focusedLeafId = defaults.string(forKey: "paneFocus." + tree).flatMap(UUID.init(uuidString:))
    }

    func persistPanes(_ root: WorkspacePaneNode) {
        guard let tree = selectedWorktreeId else { return }
        var map = paneWindows.filter { root.containsLeaf($0.key) }
        if root.visible(in: nil, owners: map) == nil { map[root.firstLeafId] = nil }
        if paneWindows != map { paneWindows = map }
        UserDefaults.standard.set(try? JSONEncoder().encode(map), forKey: "paneWindows." + tree)
    }

    func attachWindow(_ window: UUID) {
        paneWindows = paneWindows.filter { $0.value != window }
        persistPanes(activeLayout)
    }

    @discardableResult
    func moveTab(_ drag: WorkspaceDrag, to target: UUID, edge: PaneDrop, before: UUID? = nil, detach: Bool = false) -> Bool {
        guard drag.instance == WorkspaceDrag.local, drag.tree == selectedWorktreeId else { return false }
        let leaf = UUID()
        var root = activeLayout
        var destination = target
        if detach {
            destination = UUID()
            root = .split(id: UUID(), axis: .horizontal, ratio: 0.5, first: root,
                          second: .leaf(id: destination, tabs: [], activeTabId: nil))
        }
        guard var next = root.relocating(drag, to: destination, edge: edge, before: before, newLeaf: leaf) else { return false }
        if detach { paneWindows[destination] = UUID() }
        else if edge != .center { paneWindows[leaf] = paneWindows[target] }
        if next.visible(in: nil, owners: paneWindows) == nil {
            next = .split(id: UUID(), axis: .horizontal, ratio: 0.5, first: .emptyLeaf(), second: next)
        }
        focusedLeafId = edge == .center ? destination : leaf
        updateActiveLayout { _ in next }
        return true
    }
}

struct FloatingWorkspace: View {
    let window: UUID?
    @ObservedObject private var workbench = WorkbenchState.shared
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        Group {
            if let window, let tree = workbench.selectedWorktree,
               let root = workbench.activeLayout.visible(in: window, owners: workbench.paneWindows) {
                SplitNodeView(node: root, worktree: tree, workbench: workbench)
                    .navigationTitle(tree.displayName ?? tree.name)
                    .onDisappear {
                        if workbench.selectedWorktreeId == tree.id { workbench.attachWindow(window) }
                    }
            } else {
                Color.clear.onAppear { dismiss() }
            }
        }
        .frame(minWidth: 480, minHeight: 340)
    }
}

struct PaneDropSurface: ViewModifier {
    let leaf: UUID
    let state: WorkbenchState
    @State private var hovering = false
    func body(content: Content) -> some View {
        GeometryReader { geo in
            content.frame(width: geo.size.width, height: geo.size.height)
                .overlay {
                    if hovering {
                        let w = geo.size.width, h = geo.size.height
                        ZStack {
                            RoundedRectangle(cornerRadius: 10).fill(PelorusTheme.accent.opacity(0.10))
                            RoundedRectangle(cornerRadius: 10).strokeBorder(PelorusTheme.accent, style: StrokeStyle(lineWidth: 2, dash: [5]))
                                .padding(.horizontal, w * 0.24).padding(.vertical, h * 0.24)
                            Text("移入分屏").padding(8).background(.regularMaterial, in: Capsule())
                            ForEach([0,1,2,3], id: \.self) { i in
                                Image(systemName: i < 2 ? "rectangle.split.2x1" : "rectangle.split.1x2")
                                    .padding(8).background(.regularMaterial, in: Circle())
                                    .position(x: w * [0.12,0.88,0.5,0.5][i], y: h * [0.5,0.5,0.12,0.88][i])
                            }
                        }.allowsHitTesting(false)
                    }
                }
                .overlay {
                    TabDropCatcher(hovering: $hovering) { drag, point in
                        state.moveTab(drag, to: leaf, edge: .at(point, in: geo.size))
                    }
                }
        }
    }
}

/// Editors, terminals and web pages are AppKit views that keep drops for themselves, so a SwiftUI
/// drop area behind them never hears about a tab. This sits on top, takes only tabs, and lets
/// clicks and every other kind of drop through.
private struct TabDropCatcher: NSViewRepresentable {
    @Binding var hovering: Bool
    let drop: (WorkspaceDrag, CGPoint) -> Bool

    func makeNSView(context: Context) -> Catcher { Catcher() }
    func updateNSView(_ view: Catcher, context: Context) {
        view.hover = { hovering = $0 }
        view.drop = drop
    }

    final class Catcher: NSView {
        static let type = NSPasteboard.PasteboardType(UTType.workspaceTab.identifier)
        var hover: (Bool) -> Void = { _ in }
        var drop: (WorkspaceDrag, CGPoint) -> Bool = { _, _ in false }

        override init(frame: NSRect) {
            super.init(frame: frame)
            registerForDraggedTypes([Self.type])
        }
        required init?(coder: NSCoder) { fatalError("not used") }

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
            hover(true)
            return draggingUpdated(sender)
        }
        override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
            let allowed = sender.draggingSourceOperationMask
            return allowed.contains(.move) ? .move : allowed.contains(.copy) ? .copy : .generic
        }
        override func draggingExited(_ sender: NSDraggingInfo?) { hover(false) }
        override func draggingEnded(_ sender: NSDraggingInfo) { hover(false) }
        override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
            guard let data = sender.draggingPasteboard.data(forType: Self.type),
                  let drag = try? JSONDecoder().decode(WorkspaceDrag.self, from: data) else { return false }
            return drop(drag, convert(sender.draggingLocation, from: nil))
        }
    }
}
