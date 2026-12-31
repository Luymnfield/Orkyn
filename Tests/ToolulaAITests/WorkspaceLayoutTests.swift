import XCTest
import ToolulaCore
@testable import ToolulaAI

final class WorkspaceLayoutTests: XCTestCase {
    func testCompactInspectorKeepsSelectionEvenForPanelFromMoreMenu() {
        let quick = ["changes", "files", "terminal", "browser", "usage", "context"]
        XCTAssertEqual(WorkspaceLayout.inspectorItems(quick, selected: "runtime", capacity: 4),
                       ["changes", "files", "terminal", "runtime"])
        XCTAssertEqual(WorkspaceLayout.inspectorItems(quick, selected: "files", capacity: 4),
                       Array(quick.prefix(4)))
        XCTAssertEqual(WorkspaceLayout.inspectorItems(quick, selected: "usage", capacity: 1), ["usage"])
    }

    func testModelColumnsUseAvailableCanvasWidth() {
        XCTAssertFalse(WorkspaceLayout.wideModels(1440 - 236 - 248))
        XCTAssertTrue(WorkspaceLayout.wideModels(1440 - 236))
    }

    func testStudioPreservesPreviewBeforeHidingSettings() {
        func layout(_ width: CGFloat, history: Bool = true) -> (historyDrawer: Bool, settingsDrawer: Bool) {
            WorkspaceLayout.studio(width: width, history: history, historyWidth: 200, settingsWidth: 320)
        }
        XCTAssertFalse(layout(1000).historyDrawer)
        XCTAssertFalse(layout(1000).settingsDrawer)
        XCTAssertTrue(layout(800).historyDrawer)
        XCTAssertFalse(layout(800).settingsDrawer)
        XCTAssertTrue(layout(640).historyDrawer)
        XCTAssertTrue(layout(640).settingsDrawer)
        XCTAssertFalse(layout(640, history: false).historyDrawer)
    }

    func testDividerClampsBothPanesAndMovesFromDisplayedPosition() {
        func position(_ length: CGFloat, _ ratio: Double, _ delta: CGFloat, across: Bool = true) -> CGFloat {
            WorkspaceLayout.splitPosition(length: length, ratio: ratio, movement: delta, horizontal: across)
        }
        XCTAssertEqual(position(1000, 0.5, -800), 360)
        XCTAssertEqual(position(1000, 0.5, 800), 640)
        XCTAssertEqual(position(1000, 0.15, 20), 380)
        XCTAssertEqual(position(680, 0.5, -500, across: false), 250)
        XCTAssertEqual(position(440, 0.8, 50, across: false), 220)
    }

    func testDraggedRatioSurvivesPersistenceInNestedLayout() throws {
        let id = UUID()
        let child = WorkspacePaneNode.split(id: id, axis: .vertical, ratio: 0.5,
                                            first: .emptyLeaf(), second: .emptyLeaf())
        let root = WorkspacePaneNode.split(id: UUID(), axis: .horizontal, ratio: 0.4,
                                           first: child, second: .emptyLeaf())
        let position = WorkspaceLayout.splitPosition(length: 800, ratio: 0.5, movement: 80, horizontal: false)
        let data = try JSONEncoder().encode(root.updatingSplitRatio(id, ratio: position / 800))
        let restored = try JSONDecoder().decode(WorkspacePaneNode.self, from: data)
        guard case .split(_, _, let outer, .split(let nested, _, let inner, _, _), _) = restored else {
            return XCTFail("Expected two nested splits")
        }
        XCTAssertEqual(nested, id)
        XCTAssertEqual(outer, 0.4)
        XCTAssertEqual(inner, 0.6)
    }

    @MainActor
    func testNewPersonalChatSkipsProjectAndRunningDrafts() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ChatStore(root: root)
        let project = Conversation(model: "test", workDir: root.path)
        let running = Conversation(model: "test")
        let personal = Conversation(model: "test")
        store.conversations = [project, running, personal]
        store.running = [running.id]
        store.selected = project.id
        XCTAssertEqual(store.newConversation(), personal.id)
        XCTAssertEqual(store.selected, personal.id)
        XCTAssertEqual(store.conversations.count, 3)
    }
}

extension WorkspaceLayoutTests {
    func testPaneTransferKeepsTabIdentityOrderAndProjectedWindows() throws {
        let a = WorkspaceTab(title: "A", kind: .terminal(handle: "live"))
        let b = WorkspaceTab(title: "B", kind: .file(path: "notes", line: 1))
        let leaf = UUID(), other = UUID(), window = UUID()
        let root = WorkspacePaneNode.leaf(id: leaf, tabs: [a,b], activeTabId: a.id)
        let drag = WorkspaceDrag(tree: "tree", leaf: leaf, tab: b.id)
        let sorted = try XCTUnwrap(root.relocating(drag, to: leaf, edge: .center, before: a.id, newLeaf: other))
        XCTAssertEqual(sorted, .leaf(id: leaf, tabs: [b,a], activeTabId: b.id))
        for edge in [PaneDrop.left, .right, .bottom, .top] {
            let split = try XCTUnwrap(root.relocating(drag, to: leaf, edge: edge, newLeaf: other))
            let restored = try JSONDecoder().decode(WorkspacePaneNode.self, from: JSONEncoder().encode(split))
            XCTAssertEqual(restored.visible(in: nil, owners: [other:window]), .leaf(id: leaf, tabs: [a], activeTabId: a.id))
            XCTAssertEqual(restored.visible(in: window, owners: [other:window]), .leaf(id: other, tabs: [b], activeTabId: b.id))
            XCTAssertEqual(restored.firstLeafId, edge == .left || edge == .top ? other : leaf)
            XCTAssertNil(restored.relocating(drag, to: other, edge: .center, newLeaf: UUID()))
            let back = WorkspaceDrag(tree: "tree", leaf: other, tab: b.id)
            XCTAssertEqual(restored.relocating(back, to: leaf, edge: .center, newLeaf: UUID()),
                           .leaf(id: leaf, tabs: [a,b], activeTabId: b.id))
        }
    }
}

extension WorkspaceLayoutTests {
    func testPaneDropZonesAndInvalidSources() throws {
        let size = CGSize(width: 800, height: 400)
        XCTAssertEqual(PaneDrop.at(CGPoint(x: 400, y: 200), in: size), .center)
        XCTAssertEqual(PaneDrop.at(CGPoint(x: 799, y: 190), in: size), .right)
        XCTAssertEqual(PaneDrop.at(CGPoint(x: 2, y: 190), in: size), .left)
        XCTAssertEqual(PaneDrop.at(CGPoint(x: 360, y: 1), in: size), .top)
        XCTAssertEqual(PaneDrop.at(CGPoint(x: 360, y: 395), in: size), .bottom)
        let tab = WorkspaceTab(title: "unsaved", kind: .file(path: "notes", line: 3))
        let pane = WorkspacePaneNode.leaf(id: UUID(), tabs: [tab], activeTabId: tab.id)
        let drag = WorkspaceDrag(tree: "w", leaf: pane.id, tab: tab.id)
        let decoded = try JSONDecoder().decode(WorkspaceDrag.self, from: JSONEncoder().encode(drag))
        XCTAssertEqual(decoded.instance, WorkspaceDrag.local)
        XCTAssertNil(pane.relocating(decoded, to: UUID(), edge: .center, newLeaf: UUID()))
        XCTAssertNil(pane.relocating(decoded, to: pane.id, edge: .left, newLeaf: UUID()))
        XCTAssertEqual(pane.relocating(decoded, to: pane.id, edge: .center, newLeaf: UUID()), pane)
    }
}
