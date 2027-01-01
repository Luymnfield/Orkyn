import AppKit
import XCTest
@testable import ToolulaAI
@testable import ToolulaCore

@MainActor
final class SkillPickerTests: XCTestCase {
    private var kept: [Skill] = []
    private let store = SkillStore.shared

    override func setUp() async throws {
        kept = store.skills
        store.skills = [Skill(name: "Web research", description: "find sources", instructions: "STEPS-WEB"),
                        Skill(name: "Code", description: "write code", instructions: "STEPS-CODE"),
                        Skill(name: "Off", description: "", instructions: "STEPS-OFF", enabled: false)]
    }

    override func tearDown() async throws { store.skills = kept }

    func testAMessageCarriesTheStepsOfItsSkills() {
        let web = store.expandSlash("/web research solar power")
        XCTAssertTrue(web.contains("STEPS-WEB") && web.hasSuffix("solar power"), web)
        XCTAssertFalse(web.contains("/web"))
        XCTAssertTrue(store.expandSlash("Then /Code it").contains("STEPS-CODE"))
        for plain in ["/w hello", "/Off x", "open /code please", "/Users/me/Code", "hello"] { XCTAssertEqual(store.expandSlash(plain), plain) }
    }

    /// The list as a user meets it: typed in a real field, chosen with Return or a click, closed with Esc.
    func testTypingASlashOffersSkillsAndChoosingInsertsTheName() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let editor = NSTextView(frame: window.contentView!.bounds), view = NSView()
        window.contentView!.addSubview(editor); window.contentView!.addSubview(view)
        XCTAssertTrue(window.makeFirstResponder(editor))
        let keys = ComposerKeys(), picker = SkillPicker()
        keys.attach(view); picker.keys = keys
        func type(_ text: String) { editor.string = text; editor.setSelectedRange(NSRange(location: (text as NSString).length, length: 0)); picker.follow(text, focused: true) }
        func key(_ code: UInt16) throws -> Bool? {
            picker.press(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                       characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)))
        }
        type("/"); XCTAssertEqual(picker.choices.map(\.name), ["Web research", "Code"])
        XCTAssertEqual(try key(125), true); XCTAssertEqual(picker.index, 1)
        XCTAssertEqual(try key(48), true); XCTAssertEqual(editor.string, "/Code ")
        XCTAssertTrue(picker.choices.isEmpty)
        type("Each day /res"); picker.choose(0); XCTAssertEqual(editor.string, "Each day /Web research ")
        // The field gets Return first, for input methods. The page must not also send the message.
        type("/web"); XCTAssertEqual(try key(36), false)
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:))); XCTAssertEqual(editor.string, "/Web research ")
        type("/Code"); XCTAssertNil(try key(36), "a typed name is sent")
        type("see /sources"); XCTAssertTrue(picker.choices.isEmpty)
        type("/c"); XCTAssertEqual(try key(53), true); type("/co"); XCTAssertTrue(picker.choices.isEmpty)
        picker.follow("/co", focused: false); XCTAssertTrue(picker.choices.isEmpty)
    }

    func testSavingIsOfferedAfterALongTurnWithoutASkill() {
        var session = AgentSession(worktreeId: "w", provider: .codex)
        session.entries = [AgentEntry(.user, "do it")] + (0..<5).map { AgentEntry(.tool, "Bash \($0)", succeeded: true) } + [AgentEntry(.assistant, "done")]
        XCTAssertTrue(AgentFollowUp.savesSkill(session))
        session.entries[2] = AgentEntry(.tool, "Orkyn · use_skill", succeeded: true)
        XCTAssertFalse(AgentFollowUp.savesSkill(session))
        session.entries.remove(at: 2)
        XCTAssertFalse(AgentFollowUp.savesSkill(session))
    }
}
