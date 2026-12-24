import SwiftUI
import XCTest
@testable import ToolulaAI

@MainActor
final class ShortcutsTests: XCTestCase {
    private let suite = "orkyn-shortcuts-" + UUID().uuidString
    private var defaults: UserDefaults { UserDefaults(suiteName: suite)! }

    override func tearDown() async throws { UserDefaults().removePersistentDomain(forName: suite) }

    func testStandardKeysAreCompleteAndDoNotOverlap() {
        XCTAssertEqual(MenuAction.groups.flatMap(\.items).map(\.id).sorted(), MenuAction.allCases.map(\.id).sorted())
        let keys = MenuAction.allCases.map(\.standard).filter { !$0.isEmpty }
        XCTAssertEqual(Set(keys).count, keys.count)
        for text in keys {
            XCTAssertEqual(KeyChord(text)?.text, text)
            XCTAssertEqual(KeyChord(text)?.usable, true)
            XCTAssertFalse(ShortcutStore.fixed.contains(text), text)
        }
        for command in WorkspaceCommand.allCases { XCTAssertEqual(command.keys.title, command.title) }
        XCTAssertNil(KeyChord("⌘"))
        XCTAssertNil(KeyChord(""))
    }

    func testChangedKeysAreKeptAndNeverUsedTwice() throws {
        let store = ShortcutStore(defaults)
        let chord = try XCTUnwrap(KeyChord("⌘P"))
        XCTAssertEqual(store.refusal(chord, for: .palette), .used(.openFile))
        XCTAssertNil(store.refusal(chord, for: .openFile))
        XCTAssertEqual(store.refusal(try XCTUnwrap(KeyChord("⌘Q")), for: .palette), .fixed)
        XCTAssertEqual(store.refusal(try XCTUnwrap(KeyChord("⇧K")), for: .palette), .needsModifier)

        store.set(.palette, "⌘P")
        XCTAssertEqual(store.keys(.palette), "⌘P")
        XCTAssertEqual(store.keys(.openFile), "")
        XCTAssertNil(store.shortcut(.openFile))
        XCTAssertEqual(ShortcutStore(defaults).keys(.palette), "⌘P")

        // Back to the standard keys, which nobody else holds any more.
        store.set(.openFile, "⌘P")
        XCTAssertEqual(store.keys(.palette), "")
        store.set(.palette, "⌘K")
        XCTAssertTrue(store.own.isEmpty)
        store.set(.inspector, "⌃→")
        XCTAssertEqual(store.shortcut(.inspector), KeyboardShortcut(.rightArrow, modifiers: .control))
        store.reset()
        XCTAssertEqual(ShortcutStore(defaults).keys(.inspector), "")
    }

    func testRecordedKeysIgnoreWhatShiftTypes() throws {
        func press(_ characters: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags) throws -> KeyChord? {
            KeyChord(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                                                    characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)))
        }
        XCTAssertEqual(try press("K", 40, [.command, .shift])?.text, "⇧⌘K")
        XCTAssertEqual(try press("\u{F703}", 124, [.command, .option, .function, .numericPad])?.text, "⌥⌘→")
        XCTAssertEqual(try press(" ", 49, [.control])?.text, "⌃␣")
    }
}
